(** UTF-8 checked as it arrives. RFC 6455 (section 8.1) fails a connection
    whose text is not valid UTF-8, and a text message comes in pieces that split
    characters anywhere: across fragments, and across reads of one frame. *)

(** Where the bytes seen so far leave off. *)
type t

(** Nothing seen yet. *)
val start : t

(** [feed t b ~pos ~len] is [t] after [len] more bytes, those of [b] from
    [pos]. *)
val feed : t -> bytes -> pos:int -> len:int -> t

(** Like {!feed}, reading directly from a [Bigstringaf.t] without copying. *)
val feed_bigstring : t -> Bigstringaf.t -> pos:int -> len:int -> t

(** The bytes seen so far begin no valid UTF-8 text, whatever follows. *)
val is_invalid : t -> bool

(** The bytes seen so far are valid UTF-8, ending on a whole character. *)
val is_complete : t -> bool

(** Whether a whole string is valid UTF-8. *)
val is_valid : string -> bool

(** Whether a slice of a [Bigstringaf.t] is valid UTF-8. *)
val is_valid_bigstring : Bigstringaf.t -> pos:int -> len:int -> bool
