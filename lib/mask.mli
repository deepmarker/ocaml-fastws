(** The masking of client frames (RFC 6455, section 5.3). *)

(** [apply key ~offset b ~pos ~len] masks, or unmasks, the [len] bytes of [b]
    from [pos] in place. [key] is four bytes; [offset] is how far into the
    frame's payload [pos] is, for a payload handled in pieces. *)
val apply : string -> offset:int -> bytes -> pos:int -> len:int -> unit
