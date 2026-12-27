open Core
open Fastws

let src = Logs.Src.create "permessage.deflate"

module Lo = (val Logs.src_log src : Logs.LOG)

type zstream

external zlib_inflate_init : unit -> zstream = "fastws_zlib_inflate_init"
external zlib_deflate_init : int -> int -> zstream = "fastws_zlib_deflate_init"
external zlib_close : zstream -> unit = "fastws_zlib_close" [@@noalloc]
external zlib_inflate_reset : zstream -> unit = "fastws_zlib_inflate_reset"

external zlib_is_between_blocks
  :  zstream
  -> bool
  = "fastws_zlib_is_between_blocks"
[@@noalloc]

external zlib_inflate_str_to_bytes
  :  zstream
  -> string
  -> int
  -> int
  -> Bytes.t
  -> int
  -> int
  -> int array
  -> int
  = "fastws_zlib_inflate_str_to_bytes_bc" "fastws_zlib_inflate_str_to_bytes"
[@@noalloc]

external zlib_inflate_oneshot_str_to_bytes
  :  zstream
  -> string
  -> int
  -> int
  -> Bytes.t
  -> int
  -> int
  -> bool
  -> int array
  -> int
  = "fastws_zlib_inflate_oneshot_str_to_bytes_bc"
    "fastws_zlib_inflate_oneshot_str_to_bytes"
[@@noalloc]

external zlib_inflate_bs_to_bytes
  :  zstream
  -> Bigstring.t
  -> int
  -> int
  -> Bytes.t
  -> int
  -> int
  -> int array
  -> int
  = "fastws_zlib_inflate_bs_to_bytes_bc" "fastws_zlib_inflate_bs_to_bytes"
[@@noalloc]

external zlib_inflate_oneshot_bs_to_bytes
  :  zstream
  -> Bigstring.t
  -> int
  -> int
  -> Bytes.t
  -> int
  -> int
  -> bool
  -> int array
  -> int
  = "fastws_zlib_inflate_oneshot_bs_to_bytes_bc"
    "fastws_zlib_inflate_oneshot_bs_to_bytes"
[@@noalloc]

external zlib_inflate_str_to_bs
  :  zstream
  -> string
  -> int
  -> int
  -> Bigstring.t
  -> int
  -> int
  -> int array
  -> int
  = "fastws_zlib_inflate_str_to_bs_bc" "fastws_zlib_inflate_str_to_bs"
[@@noalloc]

external zlib_inflate_bs_to_bs
  :  zstream
  -> Bigstring.t
  -> int
  -> int
  -> Bigstring.t
  -> int
  -> int
  -> int array
  -> int
  = "fastws_zlib_inflate_bs_to_bs_bc" "fastws_zlib_inflate_bs_to_bs"
[@@noalloc]

external zlib_inflate_oneshot_bs_to_bs
  :  zstream
  -> Bigstring.t
  -> int
  -> int
  -> Bigstring.t
  -> int
  -> int
  -> bool
  -> int array
  -> int
  = "fastws_zlib_inflate_oneshot_bs_to_bs_bc" "fastws_zlib_inflate_oneshot_bs_to_bs"
[@@noalloc]

external zlib_deflate_str_to_bytes
  :  zstream
  -> string
  -> int
  -> int
  -> Bytes.t
  -> int
  -> int
  -> bool
  -> int array
  -> int
  = "fastws_zlib_deflate_str_to_bytes_bc" "fastws_zlib_deflate_str_to_bytes"
[@@noalloc]

external zlib_deflate_bs_to_bytes
  :  zstream
  -> Bigstring.t
  -> int
  -> int
  -> Bytes.t
  -> int
  -> int
  -> bool
  -> int array
  -> int
  = "fastws_zlib_deflate_bs_to_bytes_bc" "fastws_zlib_deflate_bs_to_bytes"
[@@noalloc]

type params = (string * string option) list

let extension_name = "permessage-deflate"

