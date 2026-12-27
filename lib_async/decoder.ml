open Core
open Fastws

type violation =
  { status : Status.t
  ; reason : string
  }

(* A payload being received: a control frame's, or a data message's, whose
   fragments follow each other in it. *)
type message =
  { first : Header.t (* the header that opened it: the opcode, and RSV1 *)
  ; mutable data : Bytes.t
  ; mutable filled : int
  ; mutable utf8 : Utf8.t (* for text that is not compressed *)
  }

type frame =
  { header : Header.t
  ; into : message
  ; mutable received : int
  }

(* Off-heap accumulator for split or fragmented data messages in [feed_direct]:
   reuses [t.scratch] so large split frames never allocate on the OCaml major
   heap. Control frames (always <= 125 B) continue to use [frame]. *)
type direct_message =
  { d_first : Header.t
  ; mutable d_buf : Bigstring.t
  ; mutable d_filled : int
  ; mutable d_utf8 : Utf8.t
  }

type direct_frame =
  | Df_data of
      { df_header : Header.t
      ; df_into : direct_message
      ; mutable df_received : int
      }
  | Df_ctrl of frame

let empty_bigstring = Bigstring.create 0
let max_kept_scratch = 1024 * 1024

type t =
  { role : [ `Client | `Server ]
  ; deflate : Permessage_deflate.t option
  ; max_message_size : int
  ; mutable message : message option (* a data message missing its last frame *)
  ; mutable frame : frame option (* a frame missing part of its payload *)
  ; mutable direct_message : direct_message option
  ; mutable direct_frame : direct_frame option
  ; mutable given : int (* the bytes of the payloads that this [feed] gave *)
  ; mutable scratch : Bigstring.t (* reusable off-heap buffer for [feed_direct] *)
  ; mask_buf : Bytes.t (* 4-byte scratch for partial masked frames in [feed_direct] *)
  ; mutable fast_opcode : Opcode.t
  ; mutable fast_compressed : bool
  ; mutable fast_masked : bool
  ; mutable fast_mask_pos : int
  ; mutable fast_payload_pos : int
  ; mutable fast_payload_len : int
  ; mutable fast_need : int
  ; mutable fast_error : violation
  }

let no_violation = { status = Status.ProtocolError; reason = "" }

