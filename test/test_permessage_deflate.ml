open Core
module Deflate = Fastws_async__.Permessage_deflate

let params no_takeover =
  if no_takeover then [ "server_no_context_takeover", None ] else []
;;

let round_trip ~no_takeover messages =
  let compressor = Deflate.of_params `Server (params no_takeover) in
  let decompressor = Deflate.of_params `Client (params no_takeover) in
  Exn.protect
    ~f:(fun () ->
      List.iter messages ~f:(fun expected ->
        let compressed = Deflate.compress_exn compressor expected in
        let actual =
          Deflate.decompress_exn decompressor ~max_size:Int.max_value compressed
        in
        Alcotest.(check string) "round trip" expected actual))
    ~finally:(fun () ->
      Deflate.close compressor;
      Deflate.close decompressor)
;;

let messages =
  [ ""
  ; "short message"
  ; String.init 256 ~f:(fun i -> Char.of_int_exn (i land 0xff))
  ; String.concat (List.init 32_768 ~f:(fun i -> Int.to_string (i % 100)))
  ]
;;

let bomb () =
  let t = Deflate.of_params `Client [] in
  let bomb = Deflate.compress_exn t (String.make 1_000_000 'a') in
  Alcotest.(check bool) "it is small" true (String.length bomb < 2_000);
  Alcotest.check_raises "and refused" (Failure "message too big") (fun () ->
    ignore (Deflate.decompress_exn t ~max_size:999_999 bomb : string));
  Deflate.close t
;;

let tests =
  [ Alcotest.test_case "context takeover" `Quick (fun () ->
      round_trip ~no_takeover:false messages)
  ; Alcotest.test_case "no context takeover" `Quick (fun () ->
      round_trip ~no_takeover:true messages)
  ; Alcotest.test_case "a zip bomb" `Quick bomb
  ]
;;

let () = Alcotest.run "permessage-deflate" [ "round trip", tests ]
