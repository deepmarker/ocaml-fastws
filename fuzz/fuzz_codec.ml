(* The parts of [fastws], each against the simplest thing that does the same.
   The whole input goes to all of them. *)

open Fastws

let require = Fuzz_main.require
let bigstring s = Bigstringaf.of_string s ~off:0 ~len:(String.length s)

(* The longest header there is. *)
let max_header = 14

let parse_header s =
  match Header.parse (bigstring s) with
  | `Need more ->
    require (more > String.length s && more <= max_header) "header: `Need is wrong";
    None
  | `Ok (header, size) ->
    require (size <= String.length s) "header: longer than the input";
    Some (header, size)
;;

let check_header s =
  if String.length s >= 2
  then (
    match parse_header s with
    | None -> ()
    | Some (header, size) ->
      let again = parse_header (Bytes.to_string (Header.to_bytes header)) in
      require
        (match again with
         | Some (same, _) -> Header.equal header same
         | None -> false)
        "header: not the same once written and read";
      if size > 2
      then
        require
          (Option.is_none (parse_header (String.sub s 0 (size - 1))))
          "header: read from a part of it")
;;

(* The length of the shortest beginning that [Utf8] finds invalid. *)
let first_invalid b =
  let rec go t len =
    if Utf8.is_invalid t
    then Some len
    else if len = Bytes.length b
    then None
    else go (Utf8.feed t b ~pos:len ~len:1) (len + 1)
  in
  go Utf8.start 0
;;

let check_utf8 s =
  let len = String.length s in
  let valid = String.is_valid_utf_8 s in
  require (Utf8.is_valid s = valid) "utf8: not what the standard library says";
  let cut = if len = 0 then 0 else Char.code s.[0] mod (len + 1) in
  let b = Bytes.of_string s in
  let beginning = Utf8.feed Utf8.start b ~pos:0 ~len:cut in
  let in_two = Utf8.feed beginning b ~pos:cut ~len:(len - cut) in
  require (Utf8.is_complete in_two = valid) "utf8: not the same in two pieces";
  match first_invalid b with
  | None -> require (Fuzz_main.begins_utf8 s) "utf8: found invalid too late"
  | Some len ->
    require
      (not (Fuzz_main.begins_utf8 (String.sub s 0 len)))
      "utf8: found invalid wrongly";
    require
      (Fuzz_main.begins_utf8 (String.sub s 0 (len - 1)))
      "utf8: found invalid too late"
;;

let check_mask s =
  if String.length s >= 6
  then (
    let key = String.sub s 0 4 in
    let offset = Char.code s.[4] in
    let len = String.length s - 6 in
    let cut = min len (Char.code s.[5]) in
    (* What is before and behind must not change. *)
    let masked =
      String.init (String.length s) (fun i ->
        if i < 5 || i >= 5 + len
        then s.[i]
        else Char.chr (Char.code s.[i] lxor Char.code key.[(offset + i - 5) mod 4]))
    in
    let b = Bytes.of_string s in
    Mask.apply key ~offset b ~pos:5 ~len:cut;
    Mask.apply key ~offset:(offset + cut) b ~pos:(5 + cut) ~len:(len - cut);
    require (String.equal masked (Bytes.to_string b)) "mask: not byte by byte")
;;

let check_close s =
  let reason_of payload = String.sub payload 2 (String.length payload - 2) in
  (match Close_frame.of_payload s with
   | Error Payload_length_one -> require (String.length s = 1) "close: not one byte"
   | Error (Invalid_code _) -> require (String.length s >= 2) "close: no code"
   | Error Invalid_utf8_reason ->
     require (not (String.is_valid_utf_8 (reason_of s))) "close: the reason is valid"
   | Ok { code = None; reason } -> require (s = "" && reason = "") "close: no code"
   | Ok { code = Some code; reason } ->
     let frame = Frame.String.close ~status:(Status.of_int code, Some reason) () in
     require (String.is_valid_utf_8 reason) "close: the reason is invalid";
     if String.length s <= 125
     then require (String.equal frame.payload s) "close: not the same once written");
  let { Frame.payload; _ } = Frame.String.close ~status:(NormalClosure, Some s) () in
  let reason = reason_of payload in
  require (String.length payload <= 125) "close: too long for a control frame";
  require (String.starts_with s ~prefix:reason) "close: another reason";
  if String.is_valid_utf_8 s
  then require (String.is_valid_utf_8 reason) "close: cut inside a character"
;;

let check_frame s =
  let mask = if String.length s < 4 then None else Some (String.sub s 0 4) in
  let header = Header.create ?mask ~length:(String.length s) Text in
  let bytes = Frame.to_bytes { header; payload = s } in
  match parse_header (Bytes.to_string bytes) with
  | None -> failwith "frame: no header"
  | Some (parsed, size) ->
    require (Header.equal parsed header) "frame: another header";
    let len = Bytes.length bytes - size in
    Option.iter (fun key -> Mask.apply key ~offset:0 bytes ~pos:size ~len) mask;
    require (String.equal s (Bytes.sub_string bytes size len)) "frame: another payload"
;;

(* Whether a terminal could take part of [s] for a command. *)
let has_control s =
  let rec go pos =
    pos < String.length s
    &&
    let decoded = String.get_utf_8_uchar s pos in
    let code = Uchar.to_int (Uchar.utf_decode_uchar decoded) in
    code < 0x20
    || (code >= 0x7f && code < 0xa0)
    || go (pos + Uchar.utf_decode_length decoded)
  in
  go 0
;;

let check_log s =
  let shown = Format.asprintf "%a" Frame.pp (Frame.String.text s) in
  require (String.is_valid_utf_8 shown) "log: not text";
  require (not (has_control shown)) "log: a control character"
;;

let check s =
  check_header s;
  check_utf8 s;
  check_mask s;
  check_close s;
  check_frame s;
  check_log s
;;

let () = Fuzz_main.run check
