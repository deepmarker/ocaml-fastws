external bytes_get32 : bytes -> int -> int32 = "%caml_bytes_get32u"
external bytes_get64 : bytes -> int -> int64 = "%caml_bytes_get64u"
external bytes_set64 : bytes -> int -> int64 -> unit = "%caml_bytes_set64u"
external str_get32 : string -> int -> int32 = "%caml_string_get32u"
external str_get64 : string -> int -> int64 = "%caml_string_get64u"
external bs_get32 : Bigstringaf.t -> int -> int32 = "%caml_bigstring_get32u"
external bs_get64 : Bigstringaf.t -> int -> int64 = "%caml_bigstring_get64u"
external bs_set64 : Bigstringaf.t -> int -> int64 -> unit = "%caml_bigstring_set64u"

(* Replicate a native-endian 32-bit key to 64 bits and rotate it to [offset]. *)
let[@inline] repeat_key k32 ~offset =
  let k32 = Int64.logand (Int64.of_int32 k32) 0xffffffffL in
  let k64 = Int64.logor k32 (Int64.shift_left k32 32) in
  let shift = (offset land 3) lsl 3 in
  if shift = 0
  then k64
  else if Sys.big_endian
  then Int64.logor (Int64.shift_left k64 shift) (Int64.shift_right_logical k64 (64 - shift))
  else Int64.logor (Int64.shift_right_logical k64 shift) (Int64.shift_left k64 (64 - shift))
;;

(* The [i]-th byte (0..7) of a rotated 64-bit key. *)
let[@inline] key_byte k64 i =
  let shift = (i land 7) lsl 3 in
  if Sys.big_endian
  then Int64.to_int (Int64.shift_right_logical k64 (56 - shift)) land 0xff
  else Int64.to_int (Int64.shift_right_logical k64 shift) land 0xff
;;

let[@inline] mask_bytes_in_place k64 b ~pos ~len =
  let stop = pos + len in
  let at = ref pos in
  while !at + 32 <= stop do
    let p = !at in
    bytes_set64 b p (Int64.logxor k64 (bytes_get64 b p));
    bytes_set64 b (p + 8) (Int64.logxor k64 (bytes_get64 b (p + 8)));
    bytes_set64 b (p + 16) (Int64.logxor k64 (bytes_get64 b (p + 16)));
    bytes_set64 b (p + 24) (Int64.logxor k64 (bytes_get64 b (p + 24)));
    at := p + 32
  done;
  while !at + 8 <= stop do
    let p = !at in
    bytes_set64 b p (Int64.logxor k64 (bytes_get64 b p));
    at := p + 8
  done;
  for p = !at to stop - 1 do
    let byte = Char.code (Bytes.unsafe_get b p) in
    Bytes.unsafe_set b p (Char.unsafe_chr (byte lxor key_byte k64 (p - pos)))
  done
;;

let apply key ~offset b ~pos ~len =
  if String.length key <> 4 then invalid_arg "Mask.apply: the key is not four bytes";
  if pos < 0 || len < 0 || len > Bytes.length b - pos then invalid_arg "Mask.apply";
  if len > 0
  then (
    let k64 = repeat_key (str_get32 key 0) ~offset in
    mask_bytes_in_place k64 b ~pos ~len)
;;

let[@inline] blit_str_to_bytes_k64 k64 ~src ~src_pos ~dst ~dst_pos ~len =
  let i = ref 0 in
  while !i + 32 <= len do
    let o = !i in
    bytes_set64 dst (dst_pos + o) (Int64.logxor k64 (str_get64 src (src_pos + o)));
    bytes_set64 dst (dst_pos + o + 8) (Int64.logxor k64 (str_get64 src (src_pos + o + 8)));
    bytes_set64 dst (dst_pos + o + 16) (Int64.logxor k64 (str_get64 src (src_pos + o + 16)));
    bytes_set64 dst (dst_pos + o + 24) (Int64.logxor k64 (str_get64 src (src_pos + o + 24)));
    i := o + 32
  done;
  while !i + 8 <= len do
    let o = !i in
    bytes_set64 dst (dst_pos + o) (Int64.logxor k64 (str_get64 src (src_pos + o)));
    i := o + 8
  done;
  for o = !i to len - 1 do
    let byte = Char.code (String.unsafe_get src (src_pos + o)) in
    Bytes.unsafe_set dst (dst_pos + o) (Char.unsafe_chr (byte lxor key_byte k64 o))
  done
