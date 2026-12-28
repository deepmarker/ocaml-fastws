(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker. All rights reserved.
   Distributed under the ISC license, see terms at the end of the file.
  ---------------------------------------------------------------------------*)

module type CRYPTO = sig
  type buffer

  val generate : int -> buffer
  val of_string : string -> buffer
  val to_string : buffer -> string
end

(** Random bytes from the kernel, as RFC 6455 (section 10.3) wants for masking
    keys: a peer that sees some must not be able to tell the next. *)
module Crypto : sig
  include CRYPTO with type buffer = string

  (** Fill [len] bytes of [buf] from [pos] in place with kernel entropy. *)
  val fill : bytes -> pos:int -> len:int -> unit
end

(** The masking keys of one connection: each call of [masking_keys ()] gives the
    next one, from {!Crypto}. They are taken 64 at a time: a system call for each
    costs more than making a small frame. *)
val masking_keys : unit -> unit -> string

val websocket_uuid : string

val headers
  :  ?extensions:(string * string option) list
  -> ?protocols:string list
  -> string
  -> (string * string) list

module Status : sig
  type t =
    | NormalClosure
    | GoingAway
    | ProtocolError
    | UnsupportedDataType
    | InconsistentData
    | ViolatesPolicy
    | MessageTooBig
    | UnsupportedExtension
    | UnexpectedCondition
    | ServiceRestart
    | TryAgainLater
    | BadGateway
    | TLSHandshake
    | Unknown of int

  val is_unknown : t -> bool
  val pp : Format.formatter -> t -> unit
  val of_int : int -> t
  val to_int : t -> int
  val of_payload : string -> t option
end

module Opcode : sig
  type t =
    | Continuation
    | Text
    | Binary
    | Close
    | Ping
    | Pong
    | Ctrl of int
    | Nonctrl of int
  [@@deriving sexp]

  val compare : t -> t -> int
  val equal : t -> t -> bool
  val to_int : t -> int
  val is_control : t -> bool
  val is_std : t -> bool
  val is_continuation : t -> bool
  val pp : Format.formatter -> t -> unit
end

module Header : sig
  type t =
    { opcode : Opcode.t
    ; rsv : int
    ; final : bool
    ; length : int
    ; mask : string option
    }
  [@@deriving sexp_of]

  val rsv1 : int
  val rsv2 : int
  val rsv3 : int
  val has_rsv1 : t -> bool
  val has_rsv2 : t -> bool
  val has_rsv3 : t -> bool
  val compare : t -> t -> int
  val equal : t -> t -> bool
  val pp : Format.formatter -> t -> unit
  val show : t -> string
  val create : ?rsv:int -> ?final:bool -> ?length:int -> ?mask:string -> Opcode.t -> t

  type parse_result =
    [ `Need of int
    | `Ok of t * int
    ]

  (** A length that does not fit an [int] is parsed as [max_int]. *)
  val parse : ?pos:int -> ?len:int -> Bigstringaf.t -> parse_result

  (** The header as it goes on the wire. All header writers use the low
      three bits of [rsv] and reject negative lengths. *)
  val to_bytes : t -> bytes

  (** Write an unmasked header into [b] at [pos] and return bytes written (2..10). *)
  val blit_unmasked
    :  opcode:Opcode.t
    -> rsv:int
    -> final:bool
    -> length:int
    -> bytes
    -> pos:int
    -> int

  (** Write a masked header into [b] at [pos], reading the 4-byte key from
      [key] at [key_pos], and return bytes written (6..14). *)
  val blit_masked_bytes
    :  opcode:Opcode.t
    -> rsv:int
    -> final:bool
    -> length:int
    -> key:bytes
    -> key_pos:int
    -> bytes
    -> pos:int
    -> int

  (** Write a masked or unmasked header directly into a [Bigstringaf.t] at [pos]
      and return bytes written (2..14). *)
  val blit_unmasked_bigstring
    :  opcode:Opcode.t
    -> rsv:int
    -> final:bool
    -> length:int
    -> Bigstringaf.t
    -> pos:int
    -> int

  val blit_masked_bigstring
    :  opcode:Opcode.t
    -> rsv:int
    -> final:bool
    -> length:int
    -> key:bytes
    -> key_pos:int
    -> Bigstringaf.t
    -> pos:int
    -> int

  val serialize : Faraday.t -> t -> unit
end

module Frame : sig
  type t =
    { header : Header.t
    ; payload : string
    }

  (** The frame as it goes on the wire, its payload masked with the header's key
      if it has one. The length written is the payload's, whatever the header
      says. *)
  val to_bytes : t -> bytes

  val with_compressed_payload : t -> string -> t
  val compare : t -> t -> int
  val equal : t -> t -> bool
  val pp : Format.formatter -> t -> unit
  val is_text : t -> bool
  val is_binary : t -> bool
  val is_close : t -> bool

  module String : sig
    val empty_text : t
    val empty_binary : t
    val text : string -> t
    val binary : string -> t
    val ping : string -> t
    val pong : string -> t
    val createf : Opcode.t -> ('a, Format.formatter, unit, t) format4 -> 'a
    val pingf : ('a, Format.formatter, unit, t) format4 -> 'a
    val pongf : ('a, Format.formatter, unit, t) format4 -> 'a
    val textf : ('a, Format.formatter, unit, t) format4 -> 'a
    val binaryf : ('a, Format.formatter, unit, t) format4 -> 'a

    (** The reason, here and in {!closef}, is cut to the 123 bytes that a control
        frame has for it. *)
    val close : ?status:Status.t * string option -> unit -> t

    val closef : ?status:Status.t -> ('a, Format.formatter, unit, t) format4 -> 'a
  end
end

module Close_frame : sig
  type t =
    { code : int option
    ; reason : string
    }
  [@@deriving sexp]

  type error =
    | Payload_length_one
    | Invalid_code of int
    | Invalid_utf8_reason
  [@@deriving sexp]

  val of_payload : string -> (t, error) result
  val pp : Format.formatter -> t -> unit
  val pp_error : Format.formatter -> error -> unit
end

module Utf8 = Utf8
module Mask = Mask

(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker

   Permission to use, copy, modify, and/or distribute this software for any
   purpose with or without fee is hereby granted, provided that the above
   copyright notice and this permission notice appear in all copies.

   THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
   WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
   MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
   ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
   WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
   ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
   OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
  ---------------------------------------------------------------------------*)
