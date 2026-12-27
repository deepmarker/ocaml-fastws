type t =
  { header : Header.t
  ; payload : string
  }

let create ?rsv ?final ?mask ?(payload = "") opcode =
  let length = String.length payload in
  let header = Header.create ?rsv ?final ?mask ~length opcode in
  { header; payload }
;;

let to_bytes { header; payload } =
  let len = String.length payload in
  let header = { header with length = len } in
  let start = Header.size header in
  let b = Bytes.create (start + len) in
  Header.blit header b ~pos:0;
  (match header.mask with
   | None -> Bytes.blit_string payload 0 b start len
   | Some key ->
     Mask.blit_string_to_bytes
       ~key ~key_pos:0 ~offset:0 ~src:payload ~src_pos:0 ~dst:b ~dst_pos:start ~len);
  b
;;

let compare = Stdlib.compare
let equal = Stdlib.( = )

(* The peer chose these bytes: a line break or a terminal sequence in them must
   not pass for one of the log's. A terminal has two sets of controls, and
   U+009B starts a sequence as ESC [ does. *)
let is_control c =
  let code = Uchar.to_int c in
  code < 0x20 || (code >= 0x7f && code < 0xa0)
;;

(* [s] up to [stop], less a character that [stop] would cut. *)
let escape_controls s ~stop =
  let b = Buffer.create stop in
  let rec add pos =
    if pos < stop
    then (
      let decoded = String.get_utf_8_uchar s pos in
      let length = Uchar.utf_decode_length decoded in
      let is_safe =
        Uchar.utf_decode_is_valid decoded
        && not (is_control (Uchar.utf_decode_uchar decoded))
      in
      if pos + length <= stop
      then (
        if is_safe
        then Buffer.add_substring b s pos length
        else Buffer.add_string b (String.escaped (String.sub s pos length));
        add (pos + length)))
  in
  add 0;
  Buffer.contents b
;;

(* A longer text is cut, unless FASTWS_PP_FULL is set. *)
let max_shown = 4096

let pp ppf = function
  | { header; _ } when Header.has_rsv1 header ->
    (* Compressed data, do not display! *)
    Format.fprintf ppf "%a <compressed data>" Sexplib.Sexp.pp (Header.sexp_of_t header)
  | { header = { opcode = Text; _ } as header; payload } ->
    let len = String.length payload in
    let is_whole = len <= max_shown || Option.is_some (Sys.getenv_opt "FASTWS_PP_FULL") in
    Format.fprintf
      ppf
      "%a <%s%s>"
      Sexplib.Sexp.pp
      (Header.sexp_of_t header)
      (escape_controls payload ~stop:(if is_whole then len else max_shown))
      (if is_whole then "" else "...")
  | { header; _ } ->
    Format.fprintf ppf "%a <binary data>" Sexplib.Sexp.pp (Header.sexp_of_t header)
;;

let is_binary = function
  | { header = { opcode = Binary; _ }; _ } -> true
  | _ -> false
;;

let is_text = function
  | { header = { opcode = Text; _ }; _ } -> true
  | _ -> false
;;

let is_close = function
  | { header = { opcode = Close; _ }; _ } -> true
  | _ -> false
;;

let with_compressed_payload t payload =
  let length = String.length payload in
  let rsv = Header.rsv1 lor t.header.rsv in
  let header = { t.header with length; rsv } in
  { header; payload }
;;

module String = struct
  let kcreate opcode payload =
    match payload with
    | None -> create opcode
    | Some payload -> create ~payload opcode
  ;;

  let empty_text = kcreate Text None
  let empty_binary = kcreate Binary None
  let text msg = kcreate Text (Some msg)
  let binary msg = kcreate Binary (Some msg)
  let ping msg = kcreate Ping (Some msg)
  let pong msg = kcreate Pong (Some msg)
  let createf opcode fmt = Format.kasprintf (fun payload -> create ~payload opcode) fmt
  let pingf fmt = createf Ping fmt
  let pongf fmt = createf Pong fmt
  let textf fmt = createf Text fmt
  let binaryf fmt = createf Binary fmt

  (* A control frame carries 125 bytes at most (RFC 6455, section 5.5), of which two
     are the status. A longer reason is cut, between two characters. *)
  let max_reason = 123

  let cut_reason reason =
    let is_inside at = Char.code reason.[at] land 0xc0 = 0x80 in
    let rec cut at = if at > 0 && is_inside at then cut (at - 1) else at in
    if String.length reason <= max_reason
    then reason
    else String.sub reason 0 (cut max_reason)
  ;;

  let kclose status reason =
    create ~payload:(Status.to_string status ^ cut_reason reason) Close
  ;;

  let close ?status () =
    match status with
    | None -> create Close
    | Some (status, reason) -> kclose status (Option.value reason ~default:"")
  ;;

  let closef ?(status = Status.NormalClosure) fmt = Format.kasprintf (kclose status) fmt
end