type progress =
  [ `Continue
  | `Consumed of int * [ `Need of int | `Need_unknown ]
  | `Paused of int
  ]

let create ?deflate ~max_message_size role =
  if max_message_size < 0
  then invalid_arg "Decoder.create: negative max_message_size";
  { role
  ; deflate
  ; max_message_size
  ; message = None
  ; frame = None
  ; direct_message = None
  ; direct_frame = None
  ; given = 0
  ; scratch = empty_bigstring
  ; mask_buf = Bytes.create 4
  ; fast_opcode = Opcode.Text
  ; fast_compressed = false
  ; fast_masked = false
  ; fast_mask_pos = 0
  ; fast_payload_pos = 0
  ; fast_payload_len = 0
  ; fast_need = 0
  ; fast_error = no_violation
  }
;;

let violation status reason = Error { status; reason }
let protocol_error reason = violation Status.ProtocolError reason
let is_compressed (h : Header.t) = Header.has_rsv1 h

let[@inline] is_data : Opcode.t -> bool = function
  | Text | Binary -> true
  | Continuation | Close | Ping | Pong | Ctrl _ | Nonctrl _ -> false
;;

let[@inline] opcode_of_int = function
  | 0 -> Opcode.Continuation
  | 1 -> Opcode.Text
  | 2 -> Opcode.Binary
  | 8 -> Opcode.Close
  | 9 -> Opcode.Ping
  | 10 -> Opcode.Pong
  | i when i < 8 -> Opcode.Nonctrl i
  | i -> Opcode.Ctrl i
;;

(* RFC 6455, section 5.1: a client masks every frame, a server none. *)
let check_masking t (h : Header.t) =
  match t.role, h.mask with
  | `Server, Some _ | `Client, None -> Ok ()
  | `Server, None -> protocol_error "unmasked frame from a client"
  | `Client, Some _ -> protocol_error "masked frame from a server"
;;

(* Section 5.2: a reserved bit without a negotiated meaning fails the
   connection. Only RSV1 has one here, "compressed", when permessage-deflate
   was agreed, and only on the first frame of a message (RFC 7692, section 6). *)
let check_reserved_bits t (h : Header.t) =
  match h.rsv with
  | 0 -> Ok ()
  | rsv when rsv = Header.rsv1 && Option.is_some t.deflate && is_data h.opcode -> Ok ()
  | _ -> protocol_error "reserved bit set"
;;

(* Section 5.5. *)
let max_control_length = 125

(* Section 5.4: a message's fragments are not mixed with another's, though
   control frames may come between them. *)
let check_opcode t (h : Header.t) =
  match h.opcode, t.message with
  | (Ctrl _ | Nonctrl _), _ -> protocol_error "reserved opcode"
  | (Close | Ping | Pong), _ when not h.final -> protocol_error "fragmented control frame"
  | (Close | Ping | Pong), _ when h.length > max_control_length ->
    protocol_error "control frame too big"
  | (Close | Ping | Pong), _ | (Text | Binary), None | Continuation, Some _ -> Ok ()
  | (Text | Binary), Some _ -> protocol_error "new message inside a fragmented one"
  | Continuation, None -> protocol_error "continuation of no message"
;;

(* What a message may take on the wire. The limit is on the message itself: one
   that does not compress grows a little, by a bit a byte at worst in zlib's
   fixed blocks, and a few bytes a flush. [decompress] holds it to the exact
   limit; this one only bounds what is buffered until then. *)
let[@inline] max_wire_size t ~compressed =
  let max = t.max_message_size in
  if not compressed
  then max
  else if max > Int.max_value / 2
  then Int.max_value
  else max + (max / 4) + 64
;;

let check_size t (h : Header.t) =
  let first, filled =
    match t.message with
    | Some message -> message.first, message.filled
    | None -> h, 0
  in
  let max = max_wire_size t ~compressed:(is_compressed first) in
  if h.length > max - filled && not (Opcode.is_control h.opcode)
  then violation MessageTooBig "message too big"
  else Ok ()
;;

let check_header t h =
  let open Result.Let_syntax in
  let%bind () = check_masking t h in
  let%bind () = check_reserved_bits t h in
  let%bind () = check_opcode t h in
  check_size t h
;;

let no_data = Bytes.create 0

let open_frame t (header : Header.t) =
  let start () = { first = header; data = no_data; filled = 0; utf8 = Utf8.start } in
  let into =
    match header.opcode, t.message with
    | Continuation, Some message -> message
    | _ -> start ()
  in
  if is_data header.opcode && not header.final then t.message <- Some into;
  { header; into; received = 0 }
;;

(* A header is believed up to this length. Past it, memory follows the bytes
   that did arrive: a header of ten bytes must not reserve megabytes of heap
   before payload bytes arrive. *)
let believed_length = 64 * 1024

(* Room for [extra] more bytes. The buffer ends up exactly as long as a message
   that comes in one frame, so that it need not be copied. *)
let reserve { header; into; received } ~extra =
  let capacity = Bytes.length into.data in
  let needed = into.filled + extra in
  if needed > capacity
  then (
    let announced = into.filled + header.length - received in
    let step = Int.max believed_length (2 * capacity) in
    let larger =
      if announced > step
      then Int.max needed step
      else if header.final
      then announced
      else Int.max announced (2 * capacity)
    in
    let data = Bytes.create larger in
    if into.filled > 0
    then Bytes.blit ~src:into.data ~src_pos:0 ~dst:data ~dst_pos:0 ~len:into.filled;
    into.data <- data)
;;

let is_plain_text { first; _ } =
  match first.opcode with
  | Text -> not (is_compressed first)
  | _ -> false
;;

(* Text is checked piece by piece: the connection fails on the first byte that
   cannot be UTF-8, not once a whole message was received for nothing. *)
let append ({ header; into; received } as frame) buf ~pos ~len =
  if len > 0
  then (
    reserve frame ~extra:len;
    let { data; filled; _ } = into in
    Bigstring.To_bytes.blit ~src:buf ~src_pos:pos ~dst:data ~dst_pos:filled ~len;
    Option.iter header.mask ~f:(fun key ->
      Mask.apply key ~offset:received data ~pos:filled ~len);
    into.filled <- filled + len;
    frame.received <- received + len;
    if is_plain_text into then into.utf8 <- Utf8.feed into.utf8 data ~pos:filled ~len)
;;

let not_utf8 = violation InconsistentData "text is not valid UTF-8"

let payload { data; filled; _ } =
  if filled = 0
  then ""
  else (
    let data =
      if Bytes.length data = filled then data else Bytes.sub data ~pos:0 ~len:filled
    in
    Bytes.unsafe_to_string ~no_mutation_while_string_reachable:data)
;;

let decompress t deflate message =
  let check_utf8 = Opcode.equal message.first.opcode Text in
  match
    Permessage_deflate.decompress
      ~check_utf8
      deflate
      ~max_size:t.max_message_size
      (payload message)
  with
  | Error Too_big -> violation MessageTooBig "message too big"
  | Error Invalid_utf8 -> not_utf8
  | Error (Corrupt _) -> violation InconsistentData "invalid compressed data"
  | Ok _ as data -> data
;;

let message_payload t message =
  match t.deflate with
  | Some deflate when is_compressed message.first -> decompress t deflate message
  | _ ->
    if is_plain_text message && not (Utf8.is_complete message.utf8)
    then not_utf8
    else Ok (payload message)
;;

let deliver t { first; _ } payload ~f =
  let length = String.length payload in
  t.given <- t.given + length;
  f { Frame.header = { first with final = true; rsv = 0; mask = None; length }; payload }
;;

let[@inline] deliver_fast t ~opcode ~payload ~length ~f =
  t.given <- t.given + length;
  f
    { Frame.header = { opcode; rsv = 0; final = true; length; mask = None }
    ; payload
    }
;;

(* A chunk of a few kilobytes can hold many messages of [max_message_size] once
   decompressed. After this much the user is to take what there is first. *)
let max_given = 1024 * 1024

(* [frame] has its whole payload. *)
let close_frame t { header; into; _ } ~f =
  match header.opcode with
  | Close | Ping | Pong -> Ok (deliver t into (payload into) ~f)
  | _ when not header.final -> Ok ()
  | _ ->
    if Option.is_some t.message then t.message <- None;
    Result.map (message_payload t into) ~f:(deliver t into ~f)
;;

let clear t =
  t.message <- None;
  t.frame <- None;
  t.direct_message <- None;
  t.direct_frame <- None;
  t.scratch <- empty_bigstring
;;

let ensure_scratch t len =
  if len > Bigstring.length t.scratch
  then t.scratch <- Bigstring.create (Int.max len (Int.max 16384 (2 * Bigstring.length t.scratch)))
;;

let trim_scratch t =
  if Bigstring.length t.scratch > max_kept_scratch then t.scratch <- empty_bigstring
;;

let err_msb =
  { status = Status.ProtocolError
  ; reason = "64-bit payload length has most significant bit set"
  }
;;

let err_non_minimal =
  { status = Status.ProtocolError; reason = "non-minimal payload length" }
;;

let err_masked_from_server =
  { status = Status.ProtocolError; reason = "masked frame from a server" }
;;

let err_unmasked_from_client =
  { status = Status.ProtocolError; reason = "unmasked frame from a client" }
;;

let err_reserved_bit = { status = Status.ProtocolError; reason = "reserved bit set" }
let err_too_big = { status = Status.MessageTooBig; reason = "message too big" }

(* Zero-allocation header parse for single-frame unfragmented data frames.
   Returns an immediate int:
     0 = Fast (fields stored in t.fast_... fields)
     1 = Slow (fall back to general multi-frame/partial/control path)
     2 = Need (t.fast_need bytes needed)
     3 = Error (t.fast_error) *)
let try_fast_data_frame t buf ~pos ~stop =
  let len = stop - pos in
  let b1 = Char.to_int (Bigstringaf.unsafe_get buf pos) in
  let final = b1 land 0x80 <> 0 in
  let rsv = (b1 lsr 4) land 0x7 in
  let opcode_int = b1 land 0xf in
  if (not final) || (opcode_int <> 1 && opcode_int <> 2)
  then 1
  else (
    let b2 = Char.to_int (Bigstringaf.unsafe_get buf (pos + 1)) in
    let masked = b2 land 0x80 <> 0 in
    let frame_len = b2 land 0x7f in
    let mask_size = if masked then 4 else 0 in
    let hdr_size =
      if frame_len < 126
      then 2 + mask_size
      else if frame_len = 126
      then 4 + mask_size
      else 10 + mask_size
    in
    if len < hdr_size
    then (
      t.fast_need <- hdr_size;
      2)
    else (
      let payload_len =
        if frame_len < 126
        then frame_len
        else if frame_len = 126
        then (
          let l = Bigstringaf.unsafe_get_int16_be buf (pos + 2) in
          if l < 126 then -2 else l)
        else if Char.to_int (Bigstringaf.unsafe_get buf (pos + 2)) land 0x80 <> 0
        then -1
        else (
          let l64 = Bigstringaf.unsafe_get_int64_be buf (pos + 2) in
          match Stdlib.Int64.unsigned_to_int l64 with
          | Some l -> if l < 65536 then -2 else l
          | None -> Int.max_value)
      in
      if payload_len < 0
      then (
        t.fast_error <- if payload_len = -1 then err_msb else err_non_minimal;
        3)
      else (
        let masking_ok =
          match t.role with
          | `Server -> masked
          | `Client -> not masked
        in
        if not masking_ok
        then (
          t.fast_error
          <- if masked then err_masked_from_server else err_unmasked_from_client;
          3)
        else (
          let compressed =
            if rsv = 0
            then 0
            else if rsv = Header.rsv1 && Option.is_some t.deflate
            then 1
            else -1
          in
          if compressed < 0
          then (
            t.fast_error <- err_reserved_bit;
            3)
          else (
            let max = max_wire_size t ~compressed:(compressed = 1) in
            if payload_len > max
            then (
              t.fast_error <- err_too_big;
              3)
            else (
              let payload_pos = pos + hdr_size in
              if stop - payload_pos < payload_len
              then 1
              else (
                t.fast_opcode <- opcode_of_int opcode_int;
                t.fast_compressed <- compressed = 1;
                t.fast_masked <- masked;
                t.fast_mask_pos <- payload_pos - 4;
                t.fast_payload_pos <- payload_pos;
                t.fast_payload_len <- payload_len;
                0)))))))
;;

(* [pos] is the first byte not decoded yet, of a chunk from [start] to
   [stop]. *)
let rec decode t buf ~start ~pos ~stop ~should_stop ~f =
  match t.frame with
  | Some frame -> decode_payload t frame buf ~start ~pos ~stop ~should_stop ~f
  | None ->
    (match stop - pos with
     | 0 -> Ok `Continue
     | 1 -> Ok (`Consumed (pos - start, `Need 2))
     | len ->
       if Option.is_none t.message
       then (
         match try_fast_data_frame t buf ~pos ~stop with
         | 2 -> Ok (`Consumed (pos - start, `Need t.fast_need))
         | 3 -> Error t.fast_error
         | 1 -> decode_header t buf ~start ~pos ~stop ~len ~should_stop ~f
         | _ ->
           let opcode = t.fast_opcode in
           let payload_pos = t.fast_payload_pos in
           let payload_len = t.fast_payload_len in
           let next_pos = payload_pos + payload_len in
           if not t.fast_compressed
           then
             if not t.fast_masked
             then
               if Opcode.equal opcode Text
                  && not (Utf8.is_valid_bigstring buf ~pos:payload_pos ~len:payload_len)
               then not_utf8
               else (
                 let payload =
                   if payload_len = 0
                   then ""
                   else Bigstring.To_string.sub buf ~pos:payload_pos ~len:payload_len
                 in
                 deliver_fast t ~opcode ~payload ~length:payload_len ~f;
                 if should_stop ()
                 then (
                   clear t;
                   Ok `Continue)
                 else if t.given >= max_given && next_pos < stop
                 then Ok (`Paused (next_pos - start))
                 else decode t buf ~start ~pos:next_pos ~stop ~should_stop ~f)
             else (
               let mask_pos = t.fast_mask_pos in
               let res =
                 if payload_len = 0
                 then Ok ""
                 else (
                   let dst = Bytes.create payload_len in
                   if Opcode.equal opcode Text
                   then (
                     let all_ascii =
                       Mask.blit_bigstring_to_bytes_check_ascii
                         ~key:buf
                         ~key_pos:mask_pos
                         ~offset:0
                         ~src:buf
                         ~src_pos:payload_pos
                         ~dst
                         ~dst_pos:0
                         ~len:payload_len
                     in
                     if all_ascii
                        || Utf8.is_complete (Utf8.feed Utf8.start dst ~pos:0 ~len:payload_len)
                     then
                       Ok (Bytes.unsafe_to_string ~no_mutation_while_string_reachable:dst)
                     else not_utf8)
                   else (
                     Mask.blit_bigstring_to_bytes
                       ~key:buf
                       ~key_pos:mask_pos
                       ~offset:0
                       ~src:buf
                       ~src_pos:payload_pos
                       ~dst
                       ~dst_pos:0
                       ~len:payload_len;
                     Ok (Bytes.unsafe_to_string ~no_mutation_while_string_reachable:dst)))
               in
               match res with
               | Error _ as e -> e
               | Ok payload ->
                 deliver_fast t ~opcode ~payload ~length:payload_len ~f;
                 if should_stop ()
                 then (
                   clear t;
                   Ok `Continue)
                 else if t.given >= max_given && next_pos < stop
                 then Ok (`Paused (next_pos - start))
                 else decode t buf ~start ~pos:next_pos ~stop ~should_stop ~f)
           else if not t.fast_masked
           then (
             let deflate = Option.value_exn t.deflate in
             match
               Permessage_deflate.decompress_bigstring
                 ~check_utf8:(Opcode.equal opcode Text)
                 deflate
                 ~max_size:t.max_message_size
                 buf
                 ~pos:payload_pos
                 ~len:payload_len
             with
             | Error Too_big -> violation MessageTooBig "message too big"
             | Error Invalid_utf8 -> not_utf8
             | Error (Corrupt _) -> violation InconsistentData "invalid compressed data"
             | Ok payload ->
               deliver_fast t ~opcode ~payload ~length:(String.length payload) ~f;
               if should_stop ()
               then (
                 clear t;
                 Ok `Continue)
               else if t.given >= max_given && next_pos < stop
               then Ok (`Paused (next_pos - start))
               else decode t buf ~start ~pos:next_pos ~stop ~should_stop ~f)
           else (
             let mask_pos = t.fast_mask_pos in
             let deflate = Option.value_exn t.deflate in
             ensure_scratch t payload_len;
             if payload_len > 0
             then
               Mask.blit_bigstring_to_bigstring
                 ~key:buf
                 ~key_pos:mask_pos
                 ~offset:0
                 ~src:buf
                 ~src_pos:payload_pos
                 ~dst:t.scratch
                 ~dst_pos:0
                 ~len:payload_len;
             let res =
               Permessage_deflate.decompress_bigstring
                 ~check_utf8:(Opcode.equal opcode Text)
                 deflate
                 ~max_size:t.max_message_size
                 t.scratch
                 ~pos:0
                 ~len:payload_len
             in
             trim_scratch t;
             match res with
             | Error Too_big -> violation MessageTooBig "message too big"
             | Error Invalid_utf8 -> not_utf8
             | Error (Corrupt _) -> violation InconsistentData "invalid compressed data"
             | Ok payload ->
               deliver_fast t ~opcode ~payload ~length:(String.length payload) ~f;
               if should_stop ()
               then (
                 clear t;
                 Ok `Continue)
               else if t.given >= max_given && next_pos < stop
               then Ok (`Paused (next_pos - start))
               else decode t buf ~start ~pos:next_pos ~stop ~should_stop ~f))
       else decode_header t buf ~start ~pos ~stop ~len ~should_stop ~f)

