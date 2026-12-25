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

let () = run "fastws decoder" [ "parts", [ test_case "random keys" `Quick keys_differ ] ]
