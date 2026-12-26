(** What the harnesses share: where an input comes from, and how one fails. *)

(** [run check] calls [check] on the contents of each file that the command line
    names, or that is in a directory it names. This is how a corpus, or a crash
    that AFL found, is replayed. With no argument the input is stdin, as AFL gives
    it: with [afl-persistent] installed one process then checks many, so [check]
    must leave nothing behind for the next one.

    An input fails by raising. *)
val run : (string -> unit) -> unit

(** [require ok what] raises unless [ok]. *)
val require : bool -> string -> unit

(** Whether some valid UTF-8 text begins with these bytes, according to the
    standard library. *)
val begins_utf8 : string -> bool
