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

(* Keeping buffer kinds known at each call site lets ocamlopt specialize the
   loads and stores with zero allocation and no int64 boxing. *)
type _ src =
  | Src_string : string src
  | Src_bytes : bytes src
  | Src_bigstring : Bigstringaf.t src

type _ dst =
  | Dst_bytes : bytes dst
  | Dst_bigstring : Bigstringaf.t dst

let[@inline] src_get64 : type a. a src -> a -> int -> int64 =
  fun kind s i ->
  match kind with
  | Src_string -> str_get64 s i
  | Src_bytes -> bytes_get64 s i
  | Src_bigstring -> bs_get64 s i
;;

let[@inline] src_get8 : type a. a src -> a -> int -> int =
  fun kind s i ->
  match kind with
  | Src_string -> Char.code (String.unsafe_get s i)
  | Src_bytes -> Char.code (Bytes.unsafe_get s i)
  | Src_bigstring -> Char.code (Bigstringaf.unsafe_get (s : Bigstringaf.t) i)
;;

let[@inline] dst_set64 : type a. a dst -> a -> int -> int64 -> unit =
  fun kind d i w ->
  match kind with
  | Dst_bytes -> bytes_set64 d i w
  | Dst_bigstring -> bs_set64 d i w
;;

let[@inline] dst_set8 : type a. a dst -> a -> int -> int -> unit =
  fun kind d i b ->
  match kind with
  | Dst_bytes -> Bytes.unsafe_set d i (Char.unsafe_chr b)
  | Dst_bigstring -> Bigstringaf.unsafe_set (d : Bigstringaf.t) i (Char.unsafe_chr b)
;;

let[@inline always] blit_loop sk dk k64 ~src ~src_pos ~dst ~dst_pos ~len =
  let i = ref src_pos in
  let j = ref dst_pos in
  let stop = src_pos + len in
  while !i <= stop - 32 do
    dst_set64 dk dst !j (Int64.logxor k64 (src_get64 sk src !i));
    dst_set64 dk dst (!j + 8) (Int64.logxor k64 (src_get64 sk src (!i + 8)));
    dst_set64 dk dst (!j + 16) (Int64.logxor k64 (src_get64 sk src (!i + 16)));
    dst_set64 dk dst (!j + 24) (Int64.logxor k64 (src_get64 sk src (!i + 24)));
    i := !i + 32;
    j := !j + 32
  done;
  while !i <= stop - 8 do
    dst_set64 dk dst !j (Int64.logxor k64 (src_get64 sk src !i));
    i := !i + 8;
    j := !j + 8
  done;
  for o = !i - src_pos to len - 1 do
    dst_set8 dk dst (dst_pos + o) (src_get8 sk src (src_pos + o) lxor key_byte k64 o)
  done
;;

let[@inline always] blit_check_ascii_loop sk dk k64 ~src ~src_pos ~dst ~dst_pos ~len =
  let acc = ref 0L in
  let i = ref src_pos in
  let j = ref dst_pos in
  let stop = src_pos + len in
  while !i <= stop - 32 do
    let w0 = Int64.logxor k64 (src_get64 sk src !i) in
    let w1 = Int64.logxor k64 (src_get64 sk src (!i + 8)) in
    let w2 = Int64.logxor k64 (src_get64 sk src (!i + 16)) in
    let w3 = Int64.logxor k64 (src_get64 sk src (!i + 24)) in
    dst_set64 dk dst !j w0;
    dst_set64 dk dst (!j + 8) w1;
    dst_set64 dk dst (!j + 16) w2;
    dst_set64 dk dst (!j + 24) w3;
    acc := Int64.logor !acc (Int64.logor (Int64.logor w0 w1) (Int64.logor w2 w3));
    i := !i + 32;
    j := !j + 32
  done;
  while !i <= stop - 8 do
    let w = Int64.logxor k64 (src_get64 sk src !i) in
    dst_set64 dk dst !j w;
    acc := Int64.logor !acc w;
    i := !i + 8;
    j := !j + 8
  done;
  let tail = ref 0 in
  for o = !i - src_pos to len - 1 do
    let byte = src_get8 sk src (src_pos + o) lxor key_byte k64 o in
    tail := !tail lor byte;
    dst_set8 dk dst (dst_pos + o) byte
  done;
  Int64.logand !acc 0x8080808080808080L = 0L && !tail < 0x80
;;

let apply key ~offset b ~pos ~len =
  if String.length key <> 4 then invalid_arg "Mask.apply: the key is not four bytes";
  if pos < 0 || len < 0 || len > Bytes.length b - pos then invalid_arg "Mask.apply";
  if len > 0
  then (
    let k64 = repeat_key (str_get32 key 0) ~offset in
    blit_loop Src_bytes Dst_bytes k64 ~src:b ~src_pos:pos ~dst:b ~dst_pos:pos ~len)
;;

