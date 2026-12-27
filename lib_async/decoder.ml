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

type t =
  { role : [ `Client | `Server ]
  ; deflate : Permessage_deflate.t option
  ; max_message_size : int
  ; mutable message : message option (* a data message missing its last frame *)
  ; mutable frame : frame option (* a frame missing part of its payload *)
  ; mutable given : int (* the bytes of the payloads that this [feed] gave *)
  }

type progress =
  [ `Continue
  | `Consumed of int * [ `Need of int | `Need_unknown ]
  | `Paused of int
  ]

let create ?deflate ~max_message_size role =
  if max_message_size < 0
  then invalid_arg "Decoder.create: negative max_message_size";
  { role; deflate; max_message_size; message = None; frame = None; given = 0 }
;;

let violation status reason = Error { status; reason }
let protocol_error reason = violation Status.ProtocolError reason
let is_compressed (h : Header.t) = Header.has_rsv1 h

let is_data : Opcode.t -> bool = function
  | Text | Binary -> true
  | Continuation | Close | Ping | Pong | Ctrl _ | Nonctrl _ -> false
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
let max_wire_size t ~compressed =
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
  reserve frame ~extra:len;
  let { data; filled; _ } = into in
  Bigstring.To_bytes.blit ~src:buf ~src_pos:pos ~dst:data ~dst_pos:filled ~len;
  Option.iter header.mask ~f:(fun key ->
    Mask.apply key ~offset:received data ~pos:filled ~len);
  into.filled <- filled + len;
  frame.received <- received + len;
  if is_plain_text into then into.utf8 <- Utf8.feed into.utf8 data ~pos:filled ~len
;;

let not_utf8 = violation InconsistentData "text is not valid UTF-8"

let payload { data; filled; _ } =
  let data =
    if Bytes.length data = filled then data else Bytes.sub data ~pos:0 ~len:filled
  in
  Bytes.unsafe_to_string ~no_mutation_while_string_reachable:data
;;

let decompress t deflate message =
  match
    Permessage_deflate.decompress deflate ~max_size:t.max_message_size (payload message)
  with
  | Error Too_big -> violation MessageTooBig "message too big"
  | Error (Corrupt _) -> violation InconsistentData "invalid compressed data"
  | Ok text when Opcode.equal message.first.opcode Text && not (Utf8.is_valid text) ->
    not_utf8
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
  t.frame <- None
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
     | len -> decode_header t buf ~start ~pos ~stop ~len ~should_stop ~f)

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

let never_stop () = false

(* The connection of a peer that broke the protocol lives on for a while, to say
   so. What it had sent of a message does not. *)
let feed ?(stop = never_stop) t buf ~pos ~len ~f =
  t.given <- 0;
  let result = decode t buf ~start:pos ~pos ~stop:(pos + len) ~should_stop:stop ~f in
  if Result.is_error result then clear t;
  result
;;
