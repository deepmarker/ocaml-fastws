(* What a receiver makes of a peer's bytes: the messages it delivers, or the
   status it closes with. Every case is fed whole, then one byte at a time, and
   must come out the same: TCP cuts where it likes. *)

open Core
open Alcotest
open Fastws
module Decoder = Fastws_async__.Decoder
module Deflate = Fastws_async__.Permessage_deflate

let key = "\x01\x02\x03\x04"

let frame ?(final = true) ?(rsv = 0) ?mask opcode payload =
  let length = String.length payload in
  let header = Header.create ~rsv ~final ?mask ~length opcode in
  Frame.to_bytes { header; payload } |> Bytes.to_string
;;

(* Feed as Async's reader does: what is not consumed comes again, with more. *)
let decode ?deflate ?(max_message_size = 1000) ?(role = `Client) ~chunk bytes =
  let deflate =
    Option.map deflate ~f:(fun p -> Deflate.of_params role p |> Result.ok_or_failwith)
  in
  let t = Decoder.create ?deflate ~max_message_size role in
  let buf = Bigstring.of_string bytes in
  let got = Queue.create () in
  let f (fr : Frame.t) =
    Queue.enqueue got (sprintf !"%{sexp:Opcode.t} %s" fr.header.opcode fr.payload)
  in
  let rec go ~pos ~stop =
    match Decoder.feed t buf ~pos ~len:(stop - pos) ~f with
    | Error { status; _ } -> Queue.enqueue got (sprintf "close %d" (Status.to_int status))
    | Ok (`Paused n) -> go ~pos:(pos + n) ~stop
    | Ok ((`Continue | `Consumed _) as progress) ->
      let pos =
        match progress with
        | `Continue -> stop
        | `Consumed (n, _) -> pos + n
      in
      if stop < String.length bytes
      then go ~pos ~stop:(Int.min (String.length bytes) (stop + chunk))
  in
  go ~pos:0 ~stop:(Int.min chunk (String.length bytes));
  Queue.to_list got
;;

let decode_direct ?deflate ?(max_message_size = 1000) ?(role = `Client) ~chunk bytes =
  let deflate =
    Option.map deflate ~f:(fun p -> Deflate.of_params role p |> Result.ok_or_failwith)
  in
  let t = Decoder.create ?deflate ~max_message_size role in
  let buf = Bigstring.of_string bytes in
  let got = Queue.create () in
  let on_message opcode bs ~pos ~len =
    let payload = Bigstring.To_string.sub bs ~pos ~len in
    Queue.enqueue got (sprintf !"%{sexp:Opcode.t} %s" opcode payload)
  in
  let on_control (fr : Frame.t) =
    Queue.enqueue got (sprintf !"%{sexp:Opcode.t} %s" fr.header.opcode fr.payload)
  in
  let rec go ~pos ~stop =
    match Decoder.feed_direct t buf ~pos ~len:(stop - pos) ~on_message ~on_control with
    | Error { status; _ } -> Queue.enqueue got (sprintf "close %d" (Status.to_int status))
    | Ok (`Paused n) -> go ~pos:(pos + n) ~stop
    | Ok ((`Continue | `Consumed _) as progress) ->
      let pos =
        match progress with
        | `Continue -> stop
        | `Consumed (n, _) -> pos + n
      in
      if stop < String.length bytes
      then go ~pos ~stop:(Int.min (String.length bytes) (stop + chunk))
  in
  go ~pos:0 ~stop:(Int.min chunk (String.length bytes));
  Queue.to_list got
;;

let case ?deflate ?max_message_size ?role name frames expected =
  let bytes = String.concat frames in
  let run () =
    List.iter
      [ String.length bytes; 1; 3; 7 ]
      ~f:(fun chunk ->
        check (list string)
          (sprintf "in chunks of %d" chunk)
          expected
          (decode ?deflate ?max_message_size ?role ~chunk bytes);
        check (list string)
          (sprintf "direct in chunks of %d" chunk)
          expected
          (decode_direct ?deflate ?max_message_size ?role ~chunk bytes))
  in
  test_case name `Quick run
;;

(* A close with a reason may come between two fragments: some servers send
   {"reason":"inbound queue full"} so. *)
let messages =
  let text = frame Text in
  [ case "two messages" [ text "a"; frame Binary "\255" ] [ "Text a"; "Binary \255" ]
  ; case "empty" [ text "" ] [ "Text " ]
  ; case "fragments"
      [ frame ~final:false Text "he"
      ; frame ~final:false Continuation ""
      ; frame Continuation "llo"
      ]
      [ "Text hello" ]
  ; case "a ping between fragments"
      [ frame ~final:false Text "a"; frame Ping "hb"; frame Continuation "b" ]
      [ "Ping hb"; "Text ab" ]
  ; case "a close with a reason between fragments"
      [ frame ~final:false Binary "a"
      ; frame Close "\003\232full"
      ; frame Continuation "b"
      ]
      [ "Close \003\232full"; "Binary ab" ]
  ; case "masked, to a server" ~role:`Server
      [ frame ~mask:key Text "hello" ]
      [ "Text hello" ]
  ; case "masked UTF-8 across a 32-byte boundary" ~role:`Server
      [ frame ~mask:key Text (String.make 31 'a' ^ "\xf4\x8f\xbf\xbf") ]
      [ "Text " ^ String.make 31 'a' ^ "\xf4\x8f\xbf\xbf" ]
  ; case "a character over two fragments"
      [ frame ~final:false Text "\xe2\x82"; frame Continuation "\xac" ]
      [ "Text \xe2\x82\xac" ]
  ; case "16-bit length" [ text (String.make 300 'x') ] [ "Text " ^ String.make 300 'x' ]
  ]
;;

let violations =
  let bad = [ "close 1002" ] in
  [ case "unmasked, to a server" ~role:`Server [ frame Text "a" ] bad
  ; case "masked, to a client" [ frame ~mask:key Text "a" ] bad
  ; case "a short payload in a 16-bit length" [ "\x81\x7e\x00\x01a" ] bad
  ; case "125 bytes in a 16-bit length" [ "\x81\x7e\x00\x7d" ^ String.make 125 'a' ] bad
  ; case "a short payload in a 64-bit length"
      [ "\x81\x7f" ^ String.make 7 '\x00' ^ "\x01a" ]
      bad
  ; case "a masked non-minimal length" ~role:`Server
      [ "\x81\xfe\x00\x01" ^ key ^ "\x60" ]
      bad
  ; case "a 64-bit length with MSB set" [ "\x82\x7f\xff\xff\xff\xff\xff\xff\xff\xff" ] bad
  ; case "MSB set even without a size limit" ~max_message_size:Int.max_value
      [ "\x82\x7f\x80\x00\x00\x00\x00\x00\x00\x01a" ]
      bad
  ; case "an orphan continuation" [ frame Continuation "a" ] bad
  ; case "interleaved messages" [ frame ~final:false Text "a"; frame Text "b" ] bad
  ; case "a fragmented ping" [ frame ~final:false Ping "a" ] bad
  ; case "a ping of 126 bytes" [ frame Ping (String.make 126 'a') ] bad
  ; case "a reserved opcode" [ frame (Nonctrl 3) "" ] bad
  ; case "a reserved control opcode" [ frame (Ctrl 11) "" ] bad
  ; case "what came before still counts"
      [ frame Text "a"; frame Continuation "" ]
      ("Text a" :: bad)
  ; case "invalid UTF-8" [ frame Text "a\xff" ] [ "close 1007" ]
  ; case "masked UTF-8 surrogate" ~role:`Server
      [ frame ~mask:key Text (String.make 31 'a' ^ "\xed\xa0\x80") ]
      [ "close 1007" ]
  ; case "a character cut short" [ frame Text "\xe2\x82" ] [ "close 1007" ]
  ; case "not in binary" [ frame Binary "\xff" ] [ "Binary \xff" ]
  ]