and decode_header t buf ~start ~pos ~stop ~len ~should_stop ~f =
  match Header.parse buf ~pos ~len with
  | `Need n -> Ok (`Consumed (pos - start, `Need n))
  (* RFC 6455, section 5.2: the most significant bit of a 64-bit length MUST be
     0, and every payload length MUST use the minimal number of bytes. *)
  | `Ok (_, (10 | 14)) when Char.to_int (Bigstring.get buf (pos + 2)) land 0x80 <> 0 ->
    protocol_error "64-bit payload length has most significant bit set"
  | `Ok ({ length; _ }, (4 | 8)) when length < 126 ->
    protocol_error "non-minimal payload length"
  | `Ok ({ length; _ }, (10 | 14)) when length < 65536 ->
    protocol_error "non-minimal payload length"
  | `Ok (header, size) ->
    (match check_header t header with
     | Error _ as e -> e
     | Ok () ->
       decode_payload
         t
         (open_frame t header)
         buf
         ~start
         ~pos:(pos + size)
         ~stop
         ~should_stop
         ~f)

and decode_payload t frame buf ~start ~pos ~stop ~should_stop ~f =
  let len = Int.min (stop - pos) (frame.header.length - frame.received) in
  append frame buf ~pos ~len;
  if Utf8.is_invalid frame.into.utf8
  then not_utf8
  else if frame.received < frame.header.length
  then (
    t.frame <- Some frame;
    Ok `Continue)
  else (
    t.frame <- None;
    let pos = pos + len in
    match close_frame t frame ~f with
    | Error _ as e -> e
    | Ok () when should_stop () ->
      clear t;
      Ok `Continue
    | Ok () when t.given >= max_given && pos < stop -> Ok (`Paused (pos - start))
    | Ok () -> decode t buf ~start ~pos ~stop ~should_stop ~f)
