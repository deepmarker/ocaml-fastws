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

let[@inline] continuation t byte =
  match t, byte with
  | One_more, '\x80' .. '\xbf' -> Between_characters
  | Two_more, '\x80' .. '\xbf' -> One_more
  | Three_more, '\x80' .. '\xbf' -> Two_more
  | After_e0, '\xa0' .. '\xbf' -> One_more
  | After_ed, '\x80' .. '\x9f' -> One_more
  | After_f0, '\x90' .. '\xbf' -> Two_more
  | After_f4, '\x80' .. '\x8f' -> Two_more
  | _ -> Invalid
;;

(* Inline the same scan for both buffer types. Keeping the kind known at
   each call site lets ocamlopt emit direct loads without boxing the words. *)
type _ kind =
  | Bytes : bytes kind
  | Bigstring : Bigstringaf.t kind

external bytes_get16 : bytes -> int -> int = "%caml_bytes_get16u"
external bytes_get32 : bytes -> int -> int32 = "%caml_bytes_get32u"
external bytes_get64 : bytes -> int -> int64 = "%caml_bytes_get64u"
external bs_get16 : Bigstringaf.t -> int -> int = "%caml_bigstring_get16u"
external bs_get32 : Bigstringaf.t -> int -> int32 = "%caml_bigstring_get32u"
external bs_get64 : Bigstringaf.t -> int -> int64 = "%caml_bigstring_get64u"

(* The caller checks the bounds. All word masks are byte-order independent. *)
let[@inline] get : type a. a kind -> a -> int -> char =
  fun kind b i ->
  match kind with
  | Bytes -> Bytes.unsafe_get b i
  | Bigstring -> Bigstringaf.unsafe_get (b : Bigstringaf.t) i
;;

let[@inline] word : type a. a kind -> a -> int -> int64 =
  fun kind b i ->
  match kind with
  | Bytes -> bytes_get64 b i
  | Bigstring -> bs_get64 b i
;;

let[@inline] is_ascii4 : type a. a kind -> a -> int -> bool =
  fun kind b i ->
  let w =
    match kind with
    | Bytes -> bytes_get32 b i
    | Bigstring -> bs_get32 b i
  in
  Int32.logand w 0x80808080l = 0l
;;

let[@inline] is_ascii w = Int64.logand w 0x8080808080808080L = 0L

let[@inline] is_ascii32 kind b i =
  is_ascii
    (Int64.logor
       (Int64.logor (word kind b i) (word kind b (i + 8)))
       (Int64.logor (word kind b (i + 16)) (word kind b (i + 24))))
;;

let[@inline] skip_ascii kind b pos stop =
  let at = ref pos in
  let last32 = stop - 32 in
  let last8 = stop - 8 in
  while !at <= last32 && is_ascii32 kind b !at do
    at := !at + 32
  done;
  while !at <= last8 && is_ascii (word kind b !at) do
    at := !at + 8
  done;
  if !at <= stop - 4 && is_ascii4 kind b !at then at := !at + 4;
  while !at < stop && get kind b !at < '\x80' do
    incr at
  done;
  !at
;;

let[@inline] is_cont c = Char.code c land 0xc0 = 0x80

let[@inline] two_cont : type a. a kind -> a -> int -> bool =
  fun kind b i ->
  let w =
    match kind with
    | Bytes -> bytes_get16 b i
    | Bigstring -> bs_get16 b i
  in
  w land 0xc0c0 = 0x8080
;;

let[@inline] valid_three kind b i c =
  two_cont kind b (i + 1)
  && (c <> '\xe0' || get kind b (i + 1) >= '\xa0')
  && (c <> '\xed' || get kind b (i + 1) < '\xa0')
;;

let[@inline] valid_four kind b i c =
  let c1 = get kind b (i + 1) in
  is_cont c1
  && two_cont kind b (i + 2)
  && (c <> '\xf0' || c1 >= '\x90')
  && (c <> '\xf4' || c1 < '\x90')
;;

let[@inline always] scan kind t b ~pos ~stop =
  let at = ref pos in
  let state = ref t in
  (* Finish any character split across reads before skipping ASCII. *)
  while !state <> Between_characters && !state <> Invalid && !at < stop do
    state := continuation !state (get kind b !at);
    incr at
  done;
  if !state = Between_characters && !at < stop
  then (
    (* Most messages are entirely ASCII. In mixed text only start another
       wide scan after seeing four consecutive ASCII bytes. *)
    if get kind b !at < '\x80' then at := skip_ascii kind b !at stop;
    let last4 = stop - 4 in
    let last3 = stop - 3 in
    let last2 = stop - 2 in
    while !at < stop do
      let i = !at in
      let c = get kind b i in
      if c < '\x80'
      then
        if i <= last4 && is_ascii4 kind b i
        then at := skip_ascii kind b (i + 4) stop
        else incr at
      else if c >= '\xc2' && c <= '\xdf' && i <= last2 && is_cont (get kind b (i + 1))
      then at := i + 2
      else if c >= '\xe0' && c <= '\xef' && i <= last3 && valid_three kind b i c
      then at := i + 3
      else if c >= '\xf0' && c <= '\xf4' && i <= last4 && valid_four kind b i c
      then at := i + 4
      else (
        (* Invalid or truncated. Only the latter can resume in the next slice. *)
        state := lead c;
        incr at;
        while !at < stop && !state <> Invalid do
          state := continuation !state (get kind b !at);
          incr at
        done;
        at := stop)
    done);
  !state
;;

let feed t b ~pos ~len =
  if pos < 0 || len < 0 || len > Bytes.length b - pos then invalid_arg "Utf8.feed";
  scan Bytes t b ~pos ~stop:(pos + len)
;;

let feed_bigstring t b ~pos ~len =
  if pos < 0 || len < 0 || len > Bigstringaf.length b - pos
  then invalid_arg "Utf8.feed_bigstring";
  scan Bigstring t b ~pos ~stop:(pos + len)
;;

let is_invalid t = t = Invalid
let is_complete t = t = Between_characters

let is_valid s =
  is_complete (feed start (Bytes.unsafe_of_string s) ~pos:0 ~len:(String.length s))
;;

let is_valid_bigstring b ~pos ~len = is_complete (feed_bigstring start b ~pos ~len)
