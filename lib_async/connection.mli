(** A connection once the handshake is done: frames on the socket, messages in
    the user's two pipes and nothing in between. *)

open Core
open Async
open Fastws

(** Check the options that cannot take every value. {!create} checks them too, but
    by then the handshake is done: call this before starting one.
    @raise Invalid_argument if a value is wrong. *)
val check_options
  :  ?max_message_size:int
  -> ?hb:Time_ns.Span.t
  -> ?max_idle:Time_ns.Span.t
  -> unit
  -> unit

(** The pipes the user reads and writes. The options are those that
    {!Fastws_async} documents.
    @raise Invalid_argument as {!check_options} does. *)
val create
  :  src:Logs.src
  -> ?monitor:Monitor.t
  -> ?on_pong:(Time_ns.t option -> unit)
  -> ?on_close:(Close_frame.t -> unit)
  -> ?hb:Time_ns.Span.t
  -> ?max_idle:Time_ns.Span.t
  -> ?deflate:Permessage_deflate.t
  -> max_message_size:int
  -> role:[ `Client | `Server ]
  -> of_frame:(Frame.t -> 'r)
  -> to_frame:('w -> Frame.t)
  -> Async_uri.Chunk_reader.t
  -> Writer.t
  -> 'r Pipe.Reader.t * 'w Pipe.Writer.t

(** Zero-copy, callback-driven connection backend avoiding per-message pipe and
    string allocations. *)
module Direct : sig
  type t

  type kind =
    | Text
    | Binary

  val create
    :  src:Logs.src
    -> ?monitor:Monitor.t
    -> ?on_pong:(Time_ns.t option -> unit)
    -> ?on_close:(Close_frame.t -> unit)
    -> ?hb:Time_ns.Span.t
    -> ?max_idle:Time_ns.Span.t
    -> ?deflate:Permessage_deflate.t
    -> max_message_size:int
    -> role:[ `Client | `Server ]
    -> Async_uri.Chunk_reader.t
    -> Writer.t
    -> t

  val run
    :  t
    -> on_message:(kind -> Bigstring.t -> pos:int -> len:int -> unit)
    -> unit Deferred.t

  val send : t -> kind -> string -> unit
  val send_sub : t -> kind -> string -> pos:int -> len:int -> unit
  val send_bytes : t -> kind -> Bytes.t -> pos:int -> len:int -> unit
  val send_bigstring : t -> kind -> Bigstring.t -> pos:int -> len:int -> unit
  val send_ping : t -> ?payload:string -> unit -> unit
  val send_close : t -> ?status:Status.t -> ?reason:string -> unit -> unit
  val close : t -> unit
  val is_closed : t -> bool
  val closed : t -> unit Deferred.t
  val is_congested : t -> bool
  val flushed : t -> unit Deferred.t
end