;;

(* The verdict comes with the byte that settles it, not with the end of a frame
   that a peer may never send (Autobahn 6.4). *)
let fails_fast () =
  let whole = frame Text ("\xff" ^ String.make 100 'a') in
  check (list string) "after the first bytes" [ "close 1007" ]
    (decode ~chunk:3 (String.prefix whole 3))
;;

(* The decoder of a connection that failed lives on until the connection is
   closed. *)
let a_violation_frees () =
  let check_kept what last =
    let t = Decoder.create ~max_message_size:10_000_000 `Client in
    let bytes = frame ~final:false Text (String.make 1_000_000 'a') ^ last in
    let buf = Bigstring.of_string bytes in
    (match Decoder.feed t buf ~pos:0 ~len:(String.length bytes) ~f:ignore with
     | Error _ -> ()
     | Ok _ -> failf "%s: no violation" what);
    let kept = Obj.reachable_words (Obj.repr t) * Sys.word_size_in_bits / 8 in
    check bool what true (kept < 1_000)
  in
  check_kept "of the protocol" (frame Text "b");
  check_kept "of UTF-8, at the end" (frame Continuation "\xe2");
  check_kept "of UTF-8, inside a frame" (String.prefix (frame Continuation "\xffbc") 3)
;;

(* Stopping after a Close frame discards the partial fragmented message and does
   not decode or decompress anything that follows in the same chunk. *)
let stop_frees_and_halts () =
  let t = Decoder.create ~max_message_size:10_000_000 `Client in
  let bytes =
    frame ~final:false Text (String.make 1_000_000 'a') ^ frame Close "" ^ frame Text "late"
  in
  let buf = Bigstring.of_string bytes in
  let stopped = ref false in
  let seen = ref [] in
  let f (fr : Frame.t) =
    seen := fr.header.opcode :: !seen;
    if Frame.is_close fr then stopped := true
  in
  (match
     Decoder.feed ~stop:(fun () -> !stopped) t buf ~pos:0 ~len:(String.length bytes) ~f
   with
   | Ok `Continue -> ()
   | Ok (`Consumed _ | `Paused _) | Error _ -> fail "expected stopped continue");
  check int "only the Close was delivered" 1 (List.length !seen);
  let kept = Obj.reachable_words (Obj.repr t) * Sys.word_size_in_bits / 8 in
  check bool "partial fragment freed" true (kept < 1_000)
;;

(* A large announced length does not reserve megabytes after one payload byte. *)
let fake_header_bounds_reservation () =
  let t = Decoder.create ~max_message_size:10_000_000 `Client in
  (* 4 MiB announced, only 1 byte sent *)
  let bytes = "\x82\x7f\x00\x00\x00\x00\x00\x40\x00\x00a" in
  let buf = Bigstring.of_string bytes in
  (match Decoder.feed t buf ~pos:0 ~len:(String.length bytes) ~f:ignore with
   | Ok `Continue -> ()
   | Ok (`Consumed _ | `Paused _) | Error _ -> fail "expected partial frame");
  let kept = Obj.reachable_words (Obj.repr t) * Sys.word_size_in_bits / 8 in
  check bool (sprintf "reserved %d bytes" kept) true (kept < 100_000)
;;

let negative_max_size () =
  check_raises "negative max_message_size"
    (Invalid_argument "Decoder.create: negative max_message_size") (fun () ->
      ignore (Decoder.create ~max_message_size:(-1) `Client))
