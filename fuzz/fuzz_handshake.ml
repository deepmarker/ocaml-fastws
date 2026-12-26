(* The opening handshake. The input is the head of a request, as a server reads
   it, then the head of a response, as a client does. A request the server takes
   gets its answer, which the client that sent the request must take in turn. *)

open Fastws_async_open
module Server = Fastws_async.Server
module Raw = Fastws_async_raw
module Deflate = Permessage_deflate

let require = Fuzz_main.require

(* Where the blank line ends, for a line that may end with LF alone. *)
let reference_end_of_head s =
  let ends_at pos =
    let ends_with suffix =
      let len = String.length suffix in
      pos >= len && String.equal suffix (String.sub s (pos - len) len)
    in
    ends_with "\n\n" || ends_with "\n\r\n"
  in
  Seq.ints 1 |> Seq.take (String.length s) |> Seq.find ends_at
;;

(* The head comes in two pieces, and the second search starts where the first left
   off, as [Http_head.read] does. *)
let find_head s =
  let buf = Bigstringaf.of_string s ~off:0 ~len:(String.length s) in
  let search ~from ~stop = Http_head.end_of_head buf ~from ~stop in
  let whole = search ~from:0 ~stop:(String.length s) in
  require (whole = reference_end_of_head s) "head: another end";
  let cut = if s = "" then 0 else Char.code s.[0] mod (String.length s + 1) in
  let in_two =
    match search ~from:0 ~stop:cut with
    | Some _ as found -> found
    | None -> search ~from:(max 0 (cut - 2)) ~stop:(String.length s)
  in
  require (whole = in_two) "head: another end in two pieces";
  whole
;;

let has_control = String.exists (fun c -> (c < ' ' && c <> '\t') || c = '\127')

let write { Http_head.first_line; headers } =
  let line (name, value) = name ^ ": " ^ value ^ "\r\n" in
  String.concat
    ""
    (((first_line ^ "\r\n") :: List.map line (Httpun.Headers.to_list headers))
     @ [ "\r\n" ])
;;

let same_head (a : Http_head.t) (b : Http_head.t) =
  String.equal a.first_line b.first_line
  && Httpun.Headers.to_list a.headers = Httpun.Headers.to_list b.headers
;;

(* Nothing in a head can be taken for a line of its own when it is written
   again. *)
let check_head (head : Http_head.t) =
  require (not (has_control head.first_line)) "head: control character in the first line";
  List.iter
    (fun (name, value) ->
       require (Http_head.is_token name) "head: a name that is no token";
       require (not (has_control value)) "head: control character in a value")
    (Httpun.Headers.to_list head.headers);
  match Http_head.parse (write head) with
  | Ok same -> require (same_head head same) "head: another once written and read"
  | Error why -> failwith ("head: cannot be read again: " ^ why)
;;

(* What [Server.accept] answers when it compresses and takes the first subprotocol
   offered. *)
let answer ~key ~protocols offers =
  let extensions =
    Deflate.accept offers
    |> Option.map (fun params -> Deflate.extension_name, params)
    |> Option.to_list
  in
  let subprotocol =
    match protocols with
    | [] -> []
    | protocol :: _ -> [ "Sec-WebSocket-Protocol", protocol ]
  in
  let headers =
    [ "Upgrade", "websocket"
    ; "Connection", "Upgrade"
    ; "Sec-WebSocket-Accept", Raw.accept_proof key
    ]
    @ subprotocol
    @ Httpun.Headers.to_list (Raw.set_extensions extensions)
  in
  { Http_head.first_line = "HTTP/1.1 101 Switching Protocols"
  ; headers = Httpun.Headers.of_list headers
  }
;;

(* A client that offers to compress with a window of 8 bits cannot do it, since zlib
   has none so small. It finds out from the answer, and refuses it. *)
let offers_too_much (_, params) =
  match Deflate.Agreement.of_params ~is_offer:true params with
  | Ok { client_max_window_bits = Some bits; _ } -> bits < Deflate.min_deflate_window_bits
  | Ok _ | Error _ -> false
;;

let check_answer { Server.headers; _ } ~key =
  let offers = Raw.get_extensions headers in
  let protocols = Raw.tokens headers "sec-websocket-protocol" in
  let deflate =
    Http_head.parse (write (answer ~key ~protocols offers))
    |> Fun.flip Result.bind Raw.parse_response
    |> Result.get_ok
    |> Raw.check_response ~nonce:key ~offers ~protocols
  in
  match deflate with
  | Ok deflate -> Option.iter Deflate.close deflate
  | Error _ when List.exists offers_too_much offers -> ()
  | Error why -> failwith ("the client refuses the server's answer: " ^ why)
;;

let check_extensions headers =
  let extensions = Raw.get_extensions headers in
  require
    (Raw.get_extensions (Raw.set_extensions extensions) = extensions)
    "extensions: others once written and read"
;;

let check_request (head : Http_head.t) =
  check_extensions head.headers;
  match Server.check_request head with
  | Error (`Version | `Bad _) -> ()
  | Ok (request, key) ->
    require (not (String.contains request.target ' ')) "request: a space in the target";
    check_answer request ~key
;;

let nonce = "dGhlIHNhbXBsZSBub25jZQ=="

let check_response head =
  match Raw.parse_response head with
  | Error _ -> ()
  | Ok response ->
    let offers = [ Deflate.extension_name, [ "client_max_window_bits", None ] ] in
    let protocols = [ "chat"; "superchat" ] in
    (match Raw.check_response ~nonce ~offers ~protocols response with
     | Error _ -> ()
     | Ok deflate ->
       require (Httpun.Status.to_code response.status = 101) "response: not a 101";
       Option.iter Deflate.close deflate)
;;

(* [check_part f s] is what is behind the head of [s]. *)
let check_part f s =
  match find_head s with
  | None -> ""
  | Some end_ ->
    (match Http_head.parse (String.sub s 0 end_) with
     | Error _ -> ()
     | Ok head ->
       check_head head;
       f head);
    String.sub s end_ (String.length s - end_)
;;

let check input =
  let (_ : string) = check_part check_response (check_part check_request input) in
  ()
;;

let () = Fuzz_main.run check
