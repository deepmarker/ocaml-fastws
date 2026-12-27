open Core
open Alcotest
module Deflate = Fastws_async__.Permessage_deflate

let no_limit = Int.max_value
let hex s = String.filter s ~f:(Char.( <> ) ' ') |> fun s -> `Hex s

let of_hex s =
  let (`Hex s) = hex s in
  String.init
    (String.length s / 2)
    ~f:(fun i ->
      Char.of_int_exn (Int.of_string ("0x" ^ String.sub s ~pos:(2 * i) ~len:2)))
;;

let create role params = Deflate.of_params role params |> Result.ok_or_failwith

let decompress ?(max_size = no_limit) t s =
  match Deflate.decompress t ~max_size s with
  | Ok plain -> plain
  | Error Too_big -> "<too big>"
  | Error (Corrupt _) -> "<corrupt>"
;;

let messages =
  [ ""
  ; "short message"
  ; ""
  ; ""
  ; "short message"
  ; String.init 256 ~f:Char.of_int_exn
  ; String.concat (List.init 32_768 ~f:(fun i -> Int.to_string (i % 100)))
  ; String.init 200_000 ~f:(fun i -> Char.of_int_exn (i * i % 251))
  ; "short message"
  ]
;;

(* Both directions, since each has parameters of its own. *)
let round_trip params () =
  let server = create `Server params
  and client = create `Client params in
  List.iter messages ~f:(fun m ->
    check string "server to client" m (decompress client (Deflate.compress server m));
    check string "client to server" m (decompress server (Deflate.compress client m)));
  Deflate.close server;
  Deflate.close client
;;

let round_trips =
  let v = Some "9" in
  [ "context takeover", []
  ; "no server takeover", [ "server_no_context_takeover", None ]
  ; "no client takeover", [ "client_no_context_takeover", None ]
  ; "small windows", [ "server_max_window_bits", v; "client_max_window_bits", v ]
  ; ( "small windows, no takeover"
    , [ "server_max_window_bits", v
      ; "client_max_window_bits", v
      ; "server_no_context_takeover", None
      ; "client_no_context_takeover", None
      ] )
  ]
  |> List.map ~f:(fun (name, params) -> test_case name `Quick (round_trip params))
;;

(* RFC 7692, section 7.2.3: bytes this library never produces all come from
   another implementation. *)
let rfc_examples () =
  let t = create `Client [] in
  let hello name bytes = check string name "Hello" (decompress t (of_hex bytes)) in
  hello "one block" "f248cdc9c90700";
  hello "sharing the window" "f200110000";
  hello "a stored block" "000500faff48656c6c6f00";
  hello "a final block" "f348cdc9c9070000";
  hello "after the final block" "f248cdc9c90700";
  hello "two blocks" "f248050000 00ffff cac9c90700";
  check string "an empty message" "" (decompress t (of_hex "00"))
;;

(* What does not end as the RFC wants. A message is taken when it is clear what it
   is, and refused when it is not. Either way it does not spoil the next one. *)
let odd_ends () =
  let hello = "f248cdc9c90700" in
  let taken what expected bytes =
    let t = create `Client [] in
    check string what expected (decompress t (of_hex bytes));
    check string ("after " ^ what) "Hello" (decompress t (of_hex hello))
  in
  taken "no byte at all" "" "";
  taken "a final block, and nothing behind" "Hello" "f348cdc9c90700";
  let refused what bytes =
    check string what "<corrupt>" (decompress (create `Client []) (of_hex bytes))
  in
  refused "a stored block without its last byte" "000100feff";
  refused "a block without its end" "f248cdc9c9"
;;

(* Each of these blocks is two bytes and yields nothing. Carrying the window over
   by copying it took 32 KiB twice for each: half a second for a megabyte, during
   which no other connection was served. *)