;;

(* Zero-copy direct decoding loop: hands borrowed Bigstring slices to
   [on_message] and control frames to [on_control]. Split and fragmented data
   messages accumulate directly into off-heap [t.scratch] so large split frames
   never allocate on the OCaml major heap. *)

let check_opcode_direct t (h : Header.t) =
  match h.opcode, t.direct_message with
  | (Ctrl _ | Nonctrl _), _ -> protocol_error "reserved opcode"
  | (Close | Ping | Pong), _ when not h.final -> protocol_error "fragmented control frame"
  | (Close | Ping | Pong), _ when h.length > max_control_length ->
    protocol_error "control frame too big"
  | (Close | Ping | Pong), _ | (Text | Binary), None | Continuation, Some _ -> Ok ()
  | (Text | Binary), Some _ -> protocol_error "new message inside a fragmented one"
  | Continuation, None -> protocol_error "continuation of no message"
;;

let check_size_direct t (h : Header.t) =
  let first, filled =
    match t.direct_message with
    | Some dm -> dm.d_first, dm.d_filled
    | None -> h, 0
  in
  let max = max_wire_size t ~compressed:(is_compressed first) in
  if h.length > max - filled && not (Opcode.is_control h.opcode)
  then violation MessageTooBig "message too big"
  else Ok ()
