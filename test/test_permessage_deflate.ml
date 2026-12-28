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
  | Error Invalid_utf8 -> "<invalid utf8>"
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

(* One final block that repeats a letter [size] times. Its end shares the last byte with
   the last copy, so when the output is full in that copy, all the input is read. *)
let final_block_over_a_full_output () =
  let copies = 62 in
  let final_block size =
    let letters = List.init (size - (copies * 258)) ~f:(fun _ -> "10010001") in
    let copies = List.init copies ~f:(fun _ -> "1100010100000") in
    let bits = String.concat (("110" :: letters) @ copies @ [ "0000000" ]) in
    String.init (String.length bits / 8) ~f:(fun i ->
      String.sub bits ~pos:(8 * i) ~len:8 |> String.rev |> ( ^ ) "0b" |> Int.of_string
      |> Char.of_int_exn)
  in
  List.iter [ 16_384; 16_385; 16_500; 16_642; 16_643 ] ~f:(fun size ->
    let expected = String.make size 'a' in
    let compressed = final_block size in
    let what = Int.to_string size in
    check string what expected (decompress (create `Client []) compressed);
    let buf = Bigstring.of_string compressed in
    match
      Deflate.decompress_bigstring_direct (create `Client []) ~max_size:no_limit buf ~pos:0
        ~len:(Bigstring.length buf)
    with
    | Ok (out, len) ->
      check string (what ^ ", direct") expected (Bigstring.To_string.sub out ~pos:0 ~len)
    | Error _ -> failf "%s, direct: refused" what)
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

let incremental_utf8 () =
  let s = create `Server []
  and c = create `Client [] in
  (* Valid multi-byte UTF-8 spanning well past the 16 KiB initial output buffer. *)
  let valid = String.concat (List.init 10_000 ~f:(fun _ -> "a\xe2\x82\xac\xf0\x9f\x98\x80")) in
  let comp_valid = Deflate.compress s valid in
  let bs_valid = Bigstring.of_string comp_valid in
  (match Deflate.decompress ~check_utf8:true c ~max_size:no_limit comp_valid with
   | Ok out -> check string "valid utf8 bytes" valid out
   | Error _ -> fail "expected valid utf8");
  (match Deflate.decompress_bigstring_direct ~check_utf8:true c ~max_size:no_limit bs_valid ~pos:0 ~len:(Bigstring.length bs_valid) with
   | Ok (bs, len) -> check string "valid utf8 direct" valid (Bigstring.To_string.sub bs ~pos:0 ~len)
   | Error _ -> fail "expected valid utf8 direct");
  (* Invalid UTF-8 at byte 0 followed by 4 MiB of compressible zeros: must fail
     early with Invalid_utf8 without allocating 4 MiB! *)
  let s2 = create `Server []
  and c2 = create `Client [] in
  let bomb_bad = "\xff" ^ String.make (4 * 1024 * 1024) 'a' in
  let comp_bad = Deflate.compress s2 bomb_bad in
  let bs_bad = Bigstring.of_string comp_bad in
  Gc.full_major ();
  let before = (Gc.stat ()).major_words in
  (match Deflate.decompress ~check_utf8:true c2 ~max_size:no_limit comp_bad with
   | Error Invalid_utf8 -> ()
   | _ -> fail "expected Invalid_utf8");
  let after = (Gc.stat ()).major_words in
  check bool "aborted early before 4 MiB" true (Float.( < ) (after -. before) 100_000.);
  let c3 = create `Client [] in
  (match Deflate.decompress_bigstring_direct ~check_utf8:true c3 ~max_size:no_limit bs_bad ~pos:0 ~len:(Bigstring.length bs_bad) with
   | Error Invalid_utf8 -> ()
   | _ -> fail "expected Invalid_utf8 direct");
  Deflate.close s;
  Deflate.close c;
  Deflate.close s2;
  Deflate.close c2;
  Deflate.close c3
;;

let direct_and_slice_api () =
  let s = create `Server []
  and c = create `Client [] in
  List.iter messages ~f:(fun m ->
    let padded = "xx" ^ m ^ "yy" in
    let b, clen = Deflate.compress_slice_into s padded ~pos:2 ~len:(String.length m) in
    let bs_out =
      match
        Deflate.decompress_bigstring_direct c ~max_size:no_limit b ~pos:0 ~len:clen
      with
      | Ok x -> x
      | Error _ -> fail "decompress_bigstring_direct failed"
    in
    check string "slice -> bigstring_direct" m
      (Bigstring.To_string.sub (fst bs_out) ~pos:0 ~len:(snd bs_out));
    let bs_in = Bigstring.of_string padded in
    let b2, clen2 = Deflate.compress_bigstring_into c bs_in ~pos:2 ~len:(String.length m) in
    let out =
      match Deflate.decompress_bigstring s ~max_size:no_limit b2 ~pos:0 ~len:clen2 with
      | Ok x -> x
      | Error _ -> fail "decompress_bigstring failed"
    in
    check string "bs -> decompress_bigstring" m out;
    Deflate.trim s;
    Deflate.trim c);
  Deflate.close s;
  Deflate.close c
;;

let deflate_buffer_boundary () =
  (* Exercise incompressible payloads around the 16 KiB initial deflate buffer
     boundary (where the first deflate step fills the output buffer exactly). *)
  let rand = Random.State.make [| 12345 |] in
  let noise =
    String.init 16_400 ~f:(fun _ -> Char.of_int_exn (Random.State.int rand 256))
  in
  for len = 16_370 to 16_390 do
    let s1 = create `Server []
    and c1 = create `Client [] in
    let msg = String.sub noise ~pos:0 ~len in
    let b, clen = Deflate.compress_slice_into s1 msg ~pos:0 ~len in
    (match Deflate.decompress_bigstring c1 ~max_size:no_limit b ~pos:0 ~len:clen with
     | Ok plain -> check string (sprintf "16KiB boundary len=%d" len) msg plain
     | Error _ -> failf "16KiB boundary len=%d failed" len);
    Deflate.close s1;
    Deflate.close c1
  done
;;

let () =
  run "permessage-deflate"
    [ "round trip", round_trips
    ; ( "RFC 7692"
      , [ test_case "examples" `Quick rfc_examples
        ; test_case "odd ends" `Quick odd_ends
        ; test_case "a final block over a full output" `Quick
            final_block_over_a_full_output
        ; test_case "empty final blocks" `Quick empty_final_blocks
        ; test_case "limits" `Quick limits
        ; test_case "a refused message frees its memory" `Quick refusal_frees
        ; test_case "closing frees the output buffer" `Quick closing_frees
        ; test_case "negotiation" `Quick negotiation
        ; test_case "answers" `Quick answers
        ; test_case "a promised window" `Quick promised_window
        ; test_case "incremental UTF-8 aborts early" `Quick incremental_utf8
        ; test_case "16 KiB deflate buffer boundary" `Quick deflate_buffer_boundary
        ; test_case "direct and slice API" `Quick direct_and_slice_api
        ] )
    ]
;;
