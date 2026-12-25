open Fastws
open Alcotest

let payload = ""

let frames =
  let open Frame.String in
  [ "empty text", textf ""
  ; "text with content", textf "test"
  ; "empty continution", createf Continuation ""
  ; "ping", createf Ping ""
  ; "pong", createf Pong ""
  ; "empty close", close ()
  ; "close", closef "bleh"
  ; "unfinished cont", { header = Header.create ~final:false Continuation; payload }
  ; "text with rsv", { header = Header.create ~final:false ~rsv:7 Text; payload }
  ; "empty binary", { header = Header.create ~final:false Binary; payload }
  ; "text 125", textf "%s" (Crypto.generate 125)
  ; "binary 125", binaryf "%s" (Crypto.generate 125)
  ; "text 126", textf "%s" (Crypto.generate 126)
  ; "binary 126", binaryf "%s" (Crypto.generate 126)
  ; "binary 65536", binaryf "%s" (Crypto.generate (1 lsl 16))
  ]
;;

let multiframes =
  let open Frame.String in
  [ "double text", [ textf ""; textf "" ]
  ; "text close", [ textf ""; closef "" ]
  ; "close text", [ closef ""; textf "" ]
  ; "double close", [ closef ""; closef "" ]
  ]
;;

let frame = testable Frame.pp Frame.equal

let roundtrip ?mask descr frames () =
  let pp = Faraday.create 256 in
  List.iter
    (fun { Frame.header; payload } ->
       Format.eprintf "Free bytes_in_buffer %d@." (Faraday.free_bytes_in_buffer pp);
       Header.serialize pp { header with mask };
       match String.length payload with
       | 0 -> ()
       | _ -> Faraday.write_string pp payload)
    frames;
  let buf = Faraday.serialize_to_bigstring pp in
  let len = Bigstringaf.length buf in
  Format.eprintf "buffer is %d bytes long@." len;
  let rec inner acc pos =
    if pos = len
    then List.rev acc
    else (
      Format.eprintf "parse %d@." pos;
      match Header.parse ~pos buf with
      | `Need _ -> failwith "`Need should not be returned"
      | `Ok (t, nb_read) ->
        (match t.length with
         | 0 -> inner ({ Frame.header = t; payload } :: acc) (pos + nb_read)
         | len ->
           Format.eprintf "matched %d@." len;
           let payload = Bytes.create len in
           Bigstringaf.blit_to_bytes buf ~src_off:(pos + nb_read) payload ~dst_off:0 ~len;
           let payload = Bytes.unsafe_to_string payload in
           inner ({ header = t; payload } :: acc) (pos + nb_read + len)))
  in
  let frames' = inner [] 0 in
  check int "roundtrip list size" (List.length frames) (List.length frames');
  List.iter2
    (fun f f' -> check frame descr { f with header = { f.Frame.header with mask } } f')
    frames
    frames'
;;

let roundtrip_unmasked =
  List.map
    (fun (n, f) -> test_case n `Quick (roundtrip n f))
    (List.map (fun (s, f) -> s, [ f ]) frames)
;;

let roundtrip_masked =
  List.map
    (fun (n, f) -> test_case n `Quick (roundtrip ~mask:(Crypto.generate 4) n f))
    (List.map (fun (s, f) -> s, [ f ]) frames)
;;

let roundtrip_unmasked_multi =
  List.map (fun (n, f) -> test_case n `Quick (roundtrip n f)) multiframes
;;

let roundtrip_masked_multi =
  List.map
    (fun (n, f) -> test_case n `Quick (roundtrip ~mask:(Crypto.generate 4) n f))
    multiframes
;;

let close_payload code reason =
  let payload = Bytes.create (2 + String.length reason) in
  Bytes.set_int16_be payload 0 code;
  Bytes.blit_string reason 0 payload 2 (String.length reason);
  Bytes.unsafe_to_string payload
;;

let check_close expected_code expected_reason payload =
  match Close_frame.of_payload payload with
  | Error error -> failf "unexpected close error: %a" Close_frame.pp_error error
  | Ok { code; reason } ->
    check (option int) "code" expected_code code;
    check string "reason" expected_reason reason
;;

(* What does not fit in a control frame is left out, by whole characters. *)
let long_reasons () =
  let check_reason what expected reason =
    let frame = Frame.String.close ~status:(Status.NormalClosure, Some reason) () in
    let same = Frame.String.closef "%s" reason in
    check string what same.payload frame.payload;
    check int (what ^ ": length") (String.length frame.payload) frame.header.length;
    check_close (Some 1000) expected frame.payload
  in
  let a n = String.make n 'a' in
  check_reason "as long as it can be" (a 123) (a 123);
  check_reason "one byte more" (a 123) (a 124);
  check_reason "a character that just fits" (a 121 ^ "\xc3\xa9") (a 121 ^ "\xc3\xa9b");
  check_reason "a character across the limit" (a 121) (a 121 ^ "\xe2\x82\xac")
;;

(* Past the number that comes in one system call. *)
let masking_keys_are_new () =
  let next = masking_keys () in
  let keys = List.init 200 (fun _ -> next ()) in
  check
    (list int)
    "four bytes each"
    (List.map (fun _ -> 4) keys)
    (List.map String.length keys);
  check int "all different" 200 (List.length (List.sort_uniq String.compare keys))
;;

let close_frames =
  [ test_case "long reasons" `Quick long_reasons
  ; test_case "empty" `Quick (fun () -> check_close None "" "")
  ; test_case "standard code and reason" `Quick (fun () ->
      check_close (Some 1000) "done" (close_payload 1000 "done"))
  ; test_case "private code is preserved" `Quick (fun () ->
      check_close
        (Some 4009)
        "subscription limit"
        (close_payload 4009 "subscription limit"))
  ; test_case "one-byte payload is invalid" `Quick (fun () ->
      match Close_frame.of_payload "\001" with
      | Error Close_frame.Payload_length_one -> ()
      | _ -> fail "expected one-byte payload error")
  ; test_case "reserved wire code is invalid" `Quick (fun () ->
      match Close_frame.of_payload (close_payload 1005 "") with
      | Error (Close_frame.Invalid_code 1005) -> ()
      | _ -> fail "expected invalid close code")
  ; test_case "reason must be UTF-8" `Quick (fun () ->
      match Close_frame.of_payload (close_payload 1000 "\255") with
      | Error Close_frame.Invalid_utf8_reason -> ()
      | _ -> fail "expected invalid UTF-8 reason")
  ]
;;

let () =
  run
    "fastws"
    [ "roundtrip", roundtrip_unmasked
    ; "roundtrip_masked", roundtrip_masked
    ; "roundtrip_multi", roundtrip_unmasked_multi
    ; "roundtrip_masked_multi", roundtrip_masked_multi
    ; "close frames", close_frames
    ; "masking", [ test_case "keys" `Quick masking_keys_are_new ]
    ]
;;
