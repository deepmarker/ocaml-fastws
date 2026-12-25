let apply key ~offset b ~pos ~len =
  if String.length key <> 4 then invalid_arg "Mask.apply: the key is not four bytes";
  if pos < 0 || len < 0 || len > Bytes.length b - pos then invalid_arg "Mask.apply";
  let key_byte i = String.unsafe_get key ((offset + i) land 3) in
  let words = len / 8 in
  (* Eight bytes at a time, the key repeated twice from where [offset] is in it. *)
  if words > 0
  then (
    let key = Bytes.get_int64_ne (Bytes.init 8 key_byte) 0 in
    for word = 0 to words - 1 do
      let at = pos + (8 * word) in
      Bytes.set_int64_ne b at (Int64.logxor key (Bytes.get_int64_ne b at))
    done);
  for i = 8 * words to len - 1 do
    let byte = Char.code (Bytes.unsafe_get b (pos + i)) in
    Bytes.unsafe_set b (pos + i) (Char.unsafe_chr (byte lxor Char.code (key_byte i)))
  done
;;
