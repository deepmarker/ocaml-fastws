(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker. All rights reserved.
   Distributed under the ISC license, see terms at the end of the file.
  ---------------------------------------------------------------------------*)

open Core
open Async
open Fastws

(** What a connection runs over, kept so that whoever holds the connection can
    ask the kernel about its socket (its queues, round-trip time and
    retransmits) and read what TLS negotiated. *)
type transport =
  { socket : ([ `Active ], Socket.Address.Inet.t) Socket.t
  ; tls : Async_uri.Chunked.tls_info option
    (** [None] for plain TCP, and for a TLS engine that does not report it. *)
  }

(** A WebSocket connection: the messages the peer sent, as ['r], and what to
    send, as ['w]. Abstract so that what a connection carries can grow without
    every consumer being rewritten: read it through {!r}, {!w} and
    {!transport}.

    {b A message is a whole one}: a text or a binary message, defragmented,
    decompressed and, for a text, valid UTF-8. Pings are answered, and a peer
    that breaks the protocol is told so and disconnected, without the user
    hearing of either.

    {b Closing either pipe closes the connection.} What was written before is
    sent, then a Close frame, and the socket is closed once the peer has
    answered with its own, or five seconds later. Over TLS, {!Async_uri} has as
    long again to send what a peer that has stopped reading left behind.

    {b When the connection ends, for whatever reason, both pipes close.} What
    the peer had sent before can still be read from {!r}.

    {b Keep reading {!r}}, even to ignore what comes. While a message waits there
    nothing more is read from the socket, so that a ping, a Close frame or the
    peer hanging up go unseen until it is taken. [max_idle], below, bounds that
    time. [hb] does not, but for a peer that has hung up: a ping to it fails. *)
type ('r, 'w) t

val r : ('r, _) t -> 'r Pipe.Reader.t
val w : (_, 'w) t -> 'w Pipe.Writer.t

(** The socket under the connection, when this module opened it: always for
    {!connect_or_error} and {!connect_or_result}, and for {!connect} and
    {!of_initialized} when given [?transport]. [None] for the connections a
    {!Server} accepts, whose socket belongs to the TCP server. *)
val transport : (_, _) t -> transport option

(** A connection made of two pipes, for a test or a stand-in venue that has no
    socket to speak of. *)
val of_pipes : ?transport:transport -> 'r Pipe.Reader.t -> 'w Pipe.Writer.t -> ('r, 'w) t

(** [close t] closes both pipes. *)
val close : (_, _) t -> unit

(** {1 Options}

    These are the optional arguments the functions below have in common.

    A function given here may be called before the connection has reached its
    caller, as the first messages can come right behind the handshake. It takes a
    busy program, but do not count on the order.

    [max_message_size], 100 MiB by default, is the largest message the peer may
    send, all its fragments together and once decompressed. The connection is
    closed with 1009 as soon as one is known to be larger. A message takes up to
    six times its size in memory while it is put together, when it is compressed
    and in fragments: a server that faces clients it does not trust wants a much
    smaller limit.

    [on_pong] is called on each pong, with the time the ping left when the pong
    answers one of [hb]'s.

    [on_close] is called once, with the first valid Close frame received from
    the peer, before the pipes are closed. It is not called for an end of file
    or a locally initiated close.

    [monitor] gets the exceptions of the functions given here, which end the
    connection, and those of the socket. What such a function starts and that
    fails later goes to the monitor the connection was made in, and does not end
    it.

    [hb] sends a ping that often.

    [max_idle] declares the connection dead when the peer's application has
    sent nothing -- no data, no application-level reply -- for that long,
    closing both pipes so the caller sees an ordinary disconnect and
    reconnects.

    A user that does not read {!r} for that long has the same effect: a feed that
    nobody reads is not being collected.

    A connection whose peer has gone away does not fail on its own. Writes
    still succeed into the kernel's send buffer, and the error only arrives
    when TCP stops retransmitting, which on a default Linux is about fifteen
    minutes; a host resuming from suspend spends all of it looking connected
    and delivering nothing. Only inbound traffic says the peer is there.

    Only Text and Binary reset it. A native pong deliberately does not: RFC
    6455 ping/pong is answered by the peer's websocket library, below whatever
    produces the data, so it attests to the library and not to the feed behind
    it. [hb] therefore keeps the socket warm and is not evidence of life, and
    a deadline here has to be sized against the venue's own application-level
    heartbeat rather than against [hb].

    [hb] and [max_idle] must be positive, and [max_message_size] must not be
    negative. The functions below raise [Invalid_argument] otherwise, before they
    read or send anything, but for {!connect_or_error}, which gives the error. *)

(** The {b server} side of a connection whose handshake is already done, by an
    HTTP server for instance: what it sends is not masked, and what it receives
    must be. The headers are those of the 101 answer, of which only
    [Sec-WebSocket-Extensions] is read, for the compression agreed on.
    @raise Invalid_argument if its permessage-deflate parameters are invalid. *)
val of_initialized
  :  ?src:Logs.src
  -> ?transport:transport
  -> ?max_message_size:int
  -> ?on_pong:(Time_ns.t option -> unit)
  -> ?on_close:(Close_frame.t -> unit)
  -> ?monitor:Monitor.t
  -> ?hb:Time_ns.Span.t
  -> ?max_idle:Time_ns.Span.t
  -> Async_uri.Chunk_reader.t
  -> Writer.t
  -> (string * string) list
  -> (Frame.t -> 'a)
  -> ('b -> Frame.t)
  -> ('a, 'b) t

(** {1 Client}

    [timeout] is how long the server has to answer: the handshake here, and for
    {!connect_or_result} and {!connect_or_error}, which open the socket, the
    TCP and TLS connections as well. Without it a server that accepts the
    connection and says nothing is waited for indefinitely.

    [extensions] is what to offer, permessage-deflate by default. A server that
    accepts something else, or a subprotocol that is not in [protocols], is
    refused. *)

val connect
  :  ?src:Logs.src
  -> ?transport:transport
  -> ?timeout:Time_ns.Span.t
  -> ?max_message_size:int
  -> ?on_pong:(Time_ns.t option -> unit)
  -> ?on_close:(Close_frame.t -> unit)
  -> ?extra_headers:(string * string) list
  -> ?extensions:(string * string option) list
  -> ?protocols:string list
  -> ?monitor:Monitor.t
  -> ?hb:Time_ns.Span.t
  -> ?max_idle:Time_ns.Span.t
  -> Uri.t
  -> Async_uri.Chunk_reader.t
  -> Writer.t
  -> (Frame.t -> 'r)
  -> ('w -> Frame.t)
  -> (('r, 'w) t, Fastws_async_raw.err) Deferred.Result.t

(** As {!connect}, for the time of a function: the connection is closed when it
    returns or raises, and the result is there once the Close frame is out. *)
val with_connection
  :  ?src:Logs.src
  -> ?timeout:Time_ns.Span.t
  -> ?max_message_size:int
  -> ?on_pong:(Time_ns.t option -> unit)
  -> ?on_close:(Close_frame.t -> unit)
  -> ?extra_headers:(string * string) list
  -> ?extensions:(string * string option) list
  -> ?protocols:string list
  -> ?monitor:Monitor.t
  -> ?hb:Time_ns.Span.t
  -> ?max_idle:Time_ns.Span.t
  -> Uri.t
  -> Async_uri.Chunk_reader.t
  -> Writer.t
  -> (Frame.t -> 'r)
  -> ('w -> Frame.t)
  -> ('r Pipe.Reader.t -> 'w Pipe.Writer.t -> 'a Deferred.t)
  -> ('a, Fastws_async_raw.err) Deferred.Result.t

val with_connection'
  :  ?src:Logs.src
  -> ?timeout:Time_ns.Span.t
  -> ?max_message_size:int
  -> ?on_pong:(Time_ns.t option -> unit)
  -> ?on_close:(Close_frame.t -> unit)
  -> ?extra_headers:(string * string) list
  -> ?extensions:(string * string option) list
  -> ?protocols:string list
  -> ?monitor:Monitor.t
  -> ?hb:Time_ns.Span.t
  -> ?max_idle:Time_ns.Span.t
  -> Uri.t
  -> Async_uri.Chunk_reader.t
  -> Writer.t
  -> (Frame.t -> 'r)
  -> ('w -> Frame.t)
  -> ('r Pipe.Reader.t -> 'w Pipe.Writer.t -> 'a Deferred.t)
  -> 'a Deferred.Or_error.t

val of_frame_s : Frame.t -> string
val to_frame_s : string -> Frame.t

(** As {!connect_or_error}, but the failure stays a value the caller can read:
    a worker that paces its dials per IP reads a venue's 429 or 418 from it.
    [timeout] bounds the whole, and is [`Timeout] whatever step it ends. *)
val connect_or_result
  :  ?src:Logs.src
  -> ?timeout:Time_ns.Span.t
  -> ?max_message_size:int
  -> ?on_pong:(Time_ns.t option -> unit)
  -> ?on_close:(Close_frame.t -> unit)
  -> ?extra_headers:(string * string) list
  -> ?extensions:(string * string option) list
  -> ?protocols:string list
  -> ?monitor:Monitor.t
  -> ?hb:Time_ns.Span.t
  -> ?max_idle:Time_ns.Span.t
  -> (Frame.t -> 'r)
  -> ('w -> Frame.t)
  -> Uri.t
  -> (('r, 'w) t, Fastws_async_raw.err) Deferred.Result.t

(** Open a socket to the host of the URL, with TLS if its scheme says so, and
    {!connect} over it. [timeout] bounds the whole. *)
val connect_or_error
  :  ?src:Logs.src
  -> ?timeout:Time_ns.Span.t
  -> ?max_message_size:int
  -> ?on_pong:(Time_ns.t option -> unit)
  -> ?on_close:(Close_frame.t -> unit)
  -> ?extra_headers:(string * string) list
  -> ?extensions:(string * string option) list
  -> ?protocols:string list
  -> ?monitor:Monitor.t
  -> ?hb:Time_ns.Span.t
  -> ?max_idle:Time_ns.Span.t
  -> (Frame.t -> 'r)
  -> ('w -> Frame.t)
  -> Uri.t
  -> ('r, 'w) t Deferred.Or_error.t

(** {1 Server} *)

(** Accept WebSocket upgrades on a socket (RFC 6455, section 4.2). The
    connection a server gets is the same [('r, 'w) t] a client gets from
    {!connect}. *)
module Server : sig
  type request =
    { target : string (** path and query of the upgrade request *)
    ; headers : (string * string) list
    }

  (** Read the client's upgrade request from [r], check it, and answer on [w]:
      101 and the connection on success; 426 (with the supported version) for
      a [Sec-WebSocket-Version] other than 13; 408 when the request is not
      complete after [handshake_timeout], 10 s by default; 403 when [authorize]
      returns an error; 500 when [extra_headers] or [protocol] gives a control
      character; 400 for anything else that is not an upgrade request.
      The request head is bounded (16 KiB).

      {b Anyone can connect until [authorize] says otherwise}, a web page the
      user of a browser happens to visit included: browsers do not apply the
      same-origin policy to WebSockets, and send the cookies along. It is the
      place to check the [Origin], and the credentials if there are any. It has
      what is left of [handshake_timeout] to answer, and the client gets a 503
      after that.

      [protocol] picks one of the subprotocols the client offered, in the
      order offered; by default none is. [deflate], off by default, accepts
      permessage-deflate from a client that offers it. It costs up to some
      300 KiB per connection, and tells the length of the compressed messages:
      not for one that has a secret and something an attacker chose in it.
      [extra_headers] go on the 101. The other optional arguments are the
      common ones, above. *)
  val accept
    :  ?src:Logs.src
    -> ?handshake_timeout:Time_ns.Span.t
    -> ?max_message_size:int
    -> ?on_pong:(Time_ns.t option -> unit)
    -> ?on_close:(Close_frame.t -> unit)
    -> ?monitor:Monitor.t
    -> ?hb:Time_ns.Span.t
    -> ?max_idle:Time_ns.Span.t
    -> ?authorize:(request -> unit Deferred.Or_error.t)
    -> ?protocol:(string list -> string option)
    -> ?deflate:bool
    -> ?extra_headers:(string * string) list
    -> Reader.t
    -> Writer.t
    -> (Frame.t -> 'a)
    -> ('b -> Frame.t)
    -> (request * ('a, 'b) t) Deferred.Or_error.t

  (** A TCP server that runs [handler] on each accepted WebSocket connection
      and closes the connection when it returns, after sending what [handler]
      had written. Requests refused by {!accept} are answered and reported to
      [on_refused].

      [max_connections] are served at a time and the others wait. The default is
      three quarters of the process's limit on open files, and 10 000 at most:
      accepting a connection with no file left takes the server down. *)
  val serve
    :  ?src:Logs.src
    -> ?max_connections:int
    -> ?handshake_timeout:Time_ns.Span.t
    -> ?max_message_size:int
    -> ?on_pong:(Time_ns.t option -> unit)
    -> ?on_close:(Close_frame.t -> unit)
    -> ?monitor:Monitor.t
    -> ?hb:Time_ns.Span.t
    -> ?max_idle:Time_ns.Span.t
    -> ?authorize:(request -> unit Deferred.Or_error.t)
    -> ?protocol:(string list -> string option)
    -> ?deflate:bool
    -> ?extra_headers:(string * string) list
    -> ?on_refused:(Socket.Address.Inet.t -> Error.t -> unit)
    -> (Socket.Address.Inet.t, 'port) Tcp.Where_to_listen.t
    -> (Frame.t -> 'a)
    -> ('b -> Frame.t)
    -> (Socket.Address.Inet.t -> request -> ('a, 'b) t -> unit Deferred.t)
    -> (Socket.Address.Inet.t, 'port) Tcp.Server.t Deferred.t
end

(** {1 Direct zero-copy API}

    Zero-copy, callback-driven WebSocket connections avoiding per-message pipe,
    string, and major-heap payload allocations. Received messages are passed to
    [on_message] as borrowed [Bigstring.t] slices valid only during the call;
    copy out any bytes needed afterwards. Outgoing frames are blitted and masked
    directly into the writer's off-heap buffer in a single pass. *)
module Direct : sig
  type t

  type kind =
    | Text
    | Binary

  val transport : t -> transport option

  (** Start reading frames and deliver completed messages to [on_message] until
      the connection ends. Resolves when the connection is over.

      An exception raised by [on_message] (or [on_pong] / [on_close]) logs an
      error, closes the connection with 1003, and is sent to [?monitor] if one
      was given (otherwise [run] resolves normally without re-raising).
      @raise Invalid_argument if {!run} was already called on this connection. *)
  val run
    :  t
    -> on_message:(kind -> Bigstring.t -> pos:int -> len:int -> unit)
    -> unit Deferred.t

  val send : t -> kind -> string -> unit
  val send_sub : t -> kind -> string -> pos:int -> len:int -> unit
  val send_bytes : t -> kind -> Bytes.t -> pos:int -> len:int -> unit
  val send_bigstring : t -> kind -> Bigstring.t -> pos:int -> len:int -> unit

  (** Send a Ping frame (payload at most 125 bytes). *)
  val send_ping : t -> ?payload:string -> unit -> unit

  (** Initiate an orderly close with an optional status code and reason. *)
  val send_close : t -> ?status:Status.t -> ?reason:string -> unit -> unit

  (** Initiate an orderly close with an empty Close frame. *)
  val close : t -> unit

  val is_closed : t -> bool
  val closed : t -> unit Deferred.t

  (** [true] when unsent bytes queued in the writer exceed the congestion mark
      (64 KiB). Callers sending in a loop can await {!flushed} for backpressure. *)
  val is_congested : t -> bool

  val flushed : t -> unit Deferred.t

  val of_initialized
    :  ?src:Logs.src
    -> ?transport:transport
    -> ?max_message_size:int
    -> ?on_pong:(Time_ns.t option -> unit)
    -> ?on_close:(Close_frame.t -> unit)
    -> ?monitor:Monitor.t
    -> ?hb:Time_ns.Span.t
    -> ?max_idle:Time_ns.Span.t
    -> Async_uri.Chunk_reader.t
    -> Writer.t
    -> (string * string) list
    -> t

  val connect
    :  ?src:Logs.src
    -> ?transport:transport
    -> ?timeout:Time_ns.Span.t
    -> ?max_message_size:int
    -> ?on_pong:(Time_ns.t option -> unit)
    -> ?on_close:(Close_frame.t -> unit)
    -> ?extra_headers:(string * string) list
    -> ?extensions:(string * string option) list
    -> ?protocols:string list
    -> ?monitor:Monitor.t
    -> ?hb:Time_ns.Span.t
    -> ?max_idle:Time_ns.Span.t
    -> Uri.t
    -> Async_uri.Chunk_reader.t
    -> Writer.t
    -> (t, Fastws_async_raw.err) Deferred.Result.t

  val connect_or_result
    :  ?src:Logs.src
    -> ?timeout:Time_ns.Span.t
    -> ?max_message_size:int
    -> ?on_pong:(Time_ns.t option -> unit)
    -> ?on_close:(Close_frame.t -> unit)
    -> ?extra_headers:(string * string) list
    -> ?extensions:(string * string option) list
    -> ?protocols:string list
    -> ?monitor:Monitor.t
    -> ?hb:Time_ns.Span.t
    -> ?max_idle:Time_ns.Span.t
    -> Uri.t
    -> (t, Fastws_async_raw.err) Deferred.Result.t

  val connect_or_error
    :  ?src:Logs.src
    -> ?timeout:Time_ns.Span.t
    -> ?max_message_size:int
    -> ?on_pong:(Time_ns.t option -> unit)
    -> ?on_close:(Close_frame.t -> unit)
    -> ?extra_headers:(string * string) list
    -> ?extensions:(string * string option) list
    -> ?protocols:string list
    -> ?monitor:Monitor.t
    -> ?hb:Time_ns.Span.t
    -> ?max_idle:Time_ns.Span.t
    -> Uri.t
    -> t Deferred.Or_error.t

  module Server : sig
    val accept
      :  ?src:Logs.src
      -> ?handshake_timeout:Time_ns.Span.t
      -> ?max_message_size:int
      -> ?on_pong:(Time_ns.t option -> unit)
      -> ?on_close:(Close_frame.t -> unit)
      -> ?monitor:Monitor.t
      -> ?hb:Time_ns.Span.t
      -> ?max_idle:Time_ns.Span.t
      -> ?authorize:(Server.request -> unit Deferred.Or_error.t)
      -> ?protocol:(string list -> string option)
      -> ?deflate:bool
      -> ?extra_headers:(string * string) list
      -> Reader.t
      -> Writer.t
      -> (Server.request * t) Deferred.Or_error.t

    val serve
      :  ?src:Logs.src
      -> ?max_connections:int
      -> ?handshake_timeout:Time_ns.Span.t
      -> ?max_message_size:int
      -> ?on_pong:(Time_ns.t option -> unit)
      -> ?on_close:(Close_frame.t -> unit)
      -> ?monitor:Monitor.t
      -> ?hb:Time_ns.Span.t
      -> ?max_idle:Time_ns.Span.t
      -> ?authorize:(Server.request -> unit Deferred.Or_error.t)
      -> ?protocol:(string list -> string option)
      -> ?deflate:bool
      -> ?extra_headers:(string * string) list
      -> ?on_refused:(Socket.Address.Inet.t -> Error.t -> unit)
      -> (Socket.Address.Inet.t, 'port) Tcp.Where_to_listen.t
      -> (Socket.Address.Inet.t -> Server.request -> t -> unit Deferred.t)
      -> (Socket.Address.Inet.t, 'port) Tcp.Server.t Deferred.t
  end
end

module Raw = Fastws_async_raw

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
