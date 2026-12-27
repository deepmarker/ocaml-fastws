open Sexplib.Std

type t =
  { opcode : Opcode.t
  ; rsv : int
  ; final : bool
  ; length : int
  ; mask : (string option[@sexp.opaque])
  }
[@@deriving sexp_of]

let rsv1 = 1 lsl 2
let rsv2 = 1 lsl 1
let rsv3 = 1
let has_rsv1 t = t.rsv land rsv1 <> 0
let has_rsv2 t = t.rsv land rsv2 <> 0
let has_rsv3 t = t.rsv land rsv3 <> 0
let compare = Stdlib.compare
let equal = Stdlib.( = )
let pp ppf t = Format.fprintf ppf "%a" Sexplib.Sexp.pp (sexp_of_t t)
let show t = Format.asprintf "%a" pp t

let create ?(rsv = 0) ?(final = true) ?(length = 0) ?mask opcode =
  { opcode; rsv; final; length; mask }
;;

type parse_result =
  [ `Need of int
  | `Ok of t * int
  ]

(* A length above [max_int], or with the top bit RFC 6455 reserves, must not wrap
   around to a small one: whatever limit the caller has, it is over it. *)
let get_length64 buf pos =
  Bigstringaf.get_int64_be buf pos
  |> Int64.unsigned_to_int
  |> Option.value ~default:max_int
;;

