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

let lead = function
  | '\x00' .. '\x7f' -> Between_characters
  | '\xc2' .. '\xdf' -> One_more
  | '\xe0' -> After_e0
  | '\xed' -> After_ed
  | '\xe1' .. '\xef' -> Two_more
  | '\xf0' -> After_f0
  | '\xf1' .. '\xf3' -> Three_more
  | '\xf4' -> After_f4
  | '\x80' .. '\xc1' | '\xf5' .. '\xff' -> Invalid
;;

let next t byte =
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

let[@inline] is_ascii word = Int64.logand word 0x8080808080808080L = 0L

(* The caller checks the bounds. *)
let[@inline] is_ascii8 b pos = is_ascii (get8 b pos)

let[@inline] is_ascii32 b pos =
  is_ascii
    (Int64.logor
       (Int64.logor (get8 b pos) (get8 b (pos + 8)))
       (Int64.logor (get8 b (pos + 16)) (get8 b (pos + 24))))
;;

(* Many ASCII bytes at a time: most text on a feed is ASCII JSON. *)
let feed t b ~pos ~len =
  if pos < 0 || len < 0 || len > Bytes.length b - pos then invalid_arg "Utf8.feed";
  let stop = pos + len in
  let rec go t pos =
    match t with
    | Invalid -> Invalid
    | Between_characters when pos + 32 <= stop && is_ascii32 b pos -> go t (pos + 32)
    | Between_characters when pos + 8 <= stop && is_ascii8 b pos -> go t (pos + 8)
    | _ -> if pos = stop then t else go (next t (Bytes.unsafe_get b pos)) (pos + 1)
  in
  go t pos
;;

let is_invalid t = t = Invalid
let is_complete t = t = Between_characters

let is_valid s =
  is_complete (feed start (Bytes.unsafe_of_string s) ~pos:0 ~len:(String.length s))
;;