;;

let check_header_direct t h =
  let open Result.Let_syntax in
  let%bind () = check_masking t h in
  let%bind () = check_reserved_bits t h in
  let%bind () = check_opcode_direct t h in
  check_size_direct t h
;;

let open_frame_direct t (header : Header.t) =
  match header.opcode with
  | Close | Ping | Pong ->
    let into = { first = header; data = no_data; filled = 0; utf8 = Utf8.start } in
    Df_ctrl { header; into; received = 0 }
  | _ ->
    let into =
      match header.opcode, t.direct_message with
      | Continuation, Some dm -> dm
      | _ -> { d_first = header; d_buf = t.scratch; d_filled = 0; d_utf8 = Utf8.start }
    in
    if is_data header.opcode && not header.final then t.direct_message <- Some into;
    Df_data { df_header = header; df_into = into; df_received = 0 }
;;

let is_plain_text_direct { d_first; _ } =
  match d_first.opcode with
  | Text -> not (is_compressed d_first)
  | _ -> false
;;

let reserve_direct t (header : Header.t) (into : direct_message) ~received ~extra =
  let capacity = Bigstring.length into.d_buf in
  let needed = into.d_filled + extra in
  if needed > capacity
  then (
    let announced = into.d_filled + header.length - received in
    let step = Int.max believed_length (2 * capacity) in
    let larger =
      if announced > step
      then Int.max needed step
      else if header.final
      then Int.max announced 16384
      else Int.max announced (2 * capacity)
    in
    let data = Bigstring.create larger in
    if into.d_filled > 0
    then Bigstring.blit ~src:into.d_buf ~src_pos:0 ~dst:data ~dst_pos:0 ~len:into.d_filled;
    into.d_buf <- data;
    t.scratch <- data)
