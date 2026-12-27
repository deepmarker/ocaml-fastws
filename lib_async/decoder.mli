(** The receiving half of the protocol: bytes in, whole messages out. It checks
    frames and text as RFC 6455 asks of a receiver, unmasks, joins fragments and
    decompresses. The payload of a Close is left to {!Close_frame.of_payload}. No
    I/O, and no assumption on how the bytes are cut. *)

open Core
open Fastws

type t

(** Why the connection must be failed, as the Close frame is to say it. *)
type violation =
  { status : Status.t
  ; reason : string
  }

(** [create role ~max_message_size] decodes what the peer of a [role] sends: a
    server's peer masks its frames, a client's does not. [deflate] is the
    permessage-deflate agreement, when there is one. A message is failed with
    1009 once it is known to be over [max_message_size], decompressed if it was
    compressed. *)
val create
  :  ?deflate:Permessage_deflate.t
  -> max_message_size:int
  -> [ `Client | `Server ]
  -> t

(** What to do with the rest of a chunk, as [Reader.read_one_chunk_at_a_time]
    takes it, except for [`Paused n]: the messages given so far are large enough
    together for the user to take them first. What follows the first [n] bytes is
    for another {!feed}, before any more is read. *)
type progress =
  [ `Continue
  | `Consumed of int * [ `Need of int | `Need_unknown ]
  | `Paused of int
  ]

(** Decode the next [len] bytes, calling [f] on each message and control frame
    they complete, in order. A message comes as one final frame, unmasked and
    decompressed. If [stop ()] becomes [true] after a delivery, decoding stops
    at once and partial state is dropped. After an error, [t] must not be used
    again. *)
val feed
  :  ?stop:(unit -> bool)
  -> t
  -> Bigstring.t
  -> pos:int
  -> len:int
  -> f:(Frame.t -> unit)
  -> (progress, violation) Result.t

(** Zero-copy decoding: delivers completed data messages to [on_message] as a
    borrowed [Bigstring.t] slice valid only during the call (pointing straight
    into [buf] for unmasked, uncompressed single-frame messages, or into an
    off-heap reusable buffer otherwise), and control frames to [on_control]. *)
val feed_direct
  :  ?stop:(unit -> bool)
  -> t
  -> Bigstring.t
  -> pos:int
  -> len:int
  -> on_message:(Opcode.t -> Bigstring.t -> pos:int -> len:int -> unit)
  -> on_control:(Frame.t -> unit)
  -> (progress, violation) Result.t

(** Drop any partial message, partial frame, or scratch buffer held by [t]. *)
val clear : t -> unit
