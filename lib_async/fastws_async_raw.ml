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

(* The elements of a list. A sender must not leave one empty, but a receiver passes
   over those that are (RFC 9110, section 5.6.1). *)
let elements ~on s =
  String.split s ~on
  |> List.map ~f:String.strip
  |> List.filter ~f:(Fn.non String.is_empty)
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
  let%bind () =
    check
      (Option.equal
         String.equal
         (Headers.get r.headers "sec-websocket-accept")
         (Some (accept_proof nonce)))
      "wrong Sec-WebSocket-Accept"
  in
  let%bind () =
    match Headers.get r.headers "sec-websocket-protocol" with
    | None -> Ok ()
    | Some protocol ->
      check
        (List.mem protocols protocol ~equal:String.equal)
        "a subprotocol that was not offered"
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

let write_iovecs src w iovecs =
  let nbWritten =
    List.fold_left iovecs ~init:0 ~f:(fun a ({ IOVec.len; _ } as iovec) ->
      (try Writer.schedule_iovec w (Obj.magic iovec) with
       | exn -> Logs.err ~src (fun m -> m "%a" Exn.pp exn));
      a + len)
  in
  `Ok nbWritten
;;

let serialize src stream w =
  Faraday_async.serialize
    stream
    ~yield:(fun _ -> Scheduler.yield ())
    ~writev:(fun iov -> return (write_iovecs src w iov))
;;

let xor_char a b = Char.(unsafe_of_int (to_int a lxor to_int b))

let xormask ~mask buf =
  let open Bytes in
  for i = 0 to length buf - 1 do
    set buf i (xor_char (get buf i) mask.[i mod 4])
  done
;;

let xormask_to_faraday ?mask buf t =
  match mask with
  | None -> Faraday.write_string t buf
  | Some mask ->
    String.iteri buf ~f:(fun i c -> Faraday.write_char t (xor_char c mask.[i mod 4]))
;;

let write_payload ?mask src w buf =
  let serializer = Faraday.create (String.length buf + 6) in
  xormask_to_faraday ?mask buf serializer;
  Faraday.close serializer;
  serialize src serializer w
;;

let write_frame mask src w ({ Frame.header; payload } as frame) =
  let serializer = Faraday.create 6 in
  let h =
    match mask with
    (* A server never masks (RFC 6455, section 5.1), whatever the frame
       carries: a frame built from one the client sent -- the pong answering
       its ping -- still holds the client's masking key. *)
    | false -> { header with mask = None }
    | true ->
      let mask = Crypto.(to_string (generate 4)) in
      { header with mask = Some mask }
  in
  Logs.debug ~src (fun m -> m "-> %a" Frame.pp { frame with header = h });
  Header.serialize serializer h;
  Faraday.close serializer;
  serialize src serializer w
  >>= fun () ->
  match payload with
  | "" -> Deferred.unit
  | payload -> write_payload ?mask:h.mask src w payload
;;

module St = struct
  type t =
    { h : Header.t
    ; payload : bytes
    ; mutable pos : int
    }

  let create h =
    let payload = Bytes.create h.Header.length in
    { h; payload; pos = 0 }
  ;;

  let write w { h = header; payload; _ } =
    Option.iter header.mask ~f:(fun mask -> xormask ~mask payload);
    let payload = Bytes.unsafe_to_string ~no_mutation_while_string_reachable:payload in
    Pipe.write_without_pushback_if_open w { Frame.header; payload }
  ;;
end

module ChunkSt = struct
  type t =
    { mutable current_header : St.t option
    ; mutable consumed : int
    }
end

let read_payload buf ~pos ~len ~(state : ChunkSt.t) ~w (st : St.t) =
  let wanted_len = Bytes.length st.payload - st.pos in
  let will_read = min (len - state.consumed) wanted_len in
  Bigstring.To_bytes.blit
    ~src:buf
    ~src_pos:(pos + state.consumed)
    ~dst:st.payload
    ~dst_pos:st.pos
    ~len:will_read;
  st.pos <- st.pos + will_read;
  state.consumed <- state.consumed + will_read;
  let missing_len = wanted_len - will_read in
  if missing_len > 0
  then `Consumed (state.consumed, `Need missing_len)
  else if Pipe.is_closed w
  then `Stop ()
  else (
    St.write w st;
    state.current_header <- None;
    `Continue)
;;

let read_header _src buf ~pos ~len ~(state : ChunkSt.t) ~w =
  match len - state.consumed with
  | 0 -> `Continue
  | 1 -> `Consumed (state.consumed, `Need 2)
  | _ ->
    (match Header.parse buf ~pos:(pos + state.consumed) ~len:(len - state.consumed) with
     | `Need n -> `Consumed (state.consumed, `Need n)
     | `Ok (h, read) ->
       state.consumed <- state.consumed + read;
       if h.length = 0
       then
         if Pipe.is_closed w
         then `Stop ()
         else (
           Pipe.write_without_pushback w { Frame.header = h; payload = "" };
           `Continue)
       else (
         (* check header validity *)
         (* Logs.debug ~src (fun m -> m "%a" Header.pp h) ; *)
         let valid =
           h.rsv land 3 = 0
           && Opcode.is_std h.opcode
           && h.length > 0
           && h.length < 100 * 1024 * 1024
         in
         if not valid
         then raise_s [%message "invalid header" ~hdr:(h : Header.t)]
         else state.current_header <- Some (St.create h);
         `Continue))
;;

let handle_chunk src w =
  let state = { ChunkSt.current_header = None; consumed = 0 } in
  fun buf ~pos ~len ->
    let rec process_loop () =
      if state.consumed >= len
      then `Continue
      else (
        match state.current_header with
        | None ->
          (match read_header src buf ~pos ~len ~state ~w with
           | `Continue -> process_loop ()
           | other -> other)
        | Some st ->
          (match read_payload buf ~pos ~len ~state ~w st with
           | `Continue -> process_loop ()
           | other -> other))
    in
    state.consumed <- 0;
    match process_loop () with
    | exception _ -> return (`Stop ())
    | result -> Pipe.pushback w >>= fun () -> return result
;;

let mk_r2 src r w =
  (* This should return when the connection is closed. But in
     practice, it does not work well, i.e. the connection can be dead
     and this does not return. *)
  (* if w is closed, then [handle_chunk] will complete and [finally]
     below will be triggered. *)
  (* [handle_chunk] does not raise, but the read itself does when the
     socket fails (a reset, an aborted connection), where a hang-up is a
     plain end of file. Either ends the connection: the frame pipe closes
     at once, as on end of file. Raising instead would leave the pipe open
     ([close_on_exception:false]) until a write failed, and the user
     would hear nothing of the dead connection until then. *)
  let handle_chunk = handle_chunk src w in
  let read () =
    Async_uri.Chunk_reader.read_one_chunk_at_a_time r ~handle_chunk |> Deferred.ignore_m
  in
  Monitor.protect
    ~finally:(fun () -> Async_uri.Chunk_reader.close r)
    (fun () ->
       Monitor.try_with ~rest:`Log read
       >>| function
       | Ok () -> ()
       | Error exn -> Logs.debug ~src (fun m -> m "read failed: %a" Exn.pp exn))
;;

let mk_w2 ?monitor mask src w r =
  let downstream_flushed () =
    match Pipe.is_closed r with
    | true -> return `Reader_closed (* Not sure if this is correct. *)
    | false -> Deferred.any_unit Writer.[ flushed w; close_finished w ] >>| fun () -> `Ok
  in
  let consumer = Pipe.add_consumer r ~downstream_flushed in
  (* Will terminate if any of the following returns. *)
  let on_msg q =
    Deferred.Queue.iter q ~how:`Sequential ~f:(write_frame mask src w)
    >>= fun () ->
    (* flush writer *)
    Writer.flushed_or_failed_with_result w
    >>= function
    | Flushed _ts -> Deferred.unit
    | _ ->
      (* The underlying writer failed to flush: the connection is dead.
         Stop the write loop cleanly by closing the pipe reader, which lets
         [Pipe.iter'] complete and triggers the [Writer.close w] finally.
         Raising here would escape to the monitor in effect when
         [Pipe.create_writer] was called (not [?monitor]) and take down the
         whole process. *)
      Pipe.close_read r;
      Deferred.unit
  in
  (* Writer guaranteed to be closed after this. *)
  Monitor.protect
    ~finally:(fun () -> Writer.close w)
    (fun () ->
       Deferred.any_unit
         [ Writer.close_started w
         ; Writer.close_finished w
         ; Writer.stopped_permanently w
         ; (Monitor.detach_and_get_next_error (Writer.monitor w)
            >>| fun exn -> Option.iter monitor ~f:(fun m -> Monitor.send_exn m exn))
         ; Pipe.iter' ~continue_on_error:false ~flushed:(Consumer consumer) r ~f:on_msg
         ])
;;

let of_initialized ?monitor ?(mask = false) src r w =
  ( Pipe.create_reader ~close_on_exception:false (mk_r2 src r)
  , Pipe.create_writer (mk_w2 ?monitor mask src w) )
;;

let connect ?extra_headers ?extensions ?protocols ?timeout ?monitor src url r w =
  let answer = handshake ?extra_headers ?extensions ?protocols src url r w in
  (match timeout with
   | None -> answer
   | Some timeout ->
     Clock_ns.with_timeout timeout answer
     >>| (function
      | `Result answer -> answer
      | `Timeout -> Error `Timeout))
  >>| function
  | Error _ as res ->
    (* Free resources! *)
    don't_wait_for (Async_uri.Chunk_reader.close r);
    don't_wait_for (Writer.close w);
    res
  | Ok deflate ->
    let r2, w2 = of_initialized ?monitor ~mask:true src r w in
    Ok (deflate, r2, w2)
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
