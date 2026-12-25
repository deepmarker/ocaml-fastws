open Core
open Alcotest
open Fastws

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
      , [ test_case "random keys" `Quick keys_differ
        ; test_case "logs" `Quick logs_are_escaped
        ] )
    ]
;;