let empty_final_blocks () =
  let t = create `Client [] in
  let window = String.init 40_000 ~f:(fun i -> Char.of_int_exn (i * i % 251)) in
  check string "fills the window" window (decompress t (Deflate.compress t window));
  let blocks = String.concat (List.init 500_000 ~f:(fun _ -> "\x03\x00")) ^ "\x00" in
  let before = Stdlib.Sys.time () in
  check string "nothing" "" (decompress t blocks);
  check bool "at little cost" true (Float.( < ) (Stdlib.Sys.time () -. before) 0.2);
  check string "and the window is kept" window (decompress t (Deflate.compress t window))
;;

let limits () =
  let t = create `Client [] in
  let bomb = Deflate.compress t (String.make 1_000_000 'a') in
  check bool "a thousandfold" true (String.length bomb < 2_000);
  let bounded max_size = decompress ~max_size (create `Client []) bomb |> String.length in
  check int "at the limit" 1_000_000 (bounded 1_000_000);
  check string "over it" "<too big>"
    (decompress ~max_size:999_999 (create `Client []) bomb);
  check string "not deflate" "<corrupt>"
    (decompress (create `Client []) "\xff\xff\xff\xff")
;;

let kept_bytes t = Obj.reachable_words (Obj.repr t) * Sys.word_size_in_bits / 8

(* The connection of a message that is refused lives on for a while, to say so. *)
let refusal_frees () =
  let t = create `Client [] in
  let bomb = Deflate.compress t (String.make 10_000_000 'a') in
  let allocated = Gc.allocated_bytes () in
  check string "refused" "<too big>" (decompress ~max_size:5_000_000 t bomb);
  let allocated = Gc.allocated_bytes () -. allocated in
  check bool "in buffers up to the limit" true Float.(allocated < 14e6);
  check bool "nothing is kept" true (kept_bytes t < 100_000)
;;

let closing_frees () =
  let t = create `Client [] in
  let message = String.make 500_000 'a' in
  check string "a message" message (decompress t (Deflate.compress t message));
  check bool "its buffer is kept for the next" true (kept_bytes t > 500_000);
  Deflate.close t;
  check bool "until the connection closes" true (kept_bytes t < 10_000)
;;

let params = list (pair string (option string))

let negotiation () =
  let name = Deflate.extension_name in
  let accepts what offers expected =
    check (option params) what expected (Deflate.accept offers)
  in
  accepts "nothing offered" [] None;
  accepts "something else" [ "x-webkit-deflate-frame", [] ] None;
  accepts "the plain offer" [ name, [] ] (Some []);
  accepts "an unknown parameter" [ name, [ "x", None ] ] None;
  accepts "a parameter twice"
    [ name, [ "server_no_context_takeover", None; "server_no_context_takeover", None ] ]
    None;
  accepts "a window out of range" [ name, [ "server_max_window_bits", Some "16" ] ] None;
  accepts "a window zlib cannot do" [ name, [ "server_max_window_bits", Some "8" ] ] None;
  accepts "the first that can be met"
    [ name, [ "server_max_window_bits", Some "8" ]; name, [] ]
    (Some []);
  let refused what p =
    check bool what true (Result.is_error (Deflate.of_params `Client p))
  in
  refused "an unknown answer" [ "x", None ];
  refused "an answer out of range" [ "server_max_window_bits", Some "99" ];
  refused "an answer twice"
    [ "server_max_window_bits", Some "9"; "server_max_window_bits", Some "9" ]
;;

(* What a client takes from an answer, given the parameters it offered. *)
let answers () =
  let answer offer params =
    Deflate.of_answer ~offers:[ Deflate.extension_name, offer ] params
  in
  let check what expected offer params =
    check bool what expected (Result.is_ok (answer offer params))
  in
  let server bits = "server_max_window_bits", Some bits in
  let client bits = "client_max_window_bits", bits in
  let no_context = "server_no_context_takeover", None in
  check "nothing asked" true [] [];
  check "a window not asked for" true [] [ server "12" ];
  check "the window asked for" true [ server "10" ] [ server "10" ];
  check "quoted window" true [] [ server "\"10\"" ];
  check "open quote" false [] [ server "\"10" ];
  check "close quote" false [] [ server "10\"" ];
  check "double quotes" false [] [ server "\"\"10\"\"" ];
  check "a smaller one" true [ server "10" ] [ server "9" ];
  check "a larger one" false [ server "10" ] [ server "12" ];
  check "the window asked for, ignored" false [ server "10" ] [];
  check "no context, ignored" false [ no_context ] [];
  check "no context, granted" true [ no_context ] [ no_context ];
  check "no context, not asked for" true [] [ no_context ];
  check "our window limited, not offered" true [] [ client (Some "10") ];
  check "our window limited, offered" true [ client None ] [ client (Some "10") ];
  check "our window limited, smaller" true [ client (Some "10") ] [ client (Some "9") ];
  check "our window limited, larger" false [ client (Some "10") ] [ client (Some "12") ];
  let offers = [ "x-other", []; Deflate.extension_name, [ server "10" ] ] in
  let of_other = Deflate.of_answer ~offers [] in
  Alcotest.check bool "what another extension offers" true (Result.is_error of_other)
;;

(* The client said that it uses a window of 512 bytes at most. A server may
   count on that, and keep no more. *)
let promised_window () =
  let promise = [ "client_max_window_bits", Some "9" ] in
  let block = String.init 2_000 ~f:(fun i -> Char.of_int_exn (i * i * 7 / 13 % 256)) in
  let size client = String.length (Deflate.compress client (block ^ block)) in
  let limited = size (create `Client promise) in
  check bool "a small window finds less" true (size (create `Client []) < limited);
  let after ~offer answer =
    Deflate.of_answer ~offers:[ Deflate.extension_name, offer ] answer
    |> Result.ok_or_failwith
    |> size
  in
  check int "no word of it in the answer" limited (after ~offer:promise []);
  check bool "a larger one in the answer is refused" true
    (Result.is_error
       (Deflate.of_answer ~offers:[ Deflate.extension_name, promise ]
          [ "client_max_window_bits", Some "15" ]));
  check int "the server's choice when offered" limited
    (after ~offer:[ "client_max_window_bits", None ] promise);
  check int "the server's own idea" limited (after ~offer:[] promise)
;;

let () =
  run "permessage-deflate"
    [ "round trip", round_trips
    ; ( "RFC 7692"
      , [ test_case "examples" `Quick rfc_examples
        ; test_case "odd ends" `Quick odd_ends
        ; test_case "empty final blocks" `Quick empty_final_blocks
        ; test_case "limits" `Quick limits
        ; test_case "a refused message frees its memory" `Quick refusal_frees
        ; test_case "closing frees the output buffer" `Quick closing_frees
        ; test_case "negotiation" `Quick negotiation
        ; test_case "answers" `Quick answers
        ; test_case "a promised window" `Quick promised_window
        ] )
    ]
;;