module Agreement = struct
  type t =
    { server_no_context_takeover : bool
    ; client_no_context_takeover : bool
    ; server_max_window_bits : int option
    ; client_max_window_bits : int option
    }

  let default =
    { server_no_context_takeover = false
    ; client_no_context_takeover = false
    ; server_max_window_bits = None
    ; client_max_window_bits = None
    }
  ;;

  let max_window_bits = 15

  let window_bits value =
    let digits =
      let len = String.length value in
      if len >= 2 && Char.equal value.[0] '"' && Char.equal value.[len - 1] '"'
      then String.sub value ~pos:1 ~len:(len - 2)
      else value
    in
    List.range 8 max_window_bits ~stop:`inclusive
    |> List.find ~f:(fun bits -> String.equal (Int.to_string bits) digits)
  ;;

  let add ~is_offer t (name, value) =
    match String.lowercase name, value, t with
    | "server_no_context_takeover", None, { server_no_context_takeover = false; _ } ->
      Ok { t with server_no_context_takeover = true }
    | "client_no_context_takeover", None, { client_no_context_takeover = false; _ } ->
      Ok { t with client_no_context_takeover = true }
    | "client_max_window_bits", None, { client_max_window_bits = None; _ } when is_offer
      -> Ok { t with client_max_window_bits = Some max_window_bits }
    | "server_max_window_bits", Some value, { server_max_window_bits = None; _ }
      when Option.is_some (window_bits value) ->
      Ok { t with server_max_window_bits = window_bits value }
    | "client_max_window_bits", Some value, { client_max_window_bits = None; _ }
      when Option.is_some (window_bits value) ->
      Ok { t with client_max_window_bits = window_bits value }
    | _ -> Error (sprintf "invalid %s parameter %S" extension_name name)
  ;;

  let of_params ~is_offer params =
    List.fold_result params ~init:default ~f:(add ~is_offer)
  ;;
end

(* zlib has no raw deflate with a window of 256 bytes. *)
let min_deflate_window_bits = 9

let answer { Agreement.server_no_context_takeover; server_max_window_bits; _ } =
  let no_context_takeover =
    if server_no_context_takeover then [ "server_no_context_takeover", None ] else []
  in
  let window =
    Option.map server_max_window_bits ~f:(fun bits ->
      "server_max_window_bits", Some (Int.to_string bits))
  in
  no_context_takeover @ Option.to_list window
;;

let accept_offer (name, params) =
  match String.Caseless.equal name extension_name with
  | false -> None
  | true ->
    (match Agreement.of_params ~is_offer:true params with
     | Error _ -> None
     | Ok { server_max_window_bits = Some bits; _ } when bits < min_deflate_window_bits ->
       None
     | Ok offer -> Some (answer offer))
;;

let accept offers = List.find_map offers ~f:accept_offer

let empty_bytes = Bytes.create 0
let empty_bigstring = Bigstring.create 0

(* The streams are made when first used: compressing takes up to ~256 KiB of
   zlib's memory, and most connections here never send a compressed message. *)
type t =
  { inflate : zstream Lazy.t
  ; deflate : zstream Lazy.t
  ; reset_inflate : bool
  ; reset_deflate : bool
  ; counts : int array
  ; mutable output : Bytes.t
  ; mutable filled : int
  ; mutable output_bs : Bigstring.t
  ; mutable filled_bs : int
  ; mutable def_output : Bytes.t
  ; mutable def_filled : int
  }

let compression_level = 6

let create ~reset_inflate ~reset_deflate ~window_bits =
  if window_bits < min_deflate_window_bits
  then Error (sprintf "no support for a window of %d bits" window_bits)
  else
    Ok
      { inflate = lazy (zlib_inflate_init ())
      ; deflate = lazy (zlib_deflate_init compression_level window_bits)
      ; reset_inflate
      ; reset_deflate
      ; counts = [| 0; 0 |]
      ; output = empty_bytes
      ; filled = 0
      ; output_bs = empty_bigstring
      ; filled_bs = 0
      ; def_output = empty_bytes
      ; def_filled = 0
      }
;;

let of_agreement role (agreement : Agreement.t) =
  Lo.debug (fun m ->
    m
      "context takeover: client %b, server %b"
      (not agreement.client_no_context_takeover)
      (not agreement.server_no_context_takeover));
  let bits = Option.value ~default:Agreement.max_window_bits in
  match role with
  | `Client ->
    create
      ~reset_inflate:agreement.server_no_context_takeover
      ~reset_deflate:agreement.client_no_context_takeover
      ~window_bits:(bits agreement.client_max_window_bits)
  | `Server ->
    create
      ~reset_inflate:agreement.client_no_context_takeover
      ~reset_deflate:agreement.server_no_context_takeover
      ~window_bits:(bits agreement.server_max_window_bits)
;;

let of_params role params =
  Result.bind (Agreement.of_params ~is_offer:false params) ~f:(of_agreement role)
;;

(* Whether the answer keeps to the offer (RFC 7692, section 7.1). A server must not
   limit our window when we did not offer that it may, but it is not one of the
   answers a client must fail on, and it costs nothing to respect. *)
let keeps_to (offer : Agreement.t) (answer : Agreement.t) =
  let server_window_fits =
    match offer.server_max_window_bits, answer.server_max_window_bits with
    | None, _ -> true
    | Some _, None -> false
    | Some limit, Some bits -> bits <= limit
  in
  let client_window_fits =
    match offer.client_max_window_bits, answer.client_max_window_bits with
    | None, _ | _, None -> true
    | Some limit, Some bits -> bits <= limit
  in
  server_window_fits
  && client_window_fits
  && (answer.server_no_context_takeover || not offer.server_no_context_takeover)
;;

let of_answer ~offers params =
  let open Result.Let_syntax in
  let%bind answer = Agreement.of_params ~is_offer:false params in
  let accepted (name, params) =
    match Agreement.of_params ~is_offer:true params with
    | Ok offer when String.Caseless.equal name extension_name && keeps_to offer answer ->
      Some offer.client_max_window_bits
    | Ok _ | Error _ -> None
  in
  match List.find_map offers ~f:accepted with
  | None -> Error (extension_name ^ ": the answer matches no offer")
  | Some offered ->
    let client_max_window_bits =
      Option.merge offered answer.client_max_window_bits ~f:Int.min
    in
    of_agreement `Client { answer with client_max_window_bits }
