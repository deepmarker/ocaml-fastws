(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker. All rights reserved.
   Distributed under the ISC license, see terms at the end of the file.
  ---------------------------------------------------------------------------*)

open Core
open Async
open Httpun
open Fastws

type err =
  [ `Connection_error of Client_connection.error
  | `Invalid_response of Response.t
  | `Timeout
  ]

val to_error : err -> Error.t
val to_or_error : ('a, err) Deferred.Result.t -> 'a Deferred.Or_error.t

(** What the peer sent, up to the first breach of the protocol, after which the
    pipe is closed. *)
type incoming = (Frame.t, Decoder.violation) Result.t Pipe.Reader.t

(** [timeout] is how long the server has to answer the handshake. The
    compression returned is the one agreed on. *)
val connect
  :  ?extra_headers:Headers.t
  -> ?extensions:(string * string option) list
  -> ?protocols:string list
  -> ?timeout:Time_ns.Span.t
  -> ?monitor:Monitor.t
  -> max_message_size:int
  -> Logs.src
  -> Uri.t
  -> Async_uri.Chunk_reader.t
  -> Writer.t
  -> ( Permessage_deflate.t option * incoming * Frame.t Pipe.Writer.t
       , err )
       Deferred.Result.t

val get_extensions : Headers.t -> (string * (string * string option) list) list
val set_extensions : (string * (string * string option) list) list -> Headers.t

(** The elements of a comma-separated header, over all the lines that have it. *)
val tokens : Headers.t -> string -> string list

(** Whether [token] is one of {!tokens}, whatever its case. *)
val has_token : Headers.t -> string -> string -> bool

(** The [Sec-WebSocket-Accept] a server answers to a [Sec-WebSocket-Key]. *)
val accept_proof : string -> string

(** The connection after the handshake, as the given role. *)
val of_initialized
  :  ?monitor:Monitor.t
  -> ?deflate:Permessage_deflate.t
  -> max_message_size:int
  -> [ `Client | `Server ]
  -> Logs.src
  -> Async_uri.Chunk_reader.t
  -> Writer.t
  -> incoming * Frame.t Pipe.Writer.t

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
