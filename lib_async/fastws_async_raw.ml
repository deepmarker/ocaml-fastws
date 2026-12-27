(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker. All rights reserved.
   Distributed under the ISC license, see terms at the end of the file.
  ---------------------------------------------------------------------------*)

open Core
open Async
open Httpun
open Fastws

type err =
  [ `Connection_error of Client_connection.error
  | `Invalid_response of Response.t
  | `Timeout
  ]

let to_error : err -> Error.t = function
  | `Timeout -> Error.of_string "websocket connection timed out"
  | `Invalid_response r ->
    Error.createf
      "websocket handshake refused: HTTP %d %s"
      (Httpun.Status.to_code r.status)
      r.reason
  | `Connection_error (`Exn exn) -> Error.of_exn exn
  | `Connection_error (`Malformed_response msg) ->
    Error.createf "malformed websocket handshake response: %s" msg
  | `Connection_error (`Invalid_response_body_length r) ->
    Error.createf
      "websocket handshake response has an invalid body length: HTTP %d"
      (Httpun.Status.to_code r.status)
;;

let to_or_error d = Deferred.Result.map_error d ~f:to_error

let merge_headers h1 h2 =
  Headers.fold ~init:h2 ~f:(fun k v a -> Headers.add_unless_exists a k v) h1
;;

(* The elements of a list, respecting quoted-strings (RFC 6455, section 9.1). A
   sender must not leave an element empty, but a receiver passes over those that
   are (RFC 9110, section 5.6.1). *)
let elements ~on s =
  let len = String.length s in
  let acc = ref [] in
  let add start stop =
    let piece = String.strip (String.sub s ~pos:start ~len:(stop - start)) in
    if not (String.is_empty piece) then acc := piece :: !acc
  in
  let rec go start i ~in_quotes ~escaped =
    if i = len
    then add start i
    else (
      let c = s.[i] in
      if in_quotes
      then
        if escaped
        then go start (i + 1) ~in_quotes:true ~escaped:false
        else if Char.equal c '\\'
        then go start (i + 1) ~in_quotes:true ~escaped:true
        else if Char.equal c '"'
        then go start (i + 1) ~in_quotes:false ~escaped:false
        else go start (i + 1) ~in_quotes:true ~escaped:false
      else if Char.equal c '"'
      then go start (i + 1) ~in_quotes:true ~escaped:false
      else if Char.equal c on
      then (
        add start i;
        go (i + 1) (i + 1) ~in_quotes:false ~escaped:false)
      else go start (i + 1) ~in_quotes:false ~escaped:false)
  in
  go 0 0 ~in_quotes:false ~escaped:false;
  List.rev !acc
;;

let parse_param p =
  match String.lsplit2 p ~on:'=' with
  | None -> p, None
  | Some (k, v) -> String.strip k, Some (String.strip v)
;;

(* extension-name [; param=value]* *)
let parse_extension s =
  match elements s ~on:';' with
  | [] -> None
  | name :: params -> Some (name, List.map params ~f:parse_param)
;;

let get_extensions (headers : Headers.t) =
  Headers.get_multi headers "sec-websocket-extensions"
  |> List.concat_map ~f:(elements ~on:',')
  |> List.filter_map ~f:parse_extension
;;

let set_extensions exts =
  match exts with
  | [] -> Headers.empty
  | _ ->
    let format_param (k, v) =
      match v with
      | None -> k
      | Some value -> k ^ "=" ^ value
    in
    let format_extension (name, params) =
      match params with
      | [] -> name
      | _ ->
        let params_str = String.concat ~sep:"; " (List.map params ~f:format_param) in
        name ^ "; " ^ params_str
    in
    let value = String.concat ~sep:", " (List.map exts ~f:format_extension) in
    Headers.of_list [ "sec-websocket-extensions", value ]
;;

let tokens headers name =
  Headers.get_multi headers name |> List.concat_map ~f:(elements ~on:',')
;;

let has_token headers name token =
  List.mem (tokens headers name) token ~equal:String.Caseless.equal
;;

let accept_proof key =
  Digestif.SHA1.(digest_string (key ^ websocket_uuid) |> to_raw_string)
  |> Base64.encode_exn
;;

(* The compression a server's answer agrees to, if any. It may only accept what
   was offered (RFC 6455, section 4.1). *)
let agreed_deflate ~offers (headers : Headers.t) =
  match get_extensions headers with
  | [] -> Ok None
  | [ (name, params) ] when String.Caseless.equal name Permessage_deflate.extension_name
    -> Result.map (Permessage_deflate.of_answer ~offers params) ~f:Option.some
  | _ -> Error "the server accepts an extension that was not offered"
;;

(* What a client must check before it takes the connection for a WebSocket
   (RFC 6455, section 4.1). *)
let check_response ~nonce ~offers ~protocols (r : Response.t) =
  let check ok why = if ok then Ok () else Error why in
  let open Result.Let_syntax in
  let%bind () =
    match r.version, r.status with
    | { major = 1; minor = 1 }, `Switching_protocols -> Ok ()
    | _ -> Error "not a 101"
  in
  let%bind () =
    check (has_token r.headers "upgrade" "websocket") "no Upgrade: websocket"
  in
  let%bind () =
    check (has_token r.headers "connection" "upgrade") "no Connection: Upgrade"
  in
  (* RFC 6455, sections 4.1, 11.3.3 and 11.3.4: Accept must appear once and
     Protocol at most once. Sec-WebSocket-Extensions may span multiple header
     lines (section 9.1). *)
  let%bind () =
    match Headers.get_multi r.headers "sec-websocket-accept" with
    | [ proof ] ->
      check (String.equal proof (accept_proof nonce)) "wrong Sec-WebSocket-Accept"
    | _ -> Error "expected one Sec-WebSocket-Accept"
  in
  let%bind () =
    match Headers.get_multi r.headers "sec-websocket-protocol" with
    | [] -> Ok ()
    | [ protocol ] ->
      check
        (List.mem protocols protocol ~equal:String.equal)
        "a subprotocol that was not offered"
    | _ -> Error "more than one Sec-WebSocket-Protocol"
  in
  agreed_deflate ~offers r.headers
;;

(* A server that never ends its response head must not fill the memory. *)
let max_response_head = 64 * 1024

(* [Int.of_string] would take 0x65 too. *)
let parse_status code =
  match String.length code = 3 && String.for_all code ~f:Char.is_digit with
  | true -> Option.try_with (fun () -> Httpun.Status.of_code (Int.of_string code))
  | false -> None
;;

let parse_response ({ first_line; headers } : Http_head.t) =
  let malformed () =
    Error (sprintf "not an HTTP response: %S" (String.prefix first_line 80))
  in
  match String.split first_line ~on:' ' with
  | version :: code :: reason ->
    (match Option.try_with (fun () -> Version.of_string version), parse_status code with
     | Some version, Some status ->
       let reason = String.concat ~sep:" " reason in
       Ok { Response.version; status; reason; headers }
     | _ -> malformed ())
  | _ -> malformed ()
;;

let check_answer src ~nonce ~offers ~protocols (r : Response.t) =
  let pp ppf (r : Response.t) =
    Response.pp_hum ppf { r with headers = Headers.remove r.headers "set-cookie" }
  in
  Logs.debug ~src (fun m -> m "%a" pp r);
  match check_response ~nonce ~offers ~protocols r with
  | Ok deflate -> Ok deflate
  | Error why ->
    Logs.err ~src (fun m -> m "Invalid response (%s) %a" why pp r);
    Error (`Invalid_response r)
;;

(* The host of the URL, with the port unless it is the scheme's own (RFC 6455,
   section 4.1). An IPv6 address has colons too, and is written in brackets. *)
let host_header url =
  let is_default port =
    match Uri.scheme url with
    | Some ("ws" | "http") -> port = 80
    | Some ("wss" | "https") -> port = 443
    | Some _ | None -> false
  in
  let port =
    match Uri.port url with
    | Some port when not (is_default port) -> ":" ^ Int.to_string port
    | Some _ | None -> ""
  in
  match Uri.host url with
  | None -> []
  | Some host when String.mem host ':' -> [ "Host", sprintf "[%s]%s" host port ]
  | Some host -> [ "Host", host ^ port ]
;;

let handshake
      ?(extra_headers = Headers.empty)
      ?(extensions = [ Permessage_deflate.extension_name, None ])
      ?protocols
      src
      url
      r
      w
  =
  let nonce = Base64.encode_exn Crypto.(generate 16 |> to_string) in
  let headers =
    let extensions = Option.some_if (not (List.is_empty extensions)) extensions in
    merge_headers
      (Headers.add_list extra_headers (host_header url))
      (Fastws.headers ?extensions ?protocols nonce)
  in
  let first_line = sprintf "GET %s HTTP/1.1" (Uri.path_and_query url) in
  (* Names only: an application's credentials are in its headers and queries. *)
  Logs.debug ~src (fun m ->
    m
      "GET %s, headers: %s"
      (Uri.path url)
      (String.concat ~sep:", " (List.map (Headers.to_list headers) ~f:fst)));
  match Http_head.write w { first_line; headers } with
  | Error why -> return (Error (`Connection_error (`Exn (Invalid_argument why))))
  | Ok () ->
    Http_head.read ~max_bytes:max_response_head r
    >>| fun head ->
    (match Result.bind head ~f:parse_response with
     | Error why -> Error (`Connection_error (`Malformed_response why))
     | Ok r ->
       let protocols = Option.value protocols ~default:[] in
       check_answer src ~nonce ~offers:(get_extensions headers) ~protocols r)
;;

let connect ?extra_headers ?extensions ?protocols ?timeout src url r w =
  let answer = handshake ?extra_headers ?extensions ?protocols src url r w in
  (match timeout with
   | None -> answer
   | Some timeout ->
     Clock_ns.with_timeout timeout answer
     >>| (function
      | `Result answer -> answer
      | `Timeout -> Error `Timeout))
  >>| fun result ->
  if Result.is_error result
  then
    (* Close the writer before the reader, without waiting on a stalled flush:
       they may share the socket, and the handshake has already failed. *)
    don't_wait_for
      (Writer.close ~force_close:Deferred.unit w
       >>= fun () -> Async_uri.Chunk_reader.close r);
  result
;;

(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker

   Permission to use, copy, modify, and/or distribute this software for any
   purpose with or without fee is hereby granted, provided that the above
   copyright notice and this permission notice appear in all copies.

   THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
   WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
   MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
   ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
   WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
   ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
   OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
  ---------------------------------------------------------------------------*)