;;

let end_stream stream = if Lazy.is_val stream then zlib_close (force stream)

let close t =
  end_stream t.inflate;
  end_stream t.deflate;
  t.output <- empty_bytes;
  t.filled <- 0;
  t.output_bs <- empty_bigstring;
  t.filled_bs <- 0;
  t.def_output <- empty_bytes;
  t.def_filled <- 0
;;

(* Reusable output buffers start small and shrink back when a single large
   message grew them past [max_kept_output]. *)
let initial_output = 16 * 1024
let max_kept_output = 1024 * 1024

let[@inline] grow_size ~current ~most =
  let doubled =
    if current > Sys.max_string_length / 2
    then Sys.max_string_length
    else 2 * current
  in
  Int.max initial_output doubled |> Int.min most
;;

let make_room_bytes t ~most =
  if t.filled = Bytes.length t.output
  then (
    let larger = Bytes.create (grow_size ~current:t.filled ~most) in
    if t.filled > 0
    then Bytes.blit ~src:t.output ~src_pos:0 ~dst:larger ~dst_pos:0 ~len:t.filled;
    t.output <- larger)
;;

let clear_output t =
  t.filled <- 0;
  if Bytes.length t.output > max_kept_output then t.output <- empty_bytes
;;

let make_room_bs t ~most =
  if t.filled_bs = Bigstring.length t.output_bs
  then (
    let larger = Bigstring.create (grow_size ~current:t.filled_bs ~most) in
    if t.filled_bs > 0
    then
      Bigstring.blit
        ~src:t.output_bs
        ~src_pos:0
        ~dst:larger
        ~dst_pos:0
        ~len:t.filled_bs;
    t.output_bs <- larger)
;;

let clear_output_bs t =
  t.filled_bs <- 0;
  if Bigstring.length t.output_bs > max_kept_output then t.output_bs <- empty_bigstring
;;

let make_room_def t =
  if t.def_filled = Bytes.length t.def_output
  then (
    let larger = Bytes.create (grow_size ~current:t.def_filled ~most:Sys.max_string_length) in
    if t.def_filled > 0
    then Bytes.blit ~src:t.def_output ~src_pos:0 ~dst:larger ~dst_pos:0 ~len:t.def_filled;
    t.def_output <- larger)
;;

let clear_def_output t =
  t.def_filled <- 0;
  if Bytes.length t.def_output > max_kept_output then t.def_output <- empty_bytes
;;

let flush_marker = "\x00\x00\xff\xff"

type error =
  | Too_big
  | Corrupt of string
  | Invalid_utf8

exception Over_max_size
exception Bad_utf8

(* Continue inflating from [pos..stop] into [t.output : Bytes.t], checking
   [max_size] and (optionally) UTF-8 incrementally after every chunk. *)
