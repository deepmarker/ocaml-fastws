external get64 : bytes -> int -> int64 = "%caml_bytes_get64u"
external set64 : bytes -> int -> int64 -> unit = "%caml_bytes_set64u"

(* The caller checks the bounds. *)
let[@inline] mask8 key b pos = set64 b pos (Int64.logxor key (get64 b pos))

let apply key ~offset b ~pos ~len =
  if String.length key <> 4 then invalid_arg "Mask.apply: the key is not four bytes";
  if pos < 0 || len < 0 || len > Bytes.length b - pos then invalid_arg "Mask.apply";
  let key_byte i = String.unsafe_get key ((offset + i) land 3) in
  let stop = pos + len in
  let at = ref pos in
  (* Many bytes at a time, the key repeated from where [offset] is in it. *)
  if len >= 8
  then (
    let key = Bytes.get_int64_ne (Bytes.init 8 key_byte) 0 in
    while !at + 32 <= stop do
      mask8 key b !at;
      mask8 key b (!at + 8);
      mask8 key b (!at + 16);
      mask8 key b (!at + 24);
      at := !at + 32
    done;
    while !at + 8 <= stop do
      mask8 key b !at;
      at := !at + 8
    done);
  for at = !at to stop - 1 do
    let byte = Char.code (Bytes.unsafe_get b at) in
    Bytes.unsafe_set b at (Char.unsafe_chr (byte lxor Char.code (key_byte (at - pos))))
  done
;;
