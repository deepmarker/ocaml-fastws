(* The table of well-formed sequences (Unicode, table 3-7): after some lead
   bytes the second byte has a narrower range than 80..BF, which is what rules
   out overlong forms, surrogates and anything above U+10FFFF. *)
type t =
  | Between_characters
  | One_more
  | Two_more
  | Three_more
  | After_e0
  | After_ed
  | After_f0
  | After_f4
  | Invalid

let start = Between_characters

let[@inline] lead = function
  | '\x00' .. '\x7f' -> Between_characters
  | '\xc2' .. '\xdf' -> One_more
  | '\xe0' -> After_e0
  | '\xe1' .. '\xec' | '\xee' .. '\xef' -> Two_more
  | '\xed' -> After_ed
  | '\xf0' -> After_f0
  | '\xf1' .. '\xf3' -> Three_more
  | '\xf4' -> After_f4
  | '\x80' .. '\xc1' | '\xf5' .. '\xff' -> Invalid
;;

let[@inline] next t byte =
  match t, byte with
  | Between_characters, _ -> lead byte
  | One_more, '\x80' .. '\xbf' -> Between_characters
  | Two_more, '\x80' .. '\xbf' -> One_more
  | Three_more, '\x80' .. '\xbf' -> Two_more
  | After_e0, '\xa0' .. '\xbf' -> One_more
  | After_ed, '\x80' .. '\x9f' -> One_more
  | After_f0, '\x90' .. '\xbf' -> Two_more
  | After_f4, '\x80' .. '\x8f' -> Two_more
  | _ -> Invalid
;;

external get8 : bytes -> int -> int64 = "%caml_bytes_get64u"
external bs_get8 : Bigstringaf.t -> int -> int64 = "%caml_bigstring_get64u"

let[@inline] is_ascii word = Int64.logand word 0x8080808080808080L = 0L
let[@inline] is_cont c = Char.code c land 0xc0 = 0x80

(* The caller checks the bounds. *)
let[@inline] is_ascii1 b pos = Bytes.unsafe_get b pos < '\x80'
let[@inline] is_ascii8 b pos = is_ascii (get8 b pos)

let[@inline] is_ascii32 b pos =
  is_ascii
    (Int64.logor
       (Int64.logor (get8 b pos) (get8 b (pos + 8)))
       (Int64.logor (get8 b (pos + 16)) (get8 b (pos + 24))))
;;

(* Where the ASCII that starts at [pos] ends. Called once at least 8 ASCII bytes
   are known ahead, so isolated ASCII bytes between multibyte characters do not
   re-probe 32-byte windows. *)
let skip_ascii b ~pos ~stop =
  let at = ref pos in
  while !at + 32 <= stop && is_ascii32 b !at do
    at := !at + 32
  done;
  while !at + 8 <= stop && is_ascii8 b !at do
    at := !at + 8
  done;
  while !at < stop && is_ascii1 b !at do
    incr at
  done;
  !at
;;

(* Fast loop for the common Between_characters state: skips ASCII in 32/8-byte
   steps and consumes whole 2-, 3-, and 4-byte characters inline without
   per-byte state dispatches. *)
let rec scan_between b ~pos ~stop =
  if pos = stop
  then Between_characters
  else (
    let c = Bytes.unsafe_get b pos in
    if c < '\x80'
    then
      if pos + 8 <= stop && is_ascii8 b pos
      then scan_between b ~pos:(skip_ascii b ~pos ~stop) ~stop
      else scan_between b ~pos:(pos + 1) ~stop
    else if c >= '\xc2' && c <= '\xdf'
    then
      if pos + 1 < stop && is_cont (Bytes.unsafe_get b (pos + 1))
      then scan_between b ~pos:(pos + 2) ~stop
      else scan (lead c) b ~pos:(pos + 1) ~stop
    else if (c >= '\xe1' && c <= '\xec') || (c >= '\xee' && c <= '\xef')
    then
      if
        pos + 2 < stop
        && is_cont (Bytes.unsafe_get b (pos + 1))
        && is_cont (Bytes.unsafe_get b (pos + 2))
      then scan_between b ~pos:(pos + 3) ~stop
      else scan (lead c) b ~pos:(pos + 1) ~stop
    else if c = '\xf0'
    then
      if
        pos + 3 < stop
        &&
        let c1 = Bytes.unsafe_get b (pos + 1) in
        c1 >= '\x90'
        && c1 <= '\xbf'
        && is_cont (Bytes.unsafe_get b (pos + 2))
        && is_cont (Bytes.unsafe_get b (pos + 3))
      then scan_between b ~pos:(pos + 4) ~stop
      else scan (lead c) b ~pos:(pos + 1) ~stop
    else if c >= '\xf1' && c <= '\xf3'
    then
      if
        pos + 3 < stop
        && is_cont (Bytes.unsafe_get b (pos + 1))
        && is_cont (Bytes.unsafe_get b (pos + 2))
        && is_cont (Bytes.unsafe_get b (pos + 3))
      then scan_between b ~pos:(pos + 4) ~stop
      else scan (lead c) b ~pos:(pos + 1) ~stop
    else scan (lead c) b ~pos:(pos + 1) ~stop)

