(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker. All rights reserved.
   Distributed under the ISC license, see terms at the end of the file.
  ---------------------------------------------------------------------------*)

open Core
open Async

(** What a server answered to a handshake. *)
type response =
  { version : string
  ; status : int
  ; reason : string
  ; headers : (string * string) list
  }

type err =
  [ `Connection_error of [ `Exn of exn | `Malformed_response of string ]
  | `Invalid_response of response
  | `Timeout
  ]

val to_error : err -> Error.t
val to_or_error : ('a, err) Deferred.Result.t -> 'a Deferred.Or_error.t

(** The client's side of the opening handshake (RFC 6455, section 4.1), which the
    server has [timeout] to answer. The result is the compression agreed on, if
    any. On an error the reader and the writer are closed. *)
val connect
  :  ?extra_headers:(string * string) list
  -> ?extensions:(string * string option) list
  -> ?protocols:string list
  -> ?timeout:Time_ns.Span.t
  -> Logs.src
  -> Uri.t
  -> Async_uri.Chunk_reader.t
  -> Writer.t
  -> (Permessage_deflate.t option, err) Deferred.Result.t

val get_extensions : (string * string) list -> (string * (string * string option) list) list
val set_extensions : (string * (string * string option) list) list -> (string * string) list

(** The elements of a comma-separated header, over all the lines that have it. *)
val tokens : (string * string) list -> string -> string list

(** Whether [token] is one of {!tokens}, whatever its case. *)
val has_token : (string * string) list -> string -> string -> bool

(** The [Sec-WebSocket-Accept] a server answers to a [Sec-WebSocket-Key]. *)
val accept_proof : string -> string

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