;;

let deflate = []

let reserved_bits =
  let hello = "\xf2\x48\xcd\xc9\xc9\x07\x00" in
  [ case "rsv1 is compression, once agreed" ~deflate
      [ frame ~rsv:4 Text hello ]
      [ "Text Hello" ]
  ; case "and only on the first fragment" ~deflate
      [ frame ~final:false ~rsv:4 Text "\xf2\x48\xcd"
      ; frame Continuation "\xc9\xc9\x07\x00"
      ]
      [ "Text Hello" ]
  ; case "not agreed" [ frame ~rsv:4 Text hello ] [ "close 1002" ]
  ; case "on a ping" ~deflate [ frame ~rsv:4 Ping "" ] [ "close 1002" ]
  ; case "on a continuation" ~deflate
      [ frame ~final:false Text "a"; frame ~rsv:4 Continuation "b" ]
      [ "close 1002" ]
  ; case "corrupt" ~deflate [ frame ~rsv:4 Text "\xff\xff\xff" ] [ "close 1007" ]
  ]
  @ List.map [ 1; 2; 3; 5; 6; 7 ] ~f:(fun rsv ->
    case (sprintf "rsv %d" rsv) ~deflate [ frame ~rsv Text "" ] [ "close 1002" ])
;;

let compress plain =
  let t = Deflate.of_params `Server [] |> Result.ok_or_failwith in
  Exn.protect ~f:(fun () -> Deflate.compress t plain) ~finally:(fun () -> Deflate.close t)
;;

let bomb () = compress (String.make 1_000_000 'a')

let sizes =
  let a n = String.make n 'a' in
  let big = [ "close 1009" ] in
  (* Two bytes more once compressed. *)
  let ten = compress "abcdefghij" in
  [ case "at the limit" ~max_message_size:10 [ frame Text (a 10) ] [ "Text " ^ a 10 ]
  ; case "over it" ~max_message_size:10 [ frame Text (a 11) ] big
  ; case "over it in fragments" ~max_message_size:10
      [ frame ~final:false Text (a 6); frame Continuation (a 6) ]
      big
  ; case "a header is enough" [ "\x82\x7f\x00\x00\x00\x10\x00\x00\x00\x00" ] big
  ; case "2^62" [ "\x82\x7f\x40\x00\x00\x00\x00\x00\x00\x00" ] big
  ; case "a zip bomb" ~max_message_size:10_000 ~deflate
      [ frame ~rsv:4 Text (bomb ()) ]
      big
  ; case "at the limit, over it compressed" ~max_message_size:10 ~deflate
      [ frame ~rsv:4 Text ten ]
      [ "Text abcdefghij" ]
  ; case "the same in fragments" ~max_message_size:10 ~deflate
      [ frame ~final:false ~rsv:4 Text (String.prefix ten 6)
      ; frame Continuation (String.drop_prefix ten 6)
      ]
      [ "Text abcdefghij" ]
  ; case "over it once decompressed" ~max_message_size:10 ~deflate
      [ frame ~rsv:4 Text (compress "abcdefghijk") ]
      big
  ; case "a compressed header is enough" ~max_message_size:10 ~deflate [ "\xc1\x4d" ] big
  ; case "no limit" ~max_message_size:Int.max_value ~deflate
      [ frame ~rsv:4 Text ten ]
      [ "Text abcdefghij" ]
  ]
;;

(* Each message is within the limit, and all of them are in one small chunk: they
   come a megabyte or so at a time. *)
let large_messages_pause () =
  let create role = Deflate.of_params role [] |> Result.ok_or_failwith in
  let message = Deflate.compress (create `Server) (String.make 300_000 'a') in
  let batches count =
    let bytes = String.concat (List.init count ~f:(fun _ -> frame ~rsv:4 Text message)) in
    let buf = Bigstring.of_string bytes in
    let t = Decoder.create ~deflate:(create `Client) ~max_message_size:300_000 `Client in
    let rec go pos =
      let given = ref 0 in
      let f { Frame.payload; _ } = given := !given + String.length payload in
      match Decoder.feed t buf ~pos ~len:(String.length bytes - pos) ~f with
      | Ok (`Paused n) -> !given :: go (pos + n)
      | Ok `Continue -> [ !given ]
      | Ok (`Consumed _) | Error _ -> fail "whole messages"
    in
    go 0
  in
  check (list int) "ten" [ 1_200_000; 1_200_000; 600_000 ] (batches 10);
  check (list int) "none left to pause for" [ 1_200_000 ] (batches 4)
;;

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
  check bool "no control character" false
    (String.exists shown ~f:(fun c -> Char.(c < ' ')));
  check bool "none in two bytes" false (String.is_substring shown ~substring:"\xc2\x9b");
  check bool "text as it is" true (String.is_substring shown ~substring:"é")
;;

(* Three dots only where something is missing, and never part of a character. *)
let long_logs_are_cut () =
  let check_shown what text expected =
    let shown = Format.asprintf "%a" Frame.pp (Frame.String.text text) in
    let ending = String.drop_prefix shown (String.rindex_exn shown '<') in
    check string what ("<" ^ expected ^ ">") ending
  in
  let a n = String.make n 'a' in
  check_shown "whole" (a 4096) (a 4096);
  check_shown "one byte more" (a 4097) (a 4096 ^ "...");
  check_shown "a character that just fits" (a 4094 ^ "éb") (a 4094 ^ "é...");
  check_shown "a character across the limit" (a 4095 ^ "éb") (a 4095 ^ "...")
;;

let () =
  run "fastws decoder"
    [ "messages", messages
    ; ( "violations"
      , test_case "fails fast" `Quick fails_fast
        :: test_case "frees" `Quick a_violation_frees
        :: test_case "stop frees and halts" `Quick stop_frees_and_halts
        :: violations )
    ; "reserved bits", reserved_bits
    ; ( "sizes"
      , test_case "large messages pause" `Quick large_messages_pause
        :: test_case "fake header bounds reservation" `Quick fake_header_bounds_reservation
        :: test_case "negative max_message_size" `Quick negative_max_size
        :: sizes )
    ; ( "parts"
      , [ test_case "UTF-8" `Quick utf8_agrees_with_stdlib
        ; test_case "masking" `Quick mask_in_pieces
        ; test_case "random keys" `Quick keys_differ
        ; test_case "logs" `Quick logs_are_escaped
        ; test_case "long logs" `Quick long_logs_are_cut
        ] )
    ]
;;
