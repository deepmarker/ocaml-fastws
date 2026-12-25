open Core
open Alcotest
open Fastws

let key = "\x01\x02\x03\x04"

(* The stdlib's validator is the reference. Random bytes are seldom valid, so
   the pieces are characters, some of them broken. *)
let utf8_agrees_with_stdlib () =
  let pieces =
    [| "a"
     ; "abcdefghijklmnopqrstuvwxyz0123456789"
     ; "\xc3\xa9"
     ; "\xe2\x82\xac"
     ; "\xf0\x9f\x98\x80"
     ; "\xed\x9f\xbf"
     ; "\xf4\x8f\xbf\xbf"
     ; "\x80"
     ; "\xc0\x80"
     ; "\xc3"
     ; "\xe0\x80\x80"
     ; "\xed\xa0\x80"
     ; "\xf4\x90\x80\x80"
     ; "\xf0\x80\x80\x80"
     ; "\xf5"
     ; "\xff"
     ; "\xe2\x82"
    |]
  in
  let rand = Random.State.make [| 42 |] in
  let valid = ref 0 in
  for _ = 1 to 50_000 do
    let among = if Random.State.bool rand then 7 else Array.length pieces in
    let s =
      List.init (Random.State.int rand 8) ~f:(fun _ ->
        pieces.(Random.State.int rand among))
      |> String.concat
    in
    let expected = Stdlib.String.is_valid_utf_8 s in
    if expected then incr valid;
    let b = Bytes.of_string s in
    let cut = Random.State.int rand (String.length s + 1) in
    let t = Utf8.feed Utf8.start b ~pos:0 ~len:cut in
    let t = Utf8.feed t b ~pos:cut ~len:(String.length s - cut) in
    if
      not
        (Bool.equal expected (Utf8.is_complete t) && Bool.equal expected (Utf8.is_valid s))
    then failf "%S cut at %d: expected %b" s cut expected
  done;
  check bool "both kinds were tried" true (!valid > 10_000 && !valid < 45_000)
;;

let mask_in_pieces () =
  let plain = String.init 100 ~f:Char.of_int_exn in
  let expected =
    String.mapi plain ~f:(fun i c ->
      Char.of_int_exn (Char.to_int c lxor Char.to_int key.[i % 4]))
  in
  for cut = 0 to 40 do
    let b = Bytes.of_string ("..." ^ plain ^ "...") in
    Mask.apply key ~offset:0 b ~pos:3 ~len:cut;
    Mask.apply key ~offset:cut b ~pos:(3 + cut) ~len:(100 - cut);
    check string (sprintf "cut at %d" cut) ("..." ^ expected ^ "...") (Bytes.to_string b)
  done
;;

let keys_differ () =
  let key () = Crypto.(to_string (generate 16)) in
  let keys = List.init 1000 ~f:(fun _ -> key ()) in
  check bool "no key twice" false (List.contains_dup keys ~compare:String.compare);
  Stdlib.Random.init 1;
  let a = key () in
  Stdlib.Random.init 1;
  check bool "not Stdlib's generator" false (String.equal a (key ()))
;;

let logs_are_escaped () =
  let text = "é\n[ERROR] x\027[2K, or \xc2\x9b2K" in
  let shown = Format.asprintf "%a" Frame.pp (Frame.String.text text) in
  check
    bool
    "no control character"
    false
    (String.exists shown ~f:(fun c -> Char.(c < ' ')));
  check bool "none in two bytes" false (String.is_substring shown ~substring:"\xc2\x9b");
  check bool "text as it is" true (String.is_substring shown ~substring:"é")
;;

let () =
  run
    "fastws decoder"
    [ ( "parts"
      , [ test_case "UTF-8" `Quick utf8_agrees_with_stdlib
        ; test_case "masking" `Quick mask_in_pieces
        ; test_case "random keys" `Quick keys_differ
        ; test_case "logs" `Quick logs_are_escaped
        ] )
    ]
;;