and scan t b ~pos ~stop =
  if pos = stop
  then t
  else (
    match t with
    | Invalid -> Invalid
    | Between_characters -> scan_between b ~pos ~stop
    | _ -> scan (next t (Bytes.unsafe_get b pos)) b ~pos:(pos + 1) ~stop)
;;

let feed t b ~pos ~len =
  if pos < 0 || len < 0 || len > Bytes.length b - pos then invalid_arg "Utf8.feed";
  scan t b ~pos ~stop:(pos + len)
;;

(* Direct Bigstringaf variant for zero-copy validation straight out of reader
   buffers. *)
let[@inline] bs_is_ascii1 b pos = Bigstringaf.unsafe_get b pos < '\x80'
let[@inline] bs_is_ascii8 b pos = is_ascii (bs_get8 b pos)

let[@inline] bs_is_ascii32 b pos =
  is_ascii
    (Int64.logor
       (Int64.logor (bs_get8 b pos) (bs_get8 b (pos + 8)))
       (Int64.logor (bs_get8 b (pos + 16)) (bs_get8 b (pos + 24))))
;;

let bs_skip_ascii b ~pos ~stop =
  let at = ref pos in
  while !at + 32 <= stop && bs_is_ascii32 b !at do
    at := !at + 32
  done;
  while !at + 8 <= stop && bs_is_ascii8 b !at do
    at := !at + 8
  done;
  while !at < stop && bs_is_ascii1 b !at do
    incr at
  done;
  !at
;;

let rec bs_scan_between b ~pos ~stop =
  if pos = stop
  then Between_characters
  else (
    let c = Bigstringaf.unsafe_get b pos in
    if c < '\x80'
    then
      if pos + 8 <= stop && bs_is_ascii8 b pos
      then bs_scan_between b ~pos:(bs_skip_ascii b ~pos ~stop) ~stop
      else bs_scan_between b ~pos:(pos + 1) ~stop
    else if c >= '\xc2' && c <= '\xdf'
    then
      if pos + 1 < stop && is_cont (Bigstringaf.unsafe_get b (pos + 1))
      then bs_scan_between b ~pos:(pos + 2) ~stop
      else bs_scan (lead c) b ~pos:(pos + 1) ~stop
    else if (c >= '\xe1' && c <= '\xec') || (c >= '\xee' && c <= '\xef')
    then
      if
        pos + 2 < stop
        && is_cont (Bigstringaf.unsafe_get b (pos + 1))
        && is_cont (Bigstringaf.unsafe_get b (pos + 2))
      then bs_scan_between b ~pos:(pos + 3) ~stop
      else bs_scan (lead c) b ~pos:(pos + 1) ~stop
    else if c = '\xf0'
    then
      if
        pos + 3 < stop
        &&
        let c1 = Bigstringaf.unsafe_get b (pos + 1) in
        c1 >= '\x90'
        && c1 <= '\xbf'
        && is_cont (Bigstringaf.unsafe_get b (pos + 2))
        && is_cont (Bigstringaf.unsafe_get b (pos + 3))
      then bs_scan_between b ~pos:(pos + 4) ~stop
      else bs_scan (lead c) b ~pos:(pos + 1) ~stop
    else if c >= '\xf1' && c <= '\xf3'
    then
      if
        pos + 3 < stop
        && is_cont (Bigstringaf.unsafe_get b (pos + 1))
        && is_cont (Bigstringaf.unsafe_get b (pos + 2))
        && is_cont (Bigstringaf.unsafe_get b (pos + 3))
      then bs_scan_between b ~pos:(pos + 4) ~stop
      else bs_scan (lead c) b ~pos:(pos + 1) ~stop
    else bs_scan (lead c) b ~pos:(pos + 1) ~stop)

and bs_scan t b ~pos ~stop =
  if pos = stop
  then t
  else (
    match t with
    | Invalid -> Invalid
    | Between_characters -> bs_scan_between b ~pos ~stop
    | _ -> bs_scan (next t (Bigstringaf.unsafe_get b pos)) b ~pos:(pos + 1) ~stop)
;;

let feed_bigstring t b ~pos ~len =
  if pos < 0 || len < 0 || len > Bigstringaf.length b - pos
  then invalid_arg "Utf8.feed_bigstring";
  bs_scan t b ~pos ~stop:(pos + len)
;;

let is_invalid t = t = Invalid
let is_complete t = t = Between_characters

let is_valid s =
  is_complete (feed start (Bytes.unsafe_of_string s) ~pos:0 ~len:(String.length s))
;;

let is_valid_bigstring b ~pos ~len = is_complete (feed_bigstring start b ~pos ~len)
