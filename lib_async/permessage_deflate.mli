(** The permessage-deflate extension (RFC 7692): its negotiation, and the
    compression of one connection's messages. *)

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

(** Decompress one message, giving up as soon as it is over [max_size]: a few
    kilobytes can stand for gigabytes. *)
val decompress : t -> max_size:int -> string -> (string, error) Result.t

val compress : t -> string -> string