;;

let append_direct t header into ~received buf ~pos ~len =
  if len > 0
  then (
    reserve_direct t header into ~received ~extra:len;
    let dst = into.d_buf in
    let filled = into.d_filled in
    (match header.mask with
     | None -> Bigstring.blit ~src:buf ~src_pos:pos ~dst ~dst_pos:filled ~len
     | Some key ->
       Bytes.From_string.blit ~src:key ~src_pos:0 ~dst:t.mask_buf ~dst_pos:0 ~len:4;
       Mask.blit_bigstring_to_bigstring_from_bytes_key
         ~key:t.mask_buf
         ~key_pos:0
         ~offset:received
         ~src:buf
         ~src_pos:pos
         ~dst
         ~dst_pos:filled
         ~len);
    into.d_filled <- filled + len;
    if is_plain_text_direct into
    then into.d_utf8 <- Utf8.feed_bigstring into.d_utf8 dst ~pos:filled ~len)
;;

let close_frame_direct t df ~on_message ~on_control =
  match df with
  | Df_ctrl { into; _ } ->
    let p = payload into in
    deliver t into p ~f:on_control;
    Ok ()
  | Df_data { df_header; df_into; _ } ->
    if not df_header.final
    then Ok ()
    else (
      if Option.is_some t.direct_message then t.direct_message <- None;
      let opcode = df_into.d_first.opcode in
      match t.deflate with
      | Some deflate when is_compressed df_into.d_first ->
        let check_utf8 = Opcode.equal opcode Text in
        let res =
          Permessage_deflate.decompress_bigstring_direct
            ~check_utf8
            deflate
            ~max_size:t.max_message_size
            df_into.d_buf
            ~pos:0
            ~len:df_into.d_filled
        in
        trim_scratch t;
        (match res with
         | Error Too_big -> violation MessageTooBig "message too big"
         | Error Invalid_utf8 -> not_utf8
         | Error (Corrupt _) -> violation InconsistentData "invalid compressed data"
         | Ok (bs, len) ->
           t.given <- t.given + len;
           on_message opcode bs ~pos:0 ~len;
           Permessage_deflate.trim deflate;
           Ok ())
      | _ ->
        if is_plain_text_direct df_into && not (Utf8.is_complete df_into.d_utf8)
        then (
          trim_scratch t;
          not_utf8)
        else (
          let len = df_into.d_filled in
          if len = 0
          then on_message opcode empty_bigstring ~pos:0 ~len:0
          else (
            t.given <- t.given + len;
            on_message opcode df_into.d_buf ~pos:0 ~len;
            trim_scratch t);
          Ok ()))
;;