let parse_aux buf pos len =
  let get_finmask c = Char.code c land 0x80 <> 0 in
  let get_rsv c = (Char.code c lsr 4) land 0x7 in
  let get_len c = Char.code c land 0x7f in
  let get_opcode c = Opcode.of_int (Char.code c land 0xf) in
  let b1 = Bigstringaf.get buf pos in
  let b2 = Bigstringaf.get buf (pos + 1) in
  let final = get_finmask b1 in
  let rsv = get_rsv b1 in
  let opcode = get_opcode b1 in
  let masked = get_finmask b2 in
  let frame_len = get_len b2 in
  match frame_len, masked with
  | 126, false ->
    if len < 4
    then `Need 4
    else (
      let length = Bigstringaf.get_int16_be buf (pos + 2) in
      `Ok (create ~final ~rsv ~length opcode, 4))
  | 126, true ->
    if len < 8
    then `Need 8
    else (
      let length = Bigstringaf.get_int16_be buf (pos + 2) in
      let mask = Bigstringaf.substring buf ~off:(pos + 4) ~len:4 in
      `Ok (create ~final ~rsv ~length ~mask opcode, 8))
  | 127, false ->
    if len < 10
    then `Need 10
    else (
      let length = get_length64 buf (pos + 2) in
      `Ok (create ~final ~rsv ~length opcode, 10))
  | 127, true ->
    if len < 14
    then `Need 14
    else (
      let length = get_length64 buf (pos + 2) in
      let mask = Bigstringaf.substring buf ~off:(pos + 10) ~len:4 in
      `Ok (create ~final ~rsv ~length ~mask opcode, 14))
  | length, true ->
    if len < 6
    then `Need 6
    else (
      let mask = Bigstringaf.substring buf ~off:(pos + 2) ~len:4 in
      `Ok (create ~final ~rsv ~mask ~length opcode, 6))
  | length, false -> `Ok (create ~final ~rsv ~length opcode, 2)
;;

let parse ?(pos = 0) ?len buf =
  let open Bigstringaf in
  let len =
    match len with
    | Some len -> len
    | None -> length buf - pos
  in
  if pos < 0 || len < 2 || len > length buf - pos
  then invalid_arg (Printf.sprintf "parse: pos = %d, len = %d" pos len);
  parse_aux buf pos len
;;

let size { length; mask; _ } =
  let mask_size = if Option.is_some mask then 4 else 0 in
  if length < 126
  then 2 + mask_size
  else if length < 1 lsl 16
  then 4 + mask_size
  else 10 + mask_size
;;

let blit { opcode; rsv; final; length; mask } b ~pos =
  let fin_bit = if final then 0x80 else 0 in
  let mask_bit = if Option.is_some mask then 0x80 else 0 in
  Bytes.set_uint8 b pos (fin_bit lor (rsv lsl 4) lor Opcode.to_int opcode);
  let after_length =
    if length < 126
    then (
      Bytes.set_uint8 b (pos + 1) (mask_bit lor length);
      pos + 2)
    else if length < 1 lsl 16
    then (
      Bytes.set_uint8 b (pos + 1) (mask_bit lor 126);
      Bytes.set_uint16_be b (pos + 2) length;
      pos + 4)
    else (
      Bytes.set_uint8 b (pos + 1) (mask_bit lor 127);
      Bytes.set_int64_be b (pos + 2) (Int64.of_int length);
      pos + 10)
  in
  Option.iter (fun key -> Bytes.blit_string key 0 b after_length 4) mask
;;

let blit_unmasked ~opcode ~rsv ~final ~length b ~pos =
  let fin_bit = if final then 0x80 else 0 in
  Bytes.set_uint8 b pos (fin_bit lor (rsv lsl 4) lor Opcode.to_int opcode);
  if length < 126
  then (
    Bytes.set_uint8 b (pos + 1) length;
    2)
  else if length < 1 lsl 16
  then (
    Bytes.set_uint8 b (pos + 1) 126;
    Bytes.set_uint16_be b (pos + 2) length;
    4)
  else (
    Bytes.set_uint8 b (pos + 1) 127;
    Bytes.set_int64_be b (pos + 2) (Int64.of_int length);
    10)
;;

let blit_masked_bytes ~opcode ~rsv ~final ~length ~key ~key_pos b ~pos =
  let fin_bit = if final then 0x80 else 0 in
  Bytes.set_uint8 b pos (fin_bit lor (rsv lsl 4) lor Opcode.to_int opcode);
  let hdr =
    if length < 126
    then (
      Bytes.set_uint8 b (pos + 1) (0x80 lor length);
      2)
    else if length < 1 lsl 16
    then (
      Bytes.set_uint8 b (pos + 1) (0x80 lor 126);
      Bytes.set_uint16_be b (pos + 2) length;
      4)
    else (
      Bytes.set_uint8 b (pos + 1) (0x80 lor 127);
      Bytes.set_int64_be b (pos + 2) (Int64.of_int length);
      10)
  in
  Bytes.blit key key_pos b (pos + hdr) 4;
  hdr + 4
;;

let blit_unmasked_bigstring ~opcode ~rsv ~final ~length b ~pos =
  let hdr = if length < 126 then 2 else if length < 1 lsl 16 then 4 else 10 in
  if pos < 0 || hdr > Bigstringaf.length b - pos
  then invalid_arg "Header.blit_unmasked_bigstring";
  let fin_bit = if final then 0x80 else 0 in
  Bigstringaf.unsafe_set b pos (Char.unsafe_chr (fin_bit lor (rsv lsl 4) lor Opcode.to_int opcode));
  if length < 126
  then (
    Bigstringaf.unsafe_set b (pos + 1) (Char.unsafe_chr length);
    2)
  else if length < 1 lsl 16
  then (
    Bigstringaf.unsafe_set b (pos + 1) (Char.unsafe_chr 126);
    Bigstringaf.unsafe_set_int16_be b (pos + 2) length;
    4)
  else (
    Bigstringaf.unsafe_set b (pos + 1) (Char.unsafe_chr 127);
    Bigstringaf.unsafe_set_int64_be b (pos + 2) (Int64.of_int length);
    10)
;;

let blit_masked_bigstring ~opcode ~rsv ~final ~length ~key ~key_pos b ~pos =
  let hdr = if length < 126 then 2 else if length < 1 lsl 16 then 4 else 10 in
  if pos < 0 || hdr + 4 > Bigstringaf.length b - pos
     || key_pos < 0 || 4 > Bytes.length key - key_pos
  then invalid_arg "Header.blit_masked_bigstring";
  let fin_bit = if final then 0x80 else 0 in
  Bigstringaf.unsafe_set b pos (Char.unsafe_chr (fin_bit lor (rsv lsl 4) lor Opcode.to_int opcode));
  if length < 126
  then Bigstringaf.unsafe_set b (pos + 1) (Char.unsafe_chr (0x80 lor length))
  else if length < 1 lsl 16
  then (
    Bigstringaf.unsafe_set b (pos + 1) (Char.unsafe_chr (0x80 lor 126));
    Bigstringaf.unsafe_set_int16_be b (pos + 2) length)
  else (
    Bigstringaf.unsafe_set b (pos + 1) (Char.unsafe_chr (0x80 lor 127));
    Bigstringaf.unsafe_set_int64_be b (pos + 2) (Int64.of_int length));
  Bigstringaf.unsafe_blit_from_bytes key ~src_off:key_pos b ~dst_off:(pos + hdr) ~len:4;
  hdr + 4
;;

let to_bytes t =
  let b = Bytes.create (size t) in
  blit t b ~pos:0;
  b
;;

let serialize faraday t = Faraday.write_bytes faraday (to_bytes t)
