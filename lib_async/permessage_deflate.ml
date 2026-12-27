open Core

let src = Logs.Src.create "permessage.deflate"

module Lo = (val Logs.src_log src : Logs.LOG)

external inflate_reset : Zlib.stream -> unit = "fastws_inflate_reset"
external deflate_reset : Zlib.stream -> unit = "fastws_deflate_reset"
external inflate_continue : Zlib.stream -> unit = "fastws_inflate_continue"
external is_between_blocks : Zlib.stream -> bool = "fastws_inflate_is_between_blocks"

external deflate_set_window
  :  Zlib.stream
  -> int
  -> int
  -> unit
  = "fastws_deflate_set_window"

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

  (* A parameter given twice, unknown, or with a value it cannot have makes the
     whole offer, or answer, invalid (RFC 7692, section 7.1). Only an offer may
     name [client_max_window_bits] without a value: the client can limit its
     window, to whatever the server picks. *)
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

(* The answer repeats what the offer asks of the server. What the offer lets the
   server ask of the client (a smaller window, no context) would only save
   memory here, so it is not asked. *)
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

(* The streams are made when first used: compressing takes 256 KiB of zlib's
   memory, and most connections here never send a compressed message. *)
type t =
  { inflate : Zlib.stream Lazy.t
  ; deflate : Zlib.stream Lazy.t
  ; reset_inflate : bool
  ; reset_deflate : bool
  ; mutable output : Bytes.t
  ; mutable filled : int
  }

let compression_level = 6

let deflate_stream window_bits =
  let stream = Zlib.deflate_init compression_level false in
  if window_bits < Agreement.max_window_bits
  then deflate_set_window stream compression_level window_bits;
  stream
;;

let create ~reset_inflate ~reset_deflate ~window_bits =
  if window_bits < min_deflate_window_bits
  then Error (sprintf "no support for a window of %d bits" window_bits)
  else
    Ok
      { inflate = lazy (Zlib.inflate_init false)
      ; deflate = lazy (deflate_stream window_bits)
      ; reset_inflate
      ; reset_deflate
      ; output = Bytes.create 0
      ; filled = 0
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

(* The value of an offered [client_max_window_bits] is a promise: the client
   uses no larger window, even if the answer allows one, or says nothing (section
   7.1.2.2). *)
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

let end_stream stream end_ =
  if Lazy.is_val stream
  then (
    try end_ (force stream) with
    | Zlib.Error (what, msg) -> Lo.debug (fun m -> m "%s on close: %s" what msg))
;;

let close t =
  end_stream t.inflate Zlib.inflate_end;
  end_stream t.deflate Zlib.deflate_end;
  t.output <- Bytes.create 0;
  t.filled <- 0
;;

(* One output buffer serves every message of the connection. It starts small,
   and does not stay large because one message was. *)
let initial_output = 16 * 1024
let max_kept_output = 1024 * 1024

(* The buffer never needs to be larger than [most]. *)
let make_room t ~most =
  if t.filled = Bytes.length t.output
  then (
    let doubled =
      if t.filled > Sys.max_string_length / 2
      then Sys.max_string_length
      else 2 * t.filled
    in
    let larger = Bytes.create (Int.max initial_output doubled |> Int.min most) in
    Bytes.blit ~src:t.output ~src_pos:0 ~dst:larger ~dst_pos:0 ~len:t.filled;
    t.output <- larger)
;;

let clear_output t =
  t.filled <- 0;
  if Bytes.length t.output > max_kept_output then t.output <- Bytes.create 0
;;

let take_output t ~len =
  let message = Bytes.To_string.sub t.output ~pos:0 ~len in
  clear_output t;
  message
;;

(* A sync flush ends on these four bytes, which are not sent. *)
let flush_marker = "\x00\x00\xff\xff"

exception Over_max_size

(* Whether a final block ended with [input]. *)
let inflate_all t ~max_size input =
  let stream = force t.inflate in
  let len = String.length input in
  (* One byte over the limit is enough to know, unless there is no limit. *)
  let most = Int.max max_size (max_size + 1) in
  let rec go pos =
    make_room t ~most;
    let room = Bytes.length t.output - t.filled in
    let ended, used, produced =
      Zlib.inflate_string
        stream
        input
        pos
        (len - pos)
        t.output
        t.filled
        room
        Zlib.Z_SYNC_FLUSH
    in
    t.filled <- t.filled + produced;
    if t.filled > max_size then raise Over_max_size;
    if ended then inflate_continue stream;
    let pos = pos + used in
    if pos < len || (produced = room && not ended)
    then (
      if used = 0 && produced = 0 && not ended then failwith "decompression stalled";
      go pos)
    else ended
  in
  go 0
;;

type error =
  | Too_big
  | Corrupt of string

(* The blocks of a message must be whole. What is left of one would be taken for
   the start of the next message. *)
let inflate_message t ~max_size compressed =
  let is_whole =
    inflate_all t ~max_size compressed
    || inflate_all t ~max_size flush_marker
    || is_between_blocks (force t.inflate)
  in
  if not is_whole then failwith "a block is cut short";
  if t.reset_inflate then inflate_reset (force t.inflate)
;;

let decompress t ~max_size = function
  (* An empty message is one byte (RFC 7692, section 7.2.3.6), but a peer whose
     zlib has nothing new to flush may send none. zlib is not told: the marker
     alone is not a whole block. *)
  | "" -> Ok ""
  | compressed ->
    t.filled <- 0;
    (match inflate_message t ~max_size compressed with
     | () -> Ok (take_output t ~len:t.filled)
     | exception Over_max_size ->
       clear_output t;
       Error Too_big
     | exception (Zlib.Error (_, msg) | Failure msg) ->
       clear_output t;
       Error (Corrupt msg))
;;

let deflate_all t input =
  let stream = force t.deflate in
  let len = String.length input in
  let rec go pos =
    make_room t ~most:Sys.max_string_length;
    let room = Bytes.length t.output - t.filled in
    let _, used, produced =
      Zlib.deflate_string
        stream
        input
        pos
        (len - pos)
        t.output
        t.filled
        room
        Zlib.Z_SYNC_FLUSH
    in
    t.filled <- t.filled + produced;
    (* zlib is done when it leaves room. *)
    if produced = room then go (pos + used)
  in
  go 0
;;

(* What an empty message compresses to (RFC 7692, section 7.2.3.6). zlib is not
   asked: with nothing new to flush it outputs nothing, not even the marker. *)
let compressed_empty = "\x00"

let compress t = function
  | "" -> compressed_empty
  | message ->
    t.filled <- 0;
    (match deflate_all t message with
     | () ->
       if t.reset_deflate then deflate_reset (force t.deflate);
       take_output t ~len:(t.filled - String.length flush_marker)
     | exception exn ->
       clear_output t;
       raise exn)
;;
