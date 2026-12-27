(** The permessage-deflate extension (RFC 7692): its negotiation, and the
    compression of one connection's messages. *)

open Core

type t

(** Extension parameters, as [Fastws_async_raw.get_extensions] reads them. *)
type params = (string * string option) list

val extension_name : string

(** The server's side of the negotiation: the parameters to answer with, for the
    first of the client's offers that can be met. [None] declines them all. *)
val accept : (string * params) list -> params option

(** The compression both sides agreed on: [params] are those of the server's
    answer, on either side. An error is an answer RFC 7692 does not allow, or
    that zlib cannot honour. *)
val of_params : [ `Client | `Server ] -> params -> (t, string) Result.t

(** What a client takes from the answer's parameters, or why it refuses them:
    they must keep to one of the [offers] it sent. *)
val of_answer : offers:(string * params) list -> params -> (t, string) Result.t

(** Free zlib's memory now rather than when the collector finds out. [t] must
    not be used afterwards. *)
val close : t -> unit

type error =
  | Too_big
  | Corrupt of string
  | Invalid_utf8

(** Decompress one message, giving up as soon as it is over [max_size] (or, when
    [check_utf8] is [true], as soon as a decompressed chunk contains invalid
    UTF-8): a few kilobytes can stand for gigabytes. *)
val decompress
  :  ?check_utf8:bool
  -> t
  -> max_size:int
  -> string
  -> (string, error) Result.t

(** Decompress a slice of a [Bigstring.t] directly into a string without copying
    the compressed input first. *)
val decompress_bigstring
  :  ?check_utf8:bool
  -> t
  -> max_size:int
  -> Bigstring.t
  -> pos:int
  -> len:int
  -> (string, error) Result.t

(** Decompress a slice of a [Bigstring.t] into [t]'s reusable off-heap
    [Bigstring.t] output buffer, returning [(buf, len)] valid until the next
    call on [t] or {!close}. Zero OCaml heap allocation. *)
val decompress_bigstring_direct
  :  ?check_utf8:bool
  -> t
  -> max_size:int
  -> Bigstring.t
  -> pos:int
  -> len:int
  -> (Bigstring.t * int, error) Result.t

val decompress_bytes_direct
  :  ?check_utf8:bool
  -> t
  -> max_size:int
  -> Bytes.t
  -> pos:int
  -> len:int
  -> (Bigstring.t * int, error) Result.t

val compress : t -> string -> string

(** Compress [src[pos..pos+len)] into [t]'s reusable buffer, returning
    [(bytes, len)] valid until the next call on [t] or {!close}. *)
val compress_slice_into : t -> string -> pos:int -> len:int -> Bytes.t * int

val compress_bytes_into : t -> Bytes.t -> pos:int -> len:int -> Bytes.t * int

val compress_bigstring_into : t -> Bigstring.t -> pos:int -> len:int -> Bytes.t * int

(** Drop oversized (> 1 MiB) reusable direct/deflate scratch buffers after a
    caller has finished consuming them. *)
val trim : t -> unit