;;

let blit_string_to_bytes ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len =
  if key_pos < 0 || 4 > String.length key - key_pos then invalid_arg "Mask.blit_string_to_bytes: key";
  if src_pos < 0 || len < 0 || len > String.length src - src_pos
     || dst_pos < 0 || len > Bytes.length dst - dst_pos
  then invalid_arg "Mask.blit_string_to_bytes";
  if len > 0
  then (
    let k64 = repeat_key (str_get32 key key_pos) ~offset in
    blit_str_to_bytes_k64 k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_string_to_bytes_from_bytes_key
      ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len
  =
  if key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Mask.blit_string_to_bytes_from_bytes_key: key";
  if src_pos < 0 || len < 0 || len > String.length src - src_pos
     || dst_pos < 0 || len > Bytes.length dst - dst_pos
  then invalid_arg "Mask.blit_string_to_bytes_from_bytes_key";
  if len > 0
  then (
    let k64 = repeat_key (bytes_get32 key key_pos) ~offset in
    blit_str_to_bytes_k64 k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_string_to_bigstring_from_bytes_key
      ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len
  =
  if key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Mask.blit_string_to_bigstring_from_bytes_key: key";
  if src_pos < 0 || len < 0 || len > String.length src - src_pos
     || dst_pos < 0 || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_string_to_bigstring_from_bytes_key";
  if len > 0
  then (
    let k64 = repeat_key (bytes_get32 key key_pos) ~offset in
    let i = ref 0 in
    while !i + 32 <= len do
      let o = !i in
      bs_set64 dst (dst_pos + o) (Int64.logxor k64 (str_get64 src (src_pos + o)));
      bs_set64 dst (dst_pos + o + 8) (Int64.logxor k64 (str_get64 src (src_pos + o + 8)));
      bs_set64 dst (dst_pos + o + 16) (Int64.logxor k64 (str_get64 src (src_pos + o + 16)));
      bs_set64 dst (dst_pos + o + 24) (Int64.logxor k64 (str_get64 src (src_pos + o + 24)));
      i := o + 32
    done;
    while !i + 8 <= len do
      let o = !i in
      bs_set64 dst (dst_pos + o) (Int64.logxor k64 (str_get64 src (src_pos + o)));
      i := o + 8
    done;
    for o = !i to len - 1 do
      let byte = Char.code (String.unsafe_get src (src_pos + o)) in
      Bigstringaf.unsafe_set dst (dst_pos + o) (Char.unsafe_chr (byte lxor key_byte k64 o))
    done)
;;

let blit_bytes_to_bigstring_from_bytes_key
      ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len
  =
  if key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Mask.blit_bytes_to_bigstring_from_bytes_key: key";
  if src_pos < 0 || len < 0 || len > Bytes.length src - src_pos
     || dst_pos < 0 || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_bytes_to_bigstring_from_bytes_key";
  if len > 0
  then (
    let k64 = repeat_key (bytes_get32 key key_pos) ~offset in
    let i = ref 0 in
    while !i + 32 <= len do
      let o = !i in
      bs_set64 dst (dst_pos + o) (Int64.logxor k64 (bytes_get64 src (src_pos + o)));
      bs_set64 dst (dst_pos + o + 8) (Int64.logxor k64 (bytes_get64 src (src_pos + o + 8)));
      bs_set64 dst (dst_pos + o + 16) (Int64.logxor k64 (bytes_get64 src (src_pos + o + 16)));
      bs_set64 dst (dst_pos + o + 24) (Int64.logxor k64 (bytes_get64 src (src_pos + o + 24)));
      i := o + 32
    done;
    while !i + 8 <= len do
      let o = !i in
      bs_set64 dst (dst_pos + o) (Int64.logxor k64 (bytes_get64 src (src_pos + o)));
      i := o + 8
    done;
    for o = !i to len - 1 do
      let byte = Char.code (Bytes.unsafe_get src (src_pos + o)) in
      Bigstringaf.unsafe_set dst (dst_pos + o) (Char.unsafe_chr (byte lxor key_byte k64 o))
    done)
;;

let blit_bigstring_to_bigstring_from_bytes_key
      ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len
  =
  if key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring_from_bytes_key: key";
  if src_pos < 0 || len < 0 || len > Bigstringaf.length src - src_pos
     || dst_pos < 0 || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring_from_bytes_key";
  if len > 0
  then (
    let k64 = repeat_key (bytes_get32 key key_pos) ~offset in
    let i = ref 0 in
    while !i + 32 <= len do
      let o = !i in
      bs_set64 dst (dst_pos + o) (Int64.logxor k64 (bs_get64 src (src_pos + o)));
      bs_set64 dst (dst_pos + o + 8) (Int64.logxor k64 (bs_get64 src (src_pos + o + 8)));
      bs_set64 dst (dst_pos + o + 16) (Int64.logxor k64 (bs_get64 src (src_pos + o + 16)));
      bs_set64 dst (dst_pos + o + 24) (Int64.logxor k64 (bs_get64 src (src_pos + o + 24)));
      i := o + 32
    done;
    while !i + 8 <= len do
      let o = !i in
      bs_set64 dst (dst_pos + o) (Int64.logxor k64 (bs_get64 src (src_pos + o)));
      i := o + 8
    done;
    for o = !i to len - 1 do
      let byte = Char.code (Bigstringaf.unsafe_get src (src_pos + o)) in
      Bigstringaf.unsafe_set dst (dst_pos + o) (Char.unsafe_chr (byte lxor key_byte k64 o))
    done)
;;

let blit_bigstring_to_bytes ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len =
  if key_pos < 0 || 4 > Bigstringaf.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bytes: key";
  if src_pos < 0 || len < 0 || len > Bigstringaf.length src - src_pos
     || dst_pos < 0 || len > Bytes.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bytes";
  if len > 0
  then (
    let k64 = repeat_key (bs_get32 key key_pos) ~offset in
    let i = ref 0 in
    while !i + 32 <= len do
      let o = !i in
      bytes_set64 dst (dst_pos + o) (Int64.logxor k64 (bs_get64 src (src_pos + o)));
      bytes_set64 dst (dst_pos + o + 8) (Int64.logxor k64 (bs_get64 src (src_pos + o + 8)));
      bytes_set64 dst (dst_pos + o + 16) (Int64.logxor k64 (bs_get64 src (src_pos + o + 16)));
      bytes_set64 dst (dst_pos + o + 24) (Int64.logxor k64 (bs_get64 src (src_pos + o + 24)));
      i := o + 32
    done;
    while !i + 8 <= len do
      let o = !i in
      bytes_set64 dst (dst_pos + o) (Int64.logxor k64 (bs_get64 src (src_pos + o)));
      i := o + 8
    done;
    for o = !i to len - 1 do
      let byte = Char.code (Bigstringaf.unsafe_get src (src_pos + o)) in
      Bytes.unsafe_set dst (dst_pos + o) (Char.unsafe_chr (byte lxor key_byte k64 o))
    done)
;;

let blit_bigstring_to_bytes_check_ascii
      ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len
  =
  if key_pos < 0 || 4 > Bigstringaf.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bytes_check_ascii: key";
  if src_pos < 0 || len < 0 || len > Bigstringaf.length src - src_pos
     || dst_pos < 0 || len > Bytes.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bytes_check_ascii";
  if len = 0
  then true
  else (
    let k64 = repeat_key (bs_get32 key key_pos) ~offset in
    let ascii = ref true in
    let i = ref 0 in
    while !i + 32 <= len do
      let o = !i in
      let w0 = Int64.logxor k64 (bs_get64 src (src_pos + o)) in
      let w1 = Int64.logxor k64 (bs_get64 src (src_pos + o + 8)) in
      let w2 = Int64.logxor k64 (bs_get64 src (src_pos + o + 16)) in
      let w3 = Int64.logxor k64 (bs_get64 src (src_pos + o + 24)) in
      bytes_set64 dst (dst_pos + o) w0;
      bytes_set64 dst (dst_pos + o + 8) w1;
      bytes_set64 dst (dst_pos + o + 16) w2;
      bytes_set64 dst (dst_pos + o + 24) w3;
      let combined = Int64.logor (Int64.logor w0 w1) (Int64.logor w2 w3) in
      if Int64.logand combined 0x8080808080808080L <> 0L then ascii := false;
      i := o + 32
    done;
    while !i + 8 <= len do
      let o = !i in
      let w = Int64.logxor k64 (bs_get64 src (src_pos + o)) in
      bytes_set64 dst (dst_pos + o) w;
      if Int64.logand w 0x8080808080808080L <> 0L then ascii := false;
      i := o + 8
    done;
    for o = !i to len - 1 do
      let byte = Char.code (Bigstringaf.unsafe_get src (src_pos + o)) lxor key_byte k64 o in
      if byte >= 0x80 then ascii := false;
      Bytes.unsafe_set dst (dst_pos + o) (Char.unsafe_chr byte)
    done;
    !ascii)
;;

let blit_bigstring_to_bigstring ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len =
  if key_pos < 0 || 4 > Bigstringaf.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring: key";
  if src_pos < 0 || len < 0 || len > Bigstringaf.length src - src_pos
     || dst_pos < 0 || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring";
  if len > 0
  then (
    let k64 = repeat_key (bs_get32 key key_pos) ~offset in
    let i = ref 0 in
    while !i + 32 <= len do
      let o = !i in
      bs_set64 dst (dst_pos + o) (Int64.logxor k64 (bs_get64 src (src_pos + o)));
      bs_set64 dst (dst_pos + o + 8) (Int64.logxor k64 (bs_get64 src (src_pos + o + 8)));
      bs_set64 dst (dst_pos + o + 16) (Int64.logxor k64 (bs_get64 src (src_pos + o + 16)));
      bs_set64 dst (dst_pos + o + 24) (Int64.logxor k64 (bs_get64 src (src_pos + o + 24)));
      i := o + 32
    done;
    while !i + 8 <= len do
      let o = !i in
      bs_set64 dst (dst_pos + o) (Int64.logxor k64 (bs_get64 src (src_pos + o)));
      i := o + 8
    done;
    for o = !i to len - 1 do
      let byte = Char.code (Bigstringaf.unsafe_get src (src_pos + o)) in
      Bigstringaf.unsafe_set dst (dst_pos + o) (Char.unsafe_chr (byte lxor key_byte k64 o))
    done)
;;

let blit_bigstring_to_bigstring_check_ascii
      ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len
  =
  if key_pos < 0 || 4 > Bigstringaf.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring_check_ascii: key";
  if src_pos < 0 || len < 0 || len > Bigstringaf.length src - src_pos
     || dst_pos < 0 || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring_check_ascii";
  if len = 0
  then true
  else (
    let k64 = repeat_key (bs_get32 key key_pos) ~offset in
    let ascii = ref true in
    let i = ref 0 in
    while !i + 32 <= len do
      let o = !i in
      let w0 = Int64.logxor k64 (bs_get64 src (src_pos + o)) in
      let w1 = Int64.logxor k64 (bs_get64 src (src_pos + o + 8)) in
      let w2 = Int64.logxor k64 (bs_get64 src (src_pos + o + 16)) in
      let w3 = Int64.logxor k64 (bs_get64 src (src_pos + o + 24)) in
      bs_set64 dst (dst_pos + o) w0;
      bs_set64 dst (dst_pos + o + 8) w1;
      bs_set64 dst (dst_pos + o + 16) w2;
      bs_set64 dst (dst_pos + o + 24) w3;
      let combined = Int64.logor (Int64.logor w0 w1) (Int64.logor w2 w3) in
      if Int64.logand combined 0x8080808080808080L <> 0L then ascii := false;
      i := o + 32
    done;
    while !i + 8 <= len do
      let o = !i in
      let w = Int64.logxor k64 (bs_get64 src (src_pos + o)) in
      bs_set64 dst (dst_pos + o) w;
      if Int64.logand w 0x8080808080808080L <> 0L then ascii := false;
      i := o + 8
    done;
    for o = !i to len - 1 do
      let byte = Char.code (Bigstringaf.unsafe_get src (src_pos + o)) lxor key_byte k64 o in
      if byte >= 0x80 then ascii := false;
      Bigstringaf.unsafe_set dst (dst_pos + o) (Char.unsafe_chr byte)
    done;
    !ascii)
;;
