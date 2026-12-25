(** A connection once the handshake is done: frames on the socket, messages in
    the user's two pipes and nothing in between. *)

open Core
open Async
open Fastws

(** The pipes the user reads and writes. The options are those that
    {!Fastws_async} documents. *)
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
