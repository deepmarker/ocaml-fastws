(** The head of an HTTP/1.1 message, all there is to a WebSocket handshake: a
    first line, header lines, and a blank one. *)

open Core
open Async

type headers = (string * string) list

(** The value of the first header of this name, whatever its case. *)
val get : headers -> string -> string option

val get_all : headers -> string -> string list

type t =
  { first_line : string
  ; headers : headers
  }

(** Read a head of at most [max_bytes], and nothing after it. An error says what
    is wrong with it, or that the peer hung up. *)
val read : max_bytes:int -> Async_uri.Chunk_reader.t -> (t, string) Deferred.Result.t

(** Write a head. An error, and nothing written, when [w] is closed, or when a line
    has a control character: it would let whoever chose its content add lines. The
    error names the header at fault, and leaves out its value. *)
val write : Writer.t -> t -> (unit, string) Result.t
