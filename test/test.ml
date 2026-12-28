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
    frames frames'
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
  check (list int) "four bytes each"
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
      check_close (Some 4009) "subscription limit"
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
  let bs = Bigstringaf.create 4 in
  let check_cut c b cut =
    let first = feed_utf8 Utf8.start b ~len:cut in
    let first_bs = Utf8.feed_bigstring Utf8.start bs ~pos:0 ~len:cut in
    let is_between = cut = 0 || cut = Bytes.length b in
    let len = Bytes.length b - cut in
    if
      Utf8.is_invalid first
      || Utf8.is_invalid first_bs
      || Utf8.is_complete first <> is_between
      || Utf8.is_complete first_bs <> is_between
      || not (Utf8.is_complete (feed_utf8 first b ~pos:cut))
      || not (Utf8.is_complete (Utf8.feed_bigstring first_bs bs ~pos:cut ~len))
    then failf "U+%04X cut at %d" (Uchar.to_int c) cut
  in
  let rec from c =
    let b = utf8_of_uchar c in
    Bigstringaf.blit_from_bytes b ~src_off:0 bs ~dst_off:0 ~len:(Bytes.length b);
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
  let bs = Bigstringaf.create 7 in
  let check_string s =
    let t = feed_utf8 Utf8.start (Bytes.of_string s) in
    let len = String.length s in
    Bigstringaf.blit_from_string s ~src_off:0 bs ~dst_off:1 ~len;
    let u = Utf8.feed_bigstring Utf8.start bs ~pos:1 ~len in
    let can_go_on = List.exists (fun e -> String.is_valid_utf_8 (s ^ e)) endings in
    let complete = String.is_valid_utf_8 s in
    if
      Utf8.is_invalid t = can_go_on
      || Utf8.is_invalid u = can_go_on
      || Utf8.is_complete t <> complete
      || Utf8.is_complete u <> complete
      || Utf8.is_valid s <> complete
    then failf "%S" s
  in
  let bytes = List.init 256 (fun i -> String.make 1 (Char.chr i)) in
  let beginnings = [ ""; "\xe1\x80"; "\xf1\x80"; "\xf1\x80\x80" ] @ bytes in
  List.iter
    (fun prefix ->
       List.iter
         (fun byte ->
            let s = prefix ^ byte in
            check_string s;
            (* Exercise the same byte in the fast path with all continuations
               present, including the restricted second bytes of E0/ED/F0/F4. *)
            check_string (s ^ "\x80");
            check_string (s ^ "\x80\x80"))
         bytes)
    beginnings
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
  let bs = Bigstringaf.of_string ~off:0 ~len:(Bytes.length b) (Bytes.to_string b) in
  let before = Gc.minor_words () in
  for _ = 1 to 10_000 do
    ignore (Sys.opaque_identity (Utf8.feed Utf8.start b ~pos:0 ~len:(Bytes.length b)))
  done;
  check bool "less than a word a call (bytes)" true (Gc.minor_words () -. before < 10_000.);
  let before_bs = Gc.minor_words () in
  for _ = 1 to 10_000 do
    ignore (Sys.opaque_identity (Utf8.feed_bigstring Utf8.start bs ~pos:0 ~len:(Bigstringaf.length bs)))
  done;
  check bool "less than a word a call (bigstring)" true (Gc.minor_words () -. before_bs < 10_000.)
;;

let bigstring_agrees_with_bytes () =
  for pos = 0 to 8 do
    for len = 0 to 80 do
      let slice = Bytes.make (pos + len + 40) '\xff' in
      Bytes.fill slice pos len 'a';
      let bs = Bigstringaf.of_string ~off:0 ~len:(Bytes.length slice) (Bytes.to_string slice) in
      if not (Utf8.is_valid_bigstring bs ~pos ~len) then failf "valid %d at %d" len pos;
      for bad = pos to pos + len - 1 do
        Bigstringaf.set bs bad '\x80';
        if Utf8.is_valid_bigstring bs ~pos ~len then failf "invalid %d of %d at %d" bad len pos;
        Bigstringaf.set bs bad 'a'
      done
    done
  done;
  let mixed = "hello \xc3\xa9 \xe2\x82\xac \xf0\x9f\x98\x80 world" in
  let bs = Bigstringaf.of_string ~off:0 ~len:(String.length mixed) mixed in
  check bool "valid mixed" true (Utf8.is_valid_bigstring bs ~pos:0 ~len:(String.length mixed));
  for cut = 0 to String.length mixed do
    let s1 = Utf8.feed_bigstring Utf8.start bs ~pos:0 ~len:cut in
    let s2 = Utf8.feed_bigstring s1 bs ~pos:cut ~len:(String.length mixed - cut) in
    check bool (Printf.sprintf "mixed cut %d" cut) true (Utf8.is_complete s2)
  done
;;

