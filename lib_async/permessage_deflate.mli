type t

val of_params : [ `Client | `Server ] -> (string * _) list -> t
val close : t -> unit

(** Decompress one message, giving up as soon as it is over [max_size]: a few
    kilobytes can stand for gigabytes. *)
val decompress_exn : t -> max_size:int -> string -> string

val compress_exn : t -> string -> string
