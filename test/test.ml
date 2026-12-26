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

let feed_utf8 ?(pos = 0) ?len t b =
  let len = Option.value len ~default:(Bytes.length b - pos) in
  Utf8.feed t b ~pos ~len
;;

let utf8_of_uchar c =
  let b = Bytes.create (Uchar.utf_8_byte_length c) in
  ignore (Bytes.set_utf_8_uchar b 0 c);
  b
;;

(* A cut inside a character leaves it neither whole nor invalid. *)
let every_character () =
  let check_cut c b cut =
    let first = feed_utf8 Utf8.start b ~len:cut in
    let is_between = cut = 0 || cut = Bytes.length b in
    if
      Utf8.is_invalid first
      || Utf8.is_complete first <> is_between
      || not (Utf8.is_complete (feed_utf8 first b ~pos:cut))
    then failf "U+%04X cut at %d" (Uchar.to_int c) cut
  in
  let rec from c =
    let b = utf8_of_uchar c in
    for cut = 0 to Bytes.length b do
      check_cut c b cut
    done;
    if not (Uchar.equal c Uchar.max) then from (Uchar.succ c)
  in
  from Uchar.min
;;

(* Every byte after every beginning of a character, so that each is refused at
   the first byte that no character has there, neither before nor after. A string
   can go on if one of [endings] makes it valid for the stdlib. *)
let every_next_byte () =
  let endings = [ ""; "\x80"; "\x80\x80"; "\x80\x80\x80"; "\xa0\x80"; "\x90\x80\x80" ] in
  let check_string s =
    let t = feed_utf8 Utf8.start (Bytes.of_string s) in
    let can_go_on = List.exists (fun e -> String.is_valid_utf_8 (s ^ e)) endings in
    if
      Utf8.is_invalid t = can_go_on
      || Utf8.is_complete t <> String.is_valid_utf_8 s
      || Utf8.is_valid s <> String.is_valid_utf_8 s
    then failf "%S" s
  in
  let bytes = List.init 256 (fun i -> String.make 1 (Char.chr i)) in
  let beginnings = [ ""; "\xe1\x80"; "\xf1\x80"; "\xf1\x80\x80" ] @ bytes in
  List.iter (fun s -> List.iter (fun byte -> check_string (s ^ byte)) bytes) beginnings
;;

(* ASCII is skipped many bytes at a time: a byte that is not must be seen
   wherever it is, and those on either side of the slice must not. *)
let every_slice () =
  for pos = 0 to 8 do
    for len = 0 to 80 do
      let slice = Bytes.make (pos + len + 40) '\xff' in
      Bytes.fill slice pos len 'a';
      let feed () = feed_utf8 Utf8.start slice ~pos ~len in
      if not (Utf8.is_complete (feed ())) then failf "%d bytes at %d" len pos;
      for bad = pos to pos + len - 1 do
        Bytes.set slice bad '\x80';
        if not (Utf8.is_invalid (feed ())) then failf "%d of %d bytes at %d" bad len pos;
        Bytes.set slice bad 'a'
      done
    done
  done
;;

let feeding_allocates_nothing () =
  let b = Bytes.of_string (String.make 100 'a' ^ "\xe2\x82\xac" ^ String.make 10 'a') in
  let before = Gc.minor_words () in
  for _ = 1 to 10_000 do
    ignore (Sys.opaque_identity (Utf8.feed Utf8.start b ~pos:0 ~len:(Bytes.length b)))
  done;
  check bool "less than a word a call" true (Gc.minor_words () -. before < 10_000.)
;;

let utf8 =
  [ test_case "every character, cut anywhere" `Quick every_character
  ; test_case "every next byte" `Quick every_next_byte
  ; test_case "every slice" `Quick every_slice
  ; test_case "no allocation" `Quick feeding_allocates_nothing
  ]
;;

let () =
  run
    "fastws"
    [ "roundtrip", roundtrip_unmasked
    ; "roundtrip_masked", roundtrip_masked
    ; "roundtrip_multi", roundtrip_unmasked_multi
    ; "roundtrip_masked_multi", roundtrip_masked_multi
    ; "UTF-8", utf8
    ; "close frames", close_frames
    ; "masking", [ test_case "keys" `Quick masking_keys_are_new ]
    ]
;;