let mask_no_alloc_and_blits () =
  let key_str = "\x12\x34\x56\x78" in
  let key_bytes = Bytes.of_string ("XX" ^ key_str ^ "YY") in
  let key_bs = Bigstringaf.of_string ~off:0 ~len:8 ("XX" ^ key_str ^ "YY") in
  let b = Bytes.make 256 'a' in
  let before = Gc.minor_words () in
  for _ = 1 to 10_000 do
    Mask.apply key_str ~offset:0 b ~pos:0 ~len:256
  done;
  check bool "Mask.apply allocates nothing" true (Gc.minor_words () -. before < 10_000.);
  for offset = 0 to 3 do
    for len = 0 to 80 do
      let plain_str = String.init len (fun i -> Char.chr ((i * 7 + 3) mod 128)) in
      let expected =
        String.init len (fun i ->
          Char.chr (Char.code plain_str.[i] lxor Char.code key_str.[(i + offset) land 3]))
      in
      let src_str = "ZZ" ^ plain_str ^ "WW" in
      let src_bytes = Bytes.of_string src_str in
      let src_bs = Bigstringaf.of_string ~off:0 ~len:(String.length src_str) src_str in
      let dst_bytes = Bytes.make (len + 4) '\xee' in
      Mask.blit_string_to_bytes ~key:key_str ~key_pos:0 ~offset ~src:src_str ~src_pos:2 ~dst:dst_bytes ~dst_pos:2 ~len;
      check string "blit_string_to_bytes" expected (Bytes.sub_string dst_bytes 2 len);
      Bytes.fill dst_bytes 0 (Bytes.length dst_bytes) '\xee';
      Mask.blit_string_to_bytes_from_bytes_key ~key:key_bytes ~key_pos:2 ~offset
        ~src:src_str ~src_pos:2 ~dst:dst_bytes ~dst_pos:2 ~len;
      check string "string to bytes with bytes key" expected
        (Bytes.sub_string dst_bytes 2 len);
      let dst_bs = Bigstringaf.create (len + 4) in
      Mask.blit_string_to_bigstring_from_bytes_key ~key:key_bytes ~key_pos:2 ~offset ~src:src_str ~src_pos:2 ~dst:dst_bs ~dst_pos:2 ~len;
      check string "blit_string_to_bigstring_from_bytes_key" expected (Bigstringaf.substring dst_bs ~off:2 ~len);
      Mask.blit_bytes_to_bigstring_from_bytes_key ~key:key_bytes ~key_pos:2 ~offset ~src:src_bytes ~src_pos:2 ~dst:dst_bs ~dst_pos:2 ~len;
      check string "blit_bytes_to_bigstring_from_bytes_key" expected (Bigstringaf.substring dst_bs ~off:2 ~len);
      Mask.blit_bigstring_to_bigstring_from_bytes_key ~key:key_bytes ~key_pos:2 ~offset ~src:src_bs ~src_pos:2 ~dst:dst_bs ~dst_pos:2 ~len;
      check string "blit_bigstring_to_bigstring_from_bytes_key" expected (Bigstringaf.substring dst_bs ~off:2 ~len);
      (* Unmask back from dst_bs and verify ASCII check *)
      let unmasked_b = Bytes.create len in
      let ascii1 = Mask.blit_bigstring_to_bytes_check_ascii ~key:key_bs ~key_pos:2 ~offset ~src:dst_bs ~src_pos:2 ~dst:unmasked_b ~dst_pos:0 ~len in
      check string "unmask to bytes" plain_str (Bytes.to_string unmasked_b);
      check bool "all ascii (bytes)" true ascii1;
      let unmasked_bs = Bigstringaf.create len in
      let ascii2 = Mask.blit_bigstring_to_bigstring_check_ascii ~key:key_bs ~key_pos:2 ~offset ~src:dst_bs ~src_pos:2 ~dst:unmasked_bs ~dst_pos:0 ~len in
      check string "unmask to bs" plain_str (Bigstringaf.substring unmasked_bs ~off:0 ~len);
      check bool "all ascii (bs)" true ascii2;
      if len > 0
      then (
        let hi_pos = len / 2 in
        let b_masked = Bigstringaf.get dst_bs (2 + hi_pos) in
        Bigstringaf.set dst_bs (2 + hi_pos) (Char.chr (Char.code b_masked lxor 0x80));
        let a1 = Mask.blit_bigstring_to_bytes_check_ascii ~key:key_bs ~key_pos:2 ~offset ~src:dst_bs ~src_pos:2 ~dst:unmasked_b ~dst_pos:0 ~len in
        let a2 = Mask.blit_bigstring_to_bigstring_check_ascii ~key:key_bs ~key_pos:2 ~offset ~src:dst_bs ~src_pos:2 ~dst:unmasked_bs ~dst_pos:0 ~len in
        check bool "non-ascii detected (bytes)" false a1;
        check bool "non-ascii detected (bs)" false a2)
    done
  done;
  let big_src = Bigstringaf.of_string ~off:0 ~len:256 (String.make 256 'a') in
  let big_dst = Bigstringaf.create 256 in
  let before_bs = Gc.minor_words () in
  for _ = 1 to 10_000 do
    ignore
      (Sys.opaque_identity
         (Mask.blit_bigstring_to_bigstring_check_ascii ~key:key_bs ~key_pos:2 ~offset:0
            ~src:big_src ~src_pos:0 ~dst:big_dst ~dst_pos:0 ~len:256))
  done;
  check bool "blit check_ascii allocates nothing" true
    (Gc.minor_words () -. before_bs < 10_000.)
