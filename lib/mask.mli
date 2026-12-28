(** The masking of client frames (RFC 6455, section 5.3). *)

(** [apply key ~offset b ~pos ~len] masks, or unmasks, the [len] bytes of [b]
    from [pos] in place. [key] is four bytes; [offset] is how far into the
    frame's payload [pos] is, for a payload handled in pieces. *)
val apply : string -> offset:int -> bytes -> pos:int -> len:int -> unit

(** Single-pass copy and mask/unmask helpers reading the 4-byte masking key
    directly from an existing buffer without allocating a key string.
    Source and destination ranges must be disjoint, including across different
    [Bigstringaf.sub] views of the same storage. Within the very same buffer,
    overlap is also supported when [dst_pos <= src_pos]. *)

val blit_string_to_bytes
  :  key:string
  -> key_pos:int
  -> offset:int
  -> src:string
  -> src_pos:int
  -> dst:bytes
  -> dst_pos:int
  -> len:int
  -> unit

val blit_string_to_bytes_from_bytes_key
  :  key:bytes
  -> key_pos:int
  -> offset:int
  -> src:string
  -> src_pos:int
  -> dst:bytes
  -> dst_pos:int
  -> len:int
  -> unit

val blit_string_to_bigstring_from_bytes_key
  :  key:bytes
  -> key_pos:int
  -> offset:int
  -> src:string
  -> src_pos:int
  -> dst:Bigstringaf.t
  -> dst_pos:int
  -> len:int
  -> unit

val blit_bytes_to_bigstring_from_bytes_key
  :  key:bytes
  -> key_pos:int
  -> offset:int
  -> src:bytes
  -> src_pos:int
  -> dst:Bigstringaf.t
  -> dst_pos:int
  -> len:int
  -> unit

val blit_bigstring_to_bigstring_from_bytes_key
  :  key:bytes
  -> key_pos:int
  -> offset:int
  -> src:Bigstringaf.t
  -> src_pos:int
  -> dst:Bigstringaf.t
  -> dst_pos:int
  -> len:int
  -> unit

val blit_bigstring_to_bytes
  :  key:Bigstringaf.t
  -> key_pos:int
  -> offset:int
  -> src:Bigstringaf.t
  -> src_pos:int
  -> dst:bytes
  -> dst_pos:int
  -> len:int
  -> unit

(** Like {!blit_bigstring_to_bytes}, and returns [true] when every unmasked byte
    is 7-bit ASCII ([< 0x80]), allowing callers to skip UTF-8 validation. *)
val blit_bigstring_to_bytes_check_ascii
  :  key:Bigstringaf.t
  -> key_pos:int
  -> offset:int
  -> src:Bigstringaf.t
  -> src_pos:int
  -> dst:bytes
  -> dst_pos:int
  -> len:int
  -> bool

val blit_bigstring_to_bigstring
  :  key:Bigstringaf.t
  -> key_pos:int
  -> offset:int
  -> src:Bigstringaf.t
  -> src_pos:int
  -> dst:Bigstringaf.t
  -> dst_pos:int
  -> len:int
  -> unit

(** Like {!blit_bigstring_to_bigstring}, and returns [true] when every unmasked
    byte is 7-bit ASCII ([< 0x80]). *)
val blit_bigstring_to_bigstring_check_ascii
  :  key:Bigstringaf.t
  -> key_pos:int
  -> offset:int
  -> src:Bigstringaf.t
  -> src_pos:int
  -> dst:Bigstringaf.t
  -> dst_pos:int
  -> len:int
  -> bool