let blit_string_to_bytes ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len =
  if key_pos < 0 || 4 > String.length key - key_pos
  then invalid_arg "Mask.blit_string_to_bytes: key";
  if
    src_pos < 0
    || len < 0
    || len > String.length src - src_pos
    || dst_pos < 0
    || len > Bytes.length dst - dst_pos
  then invalid_arg "Mask.blit_string_to_bytes";
  if len > 0
  then (
    let k64 = repeat_key (str_get32 key key_pos) ~offset in
    blit_loop Src_string Dst_bytes k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_string_to_bytes_from_bytes_key
      ~key
      ~key_pos
      ~offset
      ~src
      ~src_pos
      ~dst
      ~dst_pos
      ~len
  =
  if key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Mask.blit_string_to_bytes_from_bytes_key: key";
  if
    src_pos < 0
    || len < 0
    || len > String.length src - src_pos
    || dst_pos < 0
    || len > Bytes.length dst - dst_pos
  then invalid_arg "Mask.blit_string_to_bytes_from_bytes_key";
  if len > 0
  then (
    let k64 = repeat_key (bytes_get32 key key_pos) ~offset in
    blit_loop Src_string Dst_bytes k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_string_to_bigstring_from_bytes_key
      ~key
      ~key_pos
      ~offset
      ~src
      ~src_pos
      ~dst
      ~dst_pos
      ~len
  =
  if key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Mask.blit_string_to_bigstring_from_bytes_key: key";
  if
    src_pos < 0
    || len < 0
    || len > String.length src - src_pos
    || dst_pos < 0
    || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_string_to_bigstring_from_bytes_key";
  if len > 0
  then (
    let k64 = repeat_key (bytes_get32 key key_pos) ~offset in
    blit_loop Src_string Dst_bigstring k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_bytes_to_bigstring_from_bytes_key
      ~key
      ~key_pos
      ~offset
      ~src
      ~src_pos
      ~dst
      ~dst_pos
      ~len
  =
  if key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Mask.blit_bytes_to_bigstring_from_bytes_key: key";
  if
    src_pos < 0
    || len < 0
    || len > Bytes.length src - src_pos
    || dst_pos < 0
    || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_bytes_to_bigstring_from_bytes_key";
  if len > 0
  then (
    let k64 = repeat_key (bytes_get32 key key_pos) ~offset in
    blit_loop Src_bytes Dst_bigstring k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_bigstring_to_bigstring_from_bytes_key
      ~key
      ~key_pos
      ~offset
      ~src
      ~src_pos
      ~dst
      ~dst_pos
      ~len
  =
  if key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring_from_bytes_key: key";
  if
    src_pos < 0
    || len < 0
    || len > Bigstringaf.length src - src_pos
    || dst_pos < 0
    || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring_from_bytes_key";
  if len > 0
  then (
    let k64 = repeat_key (bytes_get32 key key_pos) ~offset in
    blit_loop Src_bigstring Dst_bigstring k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_bigstring_to_bytes ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len =
  if key_pos < 0 || 4 > Bigstringaf.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bytes: key";
  if
    src_pos < 0
    || len < 0
    || len > Bigstringaf.length src - src_pos
    || dst_pos < 0
    || len > Bytes.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bytes";
  if len > 0
  then (
    let k64 = repeat_key (bs_get32 key key_pos) ~offset in
    blit_loop Src_bigstring Dst_bytes k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_bigstring_to_bytes_check_ascii
      ~key
      ~key_pos
      ~offset
      ~src
      ~src_pos
      ~dst
      ~dst_pos
      ~len
  =
  if key_pos < 0 || 4 > Bigstringaf.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bytes_check_ascii: key";
  if
    src_pos < 0
    || len < 0
    || len > Bigstringaf.length src - src_pos
    || dst_pos < 0
    || len > Bytes.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bytes_check_ascii";
  if len = 0
  then true
  else (
    let k64 = repeat_key (bs_get32 key key_pos) ~offset in
    blit_check_ascii_loop Src_bigstring Dst_bytes k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_bigstring_to_bigstring ~key ~key_pos ~offset ~src ~src_pos ~dst ~dst_pos ~len =
  if key_pos < 0 || 4 > Bigstringaf.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring: key";
  if
    src_pos < 0
    || len < 0
    || len > Bigstringaf.length src - src_pos
    || dst_pos < 0
    || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring";
  if len > 0
  then (
    let k64 = repeat_key (bs_get32 key key_pos) ~offset in
    blit_loop Src_bigstring Dst_bigstring k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;

let blit_bigstring_to_bigstring_check_ascii
      ~key
      ~key_pos
      ~offset
      ~src
      ~src_pos
      ~dst
      ~dst_pos
      ~len
  =
  if key_pos < 0 || 4 > Bigstringaf.length key - key_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring_check_ascii: key";
  if
    src_pos < 0
    || len < 0
    || len > Bigstringaf.length src - src_pos
    || dst_pos < 0
    || len > Bigstringaf.length dst - dst_pos
  then invalid_arg "Mask.blit_bigstring_to_bigstring_check_ascii";
  if len = 0
  then true
  else (
    let k64 = repeat_key (bs_get32 key key_pos) ~offset in
    blit_check_ascii_loop Src_bigstring Dst_bigstring k64 ~src ~src_pos ~dst ~dst_pos ~len)
;;
