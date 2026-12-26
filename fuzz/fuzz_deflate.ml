(* permessage-deflate, in both directions.

   The first byte of the input picks the parameters, the second the limit on
   messages and what the rest is: messages to compress and get back, or what a
   peer claims to be compressed. *)

module Deflate = Fastws_async__.Permessage_deflate

let require = Fuzz_main.require

let params byte =
  let bits = 9 + ((byte lsr 2) land 7) in
  let bits = if bits > 15 then [] else [ Some (string_of_int bits) ] in
  let flag n name = if byte land (1 lsl n) <> 0 then [ name, None ] else [] in
  List.concat
    [ flag 0 "server_no_context_takeover"
    ; flag 1 "client_no_context_takeover"
    ; List.map (fun bits -> "server_max_window_bits", bits) bits
    ; List.map (fun bits -> "client_max_window_bits", bits) bits
    ]
;;

let with_peer role params f =
  let t = Result.get_ok (Deflate.of_params role params) in
  Fun.protect ~finally:(fun () -> Deflate.close t) (fun () -> f t)
;;

(* More than what any message here grows to. *)
let no_limit = max_int

(* The same message with an empty final block behind, and the byte that must then
   follow (RFC 7692, section 7.2.3.4). The next message may still refer to what
   came before. *)
let add_final_block compressed = compressed ^ "\x00\x00\xff\xff\x03\x00\x00"

let round_trip params ~final_blocks messages =
  with_peer `Client params
  @@ fun client ->
  with_peer `Server params
  @@ fun server ->
  let check ~from ~to_ message =
    let compressed = Deflate.compress from message in
    let compressed = if final_blocks then add_final_block compressed else compressed in
    match Deflate.decompress to_ ~max_size:(String.length message) compressed with
    | Ok same -> require (String.equal message same) "another message"
    | Error Too_big -> failwith "over the size it has"
    | Error (Corrupt why) -> failwith why
  in
  List.iter
    (fun message ->
       check ~from:client ~to_:server message;
       check ~from:server ~to_:client message)
    messages
;;

(* A limit changes nothing but which messages are refused. *)
let decompress params ~max_size messages =
  with_peer `Client params
  @@ fun limited ->
  with_peer `Client params
  @@ fun free ->
  let rec go = function
    | [] -> ()
    | message :: rest ->
      let limited = Deflate.decompress limited ~max_size message in
      (match limited, Deflate.decompress free ~max_size:no_limit message with
       | Ok a, Ok b ->
         require (String.equal a b) "another message under a limit";
         require (String.length a <= max_size) "over the limit";
         go rest
       | Error Too_big, Ok b -> require (String.length b > max_size) "not over the limit"
       | Error _, Error (Corrupt _) -> ()
       | Error (Corrupt _), Ok _ -> failwith "corrupt only under a limit"
       | Ok _, Error (Corrupt _) -> failwith "corrupt only without a limit"
       | _, Error Too_big -> failwith "too big without a limit")
  in
  go messages
;;

(* Messages are apart by a byte that says so, and may hold any other. *)
let check input =
  if String.length input >= 2
  then (
    let params = params (Char.code input.[0]) in
    let second = Char.code input.[1] in
    let rest = String.sub input 2 (String.length input - 2) in
    let messages = String.split_on_char '\xfe' rest in
    if second land 1 = 0
    then round_trip params ~final_blocks:(second land 2 <> 0) messages
    else (
      let max_size = [| 0; 10; 1_000; 20_000 |].((second lsr 1) land 3) in
      decompress params ~max_size messages))
;;

let () = Fuzz_main.run check