let inflate_rest_bytes t stream ~step ~max_size ~most ~check_utf8 ~utf8 src ~pos ~stop =
  let counts = t.counts in
  let rec go pos utf8 =
    make_room_bytes t ~most;
    let room = Int.min (Bytes.length t.output - t.filled) (most - t.filled) in
    let old_filled = t.filled in
    let rc = step stream src pos (stop - pos) t.output old_filled room counts in
    if rc < 0 then failwith "invalid compressed data";
    let used = counts.(0) in
    let produced = counts.(1) in
    t.filled <- old_filled + produced;
    if t.filled > max_size then raise Over_max_size;
    let utf8 =
      if check_utf8 && produced > 0
      then (
        let u = Utf8.feed utf8 t.output ~pos:old_filled ~len:produced in
        if Utf8.is_invalid u then raise Bad_utf8;
        u)
      else utf8
    in
    let pos = pos + used in
    let ended = rc = 1 in
    if pos < stop || (produced = room && not ended)
    then (
      if used = 0 && produced = 0 && not ended then failwith "decompression stalled";
      go pos utf8)
    else ended, utf8
  in
  go pos utf8
;;

let finish_bytes_slow t stream ~step ~max_size ~most ~check_utf8 ~utf8 ~output_full src ~pos ~stop ~marker_pos =
  let ended, utf8 =
    if pos < stop || output_full
    then inflate_rest_bytes t stream ~step ~max_size ~most ~check_utf8 ~utf8 src ~pos ~stop
    else false, utf8
  in
  let ended, utf8 =
    if ended
    then true, utf8
    else
      inflate_rest_bytes
        t
        stream
        ~step:zlib_inflate_str_to_bytes
        ~max_size
        ~most
        ~check_utf8
        ~utf8
        flush_marker
        ~pos:marker_pos
        ~stop:4
  in
  let is_whole = ended || zlib_is_between_blocks stream in
  if not is_whole then failwith "a block is cut short";
  if t.reset_inflate then zlib_inflate_reset stream;
  if check_utf8 && not (Utf8.is_complete utf8) then raise Bad_utf8
;;

let decompress_into_bytes t ~oneshot ~step ~max_size ~check_utf8 src ~pos ~len =
  if len = 0
  then Ok ""
  else (
    t.filled <- 0;
    let most = Int.max max_size (max_size + 1) |> Int.min Sys.max_string_length in
    let stream = force t.inflate in
    let counts = t.counts in
    try
      make_room_bytes t ~most;
      let room = Int.min (Bytes.length t.output) most in
      let rc =
        oneshot stream src pos len t.output 0 room t.reset_inflate counts
      in
      let used = counts.(0) in
      let produced = counts.(1) in
      t.filled <- produced;
      if rc = 4
      then (
        if produced > max_size then raise Over_max_size;
        if check_utf8 && not (Utf8.is_complete (Utf8.feed Utf8.start t.output ~pos:0 ~len:produced))
        then raise Bad_utf8;
        let out = Bytes.To_string.sub t.output ~pos:0 ~len:produced in
        clear_output t;
        Ok out)
      else if rc = -1
      then failwith "invalid compressed data"
      else if rc = -2
      then failwith "a block is cut short"
      else if rc = 2
      then failwith "decompression stalled"
      else (
        if produced > max_size then raise Over_max_size;
        let utf8 =
          if check_utf8 && produced > 0
          then (
            let u = Utf8.feed Utf8.start t.output ~pos:0 ~len:produced in
            if Utf8.is_invalid u then raise Bad_utf8;
            u)
          else Utf8.start
        in
        let next_pos, marker_pos =
          if rc = 3 then pos + len, used - len else pos + used, 0
        in
        finish_bytes_slow
          t
          stream
          ~step
          ~max_size
          ~most
          ~check_utf8
          ~utf8
          src
          ~pos:next_pos
          ~stop:(pos + len)
          ~output_full:(rc = 0 && produced = room)
          ~marker_pos;
        let out = Bytes.To_string.sub t.output ~pos:0 ~len:t.filled in
        clear_output t;
        Ok out)
    with
    | Over_max_size ->
      clear_output t;
      Error Too_big
    | Bad_utf8 ->
      clear_output t;
      Error Invalid_utf8
    | Failure msg ->
      clear_output t;
      Error (Corrupt msg))
;;

let decompress ?(check_utf8 = false) t ~max_size compressed =
  decompress_into_bytes
    t
    ~oneshot:zlib_inflate_oneshot_str_to_bytes
    ~step:zlib_inflate_str_to_bytes
    ~max_size
    ~check_utf8
    compressed
    ~pos:0
    ~len:(String.length compressed)
;;