;;

let mask_overlapping_ranges () =
  let input = String.init 100 (fun i -> Char.chr (i land 0x7f)) in
  let key = Bigstringaf.of_string ~off:0 ~len:4 "test" in
  List.iter
    (fun dst_pos ->
       let b = Bigstringaf.of_string ~off:0 ~len:100 input in
       let expected = Bytes.of_string (String.sub input 9 79) in
       Mask.apply "test" ~offset:3 expected ~pos:0 ~len:79;
       let ascii =
         Mask.blit_bigstring_to_bigstring_check_ascii ~key ~key_pos:0 ~offset:3 ~src:b
           ~src_pos:9 ~dst:b ~dst_pos ~len:79
       in
       check bool "ASCII" true ascii;
       check string "masked" (Bytes.to_string expected)
         (Bigstringaf.substring b ~off:dst_pos ~len:79);
       Mask.blit_bigstring_to_bigstring ~key ~key_pos:0 ~offset:3 ~src:b ~src_pos:dst_pos
         ~dst:b ~dst_pos ~len:79;
       check string "unmasked" (String.sub input 9 79)
         (Bigstringaf.substring b ~off:dst_pos ~len:79))
    [ 0; 8; 9 ]
;;

let header_blit_bigstring () =
  let key = Bytes.of_string "XX\x12\x34\x56\x78YY" in
  let bs = Bigstringaf.create 32 in
  let bytes = Bytes.create 32 in
  let check_header length masked =
    let opcode = Fastws.Opcode.Binary in
    let mask = if masked then Some (Bytes.sub_string key 2 4) else None in
    let h = Header.create ~rsv:12 ~final:false ?mask ~length opcode in
    let expected = Bytes.to_string (Header.to_bytes h) in
    check char "RSV cannot set FIN" '\x42' expected.[0];
    let pos = 3 in
    let n, m =
      if masked
      then
        ( Header.blit_masked_bytes ~opcode ~rsv:12 ~final:false ~length ~key ~key_pos:2
            bytes ~pos
        , Header.blit_masked_bigstring ~opcode ~rsv:12 ~final:false ~length ~key
            ~key_pos:2 bs ~pos )
      else
        ( Header.blit_unmasked ~opcode ~rsv:12 ~final:false ~length bytes ~pos
        , Header.blit_unmasked_bigstring ~opcode ~rsv:12 ~final:false ~length bs ~pos )
    in
    check string "bytes" expected (Bytes.sub_string bytes pos n);
    check string "bigstring" expected (Bigstringaf.substring bs ~off:pos ~len:m)
  in
  List.iter
    (fun length ->
       check_header length false;
       check_header length true)
    [ 0; 125; 126; 65535; 65536; 100_000 ];
  check_raises "negative length in to_bytes"
    (Invalid_argument "Header.blit: negative length") (fun () ->
    ignore (Header.to_bytes (Header.create ~length:(-1) Text)));
  check_raises "negative length unmasked"
    (Invalid_argument "Header.blit_unmasked_bigstring: negative length") (fun () ->
    ignore
      (Header.blit_unmasked_bigstring ~opcode:Text ~rsv:0 ~final:true ~length:(-1) bs
         ~pos:0));
  check_raises "negative length masked"
    (Invalid_argument "Header.blit_masked_bigstring: negative length") (fun () ->
    ignore
      (Header.blit_masked_bigstring ~opcode:Text ~rsv:0 ~final:true ~length:(-1) ~key
         ~key_pos:2 bs ~pos:0))
;;

let utf8 =
  [ test_case "every character, cut anywhere" `Quick every_character
  ; test_case "every next byte" `Quick every_next_byte
  ; test_case "every slice" `Quick every_slice
  ; test_case "bigstring agrees with bytes" `Quick bigstring_agrees_with_bytes
  ; test_case "no allocation" `Quick feeding_allocates_nothing
  ]
;;

let () =
  run "fastws"
    [ "roundtrip", roundtrip_unmasked
    ; "roundtrip_masked", roundtrip_masked
    ; "roundtrip_multi", roundtrip_unmasked_multi
    ; "roundtrip_masked_multi", roundtrip_masked_multi
    ; "UTF-8", utf8
    ; "close frames", close_frames
    ; ( "masking"
      , [ test_case "keys" `Quick masking_keys_are_new
        ; test_case "no alloc and single-pass blits" `Quick mask_no_alloc_and_blits
        ; test_case "overlapping ranges in one buffer" `Quick mask_overlapping_ranges
        ; test_case "header blit_bigstring" `Quick header_blit_bigstring
        ] )
    ]
;;