let rec decode_direct t buf ~start ~pos ~stop ~should_stop ~on_message ~on_control =
  match t.direct_frame with
  | Some df ->
    decode_payload_direct t df buf ~start ~pos ~stop ~should_stop ~on_message ~on_control
  | None ->
    (match stop - pos with
     | 0 -> Ok `Continue
     | 1 -> Ok (`Consumed (pos - start, `Need 2))
     | len ->
       if Option.is_none t.direct_message
       then (
         match try_fast_data_frame t buf ~pos ~stop with
         | 2 -> Ok (`Consumed (pos - start, `Need t.fast_need))
         | 3 -> Error t.fast_error
         | 1 ->
           decode_header_direct t buf ~start ~pos ~stop ~len ~should_stop ~on_message ~on_control
         | _ ->
           let opcode = t.fast_opcode in
           let payload_pos = t.fast_payload_pos in
           let payload_len = t.fast_payload_len in
           let next_pos = payload_pos + payload_len in
           if not t.fast_compressed
           then
             if not t.fast_masked
             then
               (* Zero copy, zero allocation: validate and hand out reader buffer slice directly! *)
               if Opcode.equal opcode Text
                  && not (Utf8.is_valid_bigstring buf ~pos:payload_pos ~len:payload_len)
               then not_utf8
               else (
                 t.given <- t.given + payload_len;
                 on_message opcode buf ~pos:payload_pos ~len:payload_len;
                 if should_stop ()
                 then (
                   clear t;
                   Ok `Continue)
                 else if t.given >= max_given && next_pos < stop
                 then Ok (`Paused (next_pos - start))
                 else
                   decode_direct
                     t
                     buf
                     ~start
                     ~pos:next_pos
                     ~stop
                     ~should_stop
                     ~on_message
                     ~on_control)
             else (
               (* Unmask directly into off-heap reusable scratch Bigstring: zero OCaml heap alloc! *)
               let mask_pos = t.fast_mask_pos in
               let ok =
                 if payload_len = 0
                 then (
                   on_message opcode empty_bigstring ~pos:0 ~len:0;
                   true)
                 else (
                   ensure_scratch t payload_len;
                   if Opcode.equal opcode Text
                   then (
                     let all_ascii =
                       Mask.blit_bigstring_to_bigstring_check_ascii
                         ~key:buf
                         ~key_pos:mask_pos
                         ~offset:0
                         ~src:buf
                         ~src_pos:payload_pos
                         ~dst:t.scratch
                         ~dst_pos:0
                         ~len:payload_len
                     in
                     if all_ascii
                        || Utf8.is_valid_bigstring t.scratch ~pos:0 ~len:payload_len
                     then (
                       t.given <- t.given + payload_len;
                       on_message opcode t.scratch ~pos:0 ~len:payload_len;
                       trim_scratch t;
                       true)
                     else (
                       trim_scratch t;
                       false))
                   else (
                     Mask.blit_bigstring_to_bigstring
                       ~key:buf
                       ~key_pos:mask_pos
                       ~offset:0
                       ~src:buf
                       ~src_pos:payload_pos
                       ~dst:t.scratch
                       ~dst_pos:0
                       ~len:payload_len;
                     t.given <- t.given + payload_len;
                     on_message opcode t.scratch ~pos:0 ~len:payload_len;
                     trim_scratch t;
                     true))
               in
               if not ok
               then not_utf8
               else if should_stop ()
               then (
                 clear t;
                 Ok `Continue)
               else if t.given >= max_given && next_pos < stop
               then Ok (`Paused (next_pos - start))
               else
                 decode_direct
                   t
                   buf
                   ~start
                   ~pos:next_pos
                   ~stop
                   ~should_stop
                   ~on_message
                   ~on_control)
           else if not t.fast_masked
           then (
             let deflate = Option.value_exn t.deflate in
             match
               Permessage_deflate.decompress_bigstring_direct
                 ~check_utf8:(Opcode.equal opcode Text)
                 deflate
                 ~max_size:t.max_message_size
                 buf
                 ~pos:payload_pos
                 ~len:payload_len
             with
             | Error Too_big -> violation MessageTooBig "message too big"
             | Error Invalid_utf8 -> not_utf8
             | Error (Corrupt _) -> violation InconsistentData "invalid compressed data"
             | Ok (out_bs, out_len) ->
               t.given <- t.given + out_len;
               on_message opcode out_bs ~pos:0 ~len:out_len;
               Permessage_deflate.trim deflate;
               if should_stop ()
               then (
                 clear t;
                 Ok `Continue)
               else if t.given >= max_given && next_pos < stop
               then Ok (`Paused (next_pos - start))
               else
                 decode_direct
                   t
                   buf
                   ~start
                   ~pos:next_pos
                   ~stop
                   ~should_stop
                   ~on_message
                   ~on_control)
           else (
             let mask_pos = t.fast_mask_pos in
             let deflate = Option.value_exn t.deflate in
             ensure_scratch t payload_len;
             if payload_len > 0
             then
               Mask.blit_bigstring_to_bigstring
                 ~key:buf
                 ~key_pos:mask_pos
                 ~offset:0
                 ~src:buf
                 ~src_pos:payload_pos
                 ~dst:t.scratch
                 ~dst_pos:0
                 ~len:payload_len;
             let res =
               Permessage_deflate.decompress_bigstring_direct
                 ~check_utf8:(Opcode.equal opcode Text)
                 deflate
                 ~max_size:t.max_message_size
                 t.scratch
                 ~pos:0
                 ~len:payload_len
             in
             trim_scratch t;
             match res with
             | Error Too_big -> violation MessageTooBig "message too big"
             | Error Invalid_utf8 -> not_utf8
             | Error (Corrupt _) -> violation InconsistentData "invalid compressed data"
             | Ok (out_bs, out_len) ->
               t.given <- t.given + out_len;
               on_message opcode out_bs ~pos:0 ~len:out_len;
               Permessage_deflate.trim deflate;
               if should_stop ()
               then (
                 clear t;
                 Ok `Continue)
               else if t.given >= max_given && next_pos < stop
               then Ok (`Paused (next_pos - start))
               else
                 decode_direct
                   t
                   buf
                   ~start
                   ~pos:next_pos
                   ~stop
                   ~should_stop
                   ~on_message
                   ~on_control))
       else
         decode_header_direct
           t
           buf
           ~start
           ~pos
           ~stop
           ~len
           ~should_stop
           ~on_message
           ~on_control)

and decode_header_direct t buf ~start ~pos ~stop ~len ~should_stop ~on_message ~on_control =
  match Header.parse buf ~pos ~len with
  | `Need n -> Ok (`Consumed (pos - start, `Need n))
  | `Ok (_, (10 | 14)) when Char.to_int (Bigstring.get buf (pos + 2)) land 0x80 <> 0 ->
    protocol_error "64-bit payload length has most significant bit set"
  | `Ok ({ length; _ }, (4 | 8)) when length < 126 ->
    protocol_error "non-minimal payload length"
  | `Ok ({ length; _ }, (10 | 14)) when length < 65536 ->
    protocol_error "non-minimal payload length"
  | `Ok (header, size) ->
    (match check_header_direct t header with
     | Error _ as e -> e
     | Ok () ->
       decode_payload_direct
         t
         (open_frame_direct t header)
         buf
         ~start
         ~pos:(pos + size)
         ~stop
         ~should_stop
         ~on_message
         ~on_control)

and decode_payload_direct t df buf ~start ~pos ~stop ~should_stop ~on_message ~on_control =
  match df with
  | Df_ctrl frame ->
    let len = Int.min (stop - pos) (frame.header.length - frame.received) in
    append frame buf ~pos ~len;
    if frame.received < frame.header.length
    then (
      t.direct_frame <- Some df;
      Ok `Continue)
    else (
      t.direct_frame <- None;
      let pos = pos + len in
      match close_frame_direct t df ~on_message ~on_control with
      | Error _ as e -> e
      | Ok () when should_stop () ->
        clear t;
        Ok `Continue
      | Ok () when t.given >= max_given && pos < stop -> Ok (`Paused (pos - start))
      | Ok () ->
        decode_direct t buf ~start ~pos ~stop ~should_stop ~on_message ~on_control)
  | Df_data f ->
    let len = Int.min (stop - pos) (f.df_header.length - f.df_received) in
    append_direct t f.df_header f.df_into ~received:f.df_received buf ~pos ~len;
    f.df_received <- f.df_received + len;
    if Utf8.is_invalid f.df_into.d_utf8
    then not_utf8
    else if f.df_received < f.df_header.length
    then (
      t.direct_frame <- Some df;
      Ok `Continue)
    else (
      t.direct_frame <- None;
      let pos = pos + len in
      match close_frame_direct t df ~on_message ~on_control with
      | Error _ as e -> e
      | Ok () when should_stop () ->
        clear t;
        Ok `Continue
      | Ok () when t.given >= max_given && pos < stop -> Ok (`Paused (pos - start))
      | Ok () ->
        decode_direct t buf ~start ~pos ~stop ~should_stop ~on_message ~on_control)
;;

let never_stop () = false

let feed ?(stop = never_stop) t buf ~pos ~len ~f =
  t.given <- 0;
  let result = decode t buf ~start:pos ~pos ~stop:(pos + len) ~should_stop:stop ~f in
  if Result.is_error result then clear t;
  result
;;

let feed_direct ?(stop = never_stop) t buf ~pos ~len ~on_message ~on_control =
  t.given <- 0;
  let result =
    decode_direct
      t
      buf
      ~start:pos
      ~pos
      ~stop:(pos + len)
      ~should_stop:stop
      ~on_message
      ~on_control
  in
  if Result.is_error result then clear t;
  result
;;