let decompress_bigstring ?(check_utf8 = false) t ~max_size buf ~pos ~len =
  if pos < 0 || len < 0 || len > Bigstring.length buf - pos
  then invalid_arg "Permessage_deflate.decompress_bigstring";
  decompress_into_bytes
    t
    ~oneshot:zlib_inflate_oneshot_bs_to_bytes
    ~step:zlib_inflate_bs_to_bytes
    ~max_size
    ~check_utf8
    buf
    ~pos
    ~len
;;

(* Off-heap Bigstring decompression for zero-copy Direct mode. *)
let inflate_rest_bs t stream ~step ~max_size ~most ~check_utf8 ~utf8 src ~pos ~stop =
  let counts = t.counts in
  let rec go pos utf8 =
    make_room_bs t ~most;
    let room = Int.min (Bigstring.length t.output_bs - t.filled_bs) (most - t.filled_bs) in
    let old_filled = t.filled_bs in
    let rc = step stream src pos (stop - pos) t.output_bs old_filled room counts in
    if rc < 0 then failwith "invalid compressed data";
    let used = counts.(0) in
    let produced = counts.(1) in
    t.filled_bs <- old_filled + produced;
    if t.filled_bs > max_size then raise Over_max_size;
    let utf8 =
      if check_utf8 && produced > 0
      then (
        let u = Utf8.feed_bigstring utf8 t.output_bs ~pos:old_filled ~len:produced in
        if Utf8.is_invalid u then raise Bad_utf8;
        u)
      else utf8
    in
    let pos = pos + used in
    let ended = rc = 1 in
    if pos < stop || (produced = room && not ended)
    then (
      if used = 0 && produced = 0 && not ended then failwith "decompression stalled";
      go pos utf8)
    else ended, utf8
  in
  go pos utf8
;;

let finish_bs_slow t stream ~step ~max_size ~most ~check_utf8 ~utf8 ~output_full src ~pos ~stop ~marker_pos =
  let ended, utf8 =
    if pos < stop || output_full
    then inflate_rest_bs t stream ~step ~max_size ~most ~check_utf8 ~utf8 src ~pos ~stop
    else false, utf8
  in
  let ended, utf8 =
    if ended
    then true, utf8
    else
      inflate_rest_bs
        t
        stream
        ~step:zlib_inflate_str_to_bs
        ~max_size
        ~most
        ~check_utf8
        ~utf8
        flush_marker
        ~pos:marker_pos
        ~stop:4
  in
  let is_whole = ended || zlib_is_between_blocks stream in
  if not is_whole then failwith "a block is cut short";
  if t.reset_inflate then zlib_inflate_reset stream;
  if check_utf8 && not (Utf8.is_complete utf8) then raise Bad_utf8
;;

let decompress_bigstring_direct ?(check_utf8 = false) t ~max_size buf ~pos ~len =
  if pos < 0 || len < 0 || len > Bigstring.length buf - pos
  then invalid_arg "Permessage_deflate.decompress_bigstring_direct";
  if Bigstring.length t.output_bs > max_kept_output then t.output_bs <- empty_bigstring;
  if len = 0
  then Ok (empty_bigstring, 0)
  else (
    t.filled_bs <- 0;
    let most = Int.max max_size (max_size + 1) |> Int.min Sys.max_string_length in
    let stream = force t.inflate in
    let counts = t.counts in
    try
      make_room_bs t ~most;
      let room = Int.min (Bigstring.length t.output_bs) most in
      let rc =
        zlib_inflate_oneshot_bs_to_bs stream buf pos len t.output_bs 0 room t.reset_inflate counts
      in
      let used = counts.(0) in
      let produced = counts.(1) in
      t.filled_bs <- produced;
      if rc = 4
      then (
        if produced > max_size then raise Over_max_size;
        if check_utf8 && not (Utf8.is_valid_bigstring t.output_bs ~pos:0 ~len:produced)
        then raise Bad_utf8;
        Ok (t.output_bs, produced))
      else if rc = -1
      then failwith "invalid compressed data"
      else if rc = -2
      then failwith "a block is cut short"
      else if rc = 2
      then failwith "decompression stalled"
      else (
        if produced > max_size then raise Over_max_size;
        let utf8 =
          if check_utf8 && produced > 0
          then (
            let u = Utf8.feed_bigstring Utf8.start t.output_bs ~pos:0 ~len:produced in
            if Utf8.is_invalid u then raise Bad_utf8;
            u)
          else Utf8.start
        in
        let next_pos, marker_pos =
          if rc = 3 then pos + len, used - len else pos + used, 0
        in
        finish_bs_slow
          t
          stream
          ~step:zlib_inflate_bs_to_bs
          ~max_size
          ~most
          ~check_utf8
          ~utf8
          buf
          ~pos:next_pos
          ~stop:(pos + len)
          ~output_full:(rc = 0 && produced = room)
          ~marker_pos;
        Ok (t.output_bs, t.filled_bs))
    with
    | Over_max_size ->
      clear_output_bs t;
      Error Too_big
    | Bad_utf8 ->
      clear_output_bs t;
      Error Invalid_utf8
    | Failure msg ->
      clear_output_bs t;
      Error (Corrupt msg))
;;

let decompress_bytes_direct ?(check_utf8 = false) t ~max_size bytes ~pos ~len =
  if pos < 0 || len < 0 || len > Bytes.length bytes - pos
  then invalid_arg "Permessage_deflate.decompress_bytes_direct";
  if Bigstring.length t.output_bs > max_kept_output then t.output_bs <- empty_bigstring;
  if len = 0
  then Ok (empty_bigstring, 0)
  else (
    t.filled_bs <- 0;
    let most = Int.max max_size (max_size + 1) |> Int.min Sys.max_string_length in
    let stream = force t.inflate in
    let src = Bytes.unsafe_to_string ~no_mutation_while_string_reachable:bytes in
    try
      finish_bs_slow
        t
        stream
        ~step:zlib_inflate_str_to_bs
        ~max_size
        ~most
        ~check_utf8
        ~utf8:Utf8.start
        src
        ~pos
        ~stop:(pos + len)
        ~output_full:false
        ~marker_pos:0;
      Ok (t.output_bs, t.filled_bs)
    with
    | Over_max_size ->
      clear_output_bs t;
      Error Too_big
    | Bad_utf8 ->
      clear_output_bs t;
      Error Invalid_utf8
    | Failure msg ->
      clear_output_bs t;
      Error (Corrupt msg))
;;

let deflate_into t ~step src ~pos ~len =
  let stream = force t.deflate in
  let counts = t.counts in
  let stop = pos + len in
  let rec go pos =
    make_room_def t;
    let room = Bytes.length t.def_output - t.def_filled in
    let rc =
      step stream src pos (stop - pos) t.def_output t.def_filled room t.reset_deflate counts
    in
    if rc < 0 then failwith "zlib deflate failed";
    let used = counts.(0) in
    let produced = counts.(1) in
    t.def_filled <- t.def_filled + produced;
    if rc = 0 then go (pos + used)
  in
  go pos
;;

let compressed_empty = "\x00"
let compressed_empty_bytes = Bytes.of_string "\x00"

let compress_slice_into t src ~pos ~len =
  if pos < 0 || len < 0 || len > String.length src - pos
  then invalid_arg "Permessage_deflate.compress_slice_into";
  if Bytes.length t.def_output > max_kept_output then t.def_output <- empty_bytes;
  if len = 0
  then compressed_empty_bytes, 1
  else (
    t.def_filled <- 0;
    try
      deflate_into t ~step:zlib_deflate_str_to_bytes src ~pos ~len;
      t.def_output, t.def_filled - String.length flush_marker
    with
    | exn ->
      clear_def_output t;
      raise exn)
;;

let compress_bytes_into t src ~pos ~len =
  if pos < 0 || len < 0 || len > Bytes.length src - pos
  then invalid_arg "Permessage_deflate.compress_bytes_into";
  let s = Bytes.unsafe_to_string ~no_mutation_while_string_reachable:src in
  compress_slice_into t s ~pos ~len
;;

let compress_bigstring_into t src ~pos ~len =
  if pos < 0 || len < 0 || len > Bigstring.length src - pos
  then invalid_arg "Permessage_deflate.compress_bigstring_into";
  if Bytes.length t.def_output > max_kept_output then t.def_output <- empty_bytes;
  if len = 0
  then compressed_empty_bytes, 1
  else (
    t.def_filled <- 0;
    try
      deflate_into t ~step:zlib_deflate_bs_to_bytes src ~pos ~len;
      t.def_output, t.def_filled - String.length flush_marker
    with
    | exn ->
      clear_def_output t;
      raise exn)
;;

let trim t =
  if Bigstring.length t.output_bs > max_kept_output then clear_output_bs t;
  if Bytes.length t.def_output > max_kept_output then clear_def_output t
;;

let compress t = function
  | "" -> compressed_empty
  | message ->
    let buf, len = compress_slice_into t message ~pos:0 ~len:(String.length message) in
    let out = Bytes.To_string.sub buf ~pos:0 ~len in
    clear_def_output t;
    out
;;
