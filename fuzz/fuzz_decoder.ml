(* The receiving half of the protocol against a receiver of RFC 6455 and RFC 7692
   that is written for whole inputs, with no care for speed. Both must deliver
   the same messages and close with the same status, however the bytes are cut.

   The first byte of the input picks the role, the compression and the limit on
   messages, the second how the bytes are cut. The rest is what the peer sends. *)

open Fastws
module Decoder = Fastws_async__.Decoder
module Deflate = Fastws_async__.Permessage_deflate

let require = Fuzz_main.require

type event =
  | Message of int * string
  | Close of int

type settings =
  { role : [ `Client | `Server ]
  ; deflate : (string * string option) list option
  ; max_message_size : int
  }

let settings byte =
  let bit n = byte land (1 lsl n) <> 0 in
  let context_takeover =
    List.filter_map
      (fun (n, name) -> if bit n then Some (name, None) else None)
      [ 2, "server_no_context_takeover"; 3, "client_no_context_takeover" ]
  in
  { role = (if bit 0 then `Server else `Client)
  ; deflate = (if bit 1 then Some context_takeover else None)
  ; max_message_size = [| 10; 125; 1_000; 70_000 |].((byte lsr 4) land 3)
  }
;;

let with_deflate { role; deflate; _ } f =
  match deflate with
  | None -> f None
  | Some params ->
    let t = Result.get_ok (Deflate.of_params role params) in
    Fun.protect ~finally:(fun () -> Deflate.close t) (fun () -> f (Some t))
;;

module Reference = struct
  type header =
    { opcode : int
    ; final : bool
    ; rsv : int
    ; key : string option
    ; length : int
    ; payload : int (* where it starts *)
    }

  type message =
    { kind : int
    ; compressed : bool
    ; data : string
    }

  let byte s pos = Char.code s.[pos]

  (* Over any limit, how much is no matter. *)
  let rec big_endian s ~pos ~stop length =
    if pos = stop || length > 1 lsl 50
    then length
    else big_endian s ~pos:(pos + 1) ~stop ((length * 256) + byte s pos)
  ;;

  let header s pos =
    let left = String.length s - pos in
    if left < 2
    then None
    else (
      let first = byte s pos
      and second = byte s (pos + 1) in
      let short = second land 127 in
      let extended = if short = 126 then 2 else if short = 127 then 8 else 0 in
      let masked = second > 127 in
      let key = pos + 2 + extended in
      let payload = if masked then key + 4 else key in
      if payload > String.length s
      then None
      else
        Some
          { opcode = first land 15
          ; final = first > 127
          ; rsv = (first lsr 4) land 7
          ; key = (if masked then Some (String.sub s key 4) else None)
          ; length =
              (if extended = 0 then short else big_endian s ~pos:(pos + 2) ~stop:key 0)
          ; payload
          })
  ;;

  let is_control h = h.opcode > 7

  (* The bound on compressed data is [Decoder]'s own, see [max_wire_size]. *)
  let is_too_big settings message h =
    let max = settings.max_message_size in
    let max = if message.compressed then max + (max / 4) + 64 else max in
    (not (is_control h)) && String.length message.data + h.length > max
  ;;

  let breaks_rules settings pending h =
    let is_masked = Option.is_some h.key in
    is_masked <> (settings.role = `Server)
    || (h.rsv <> 0
        && not (h.rsv = 4 && settings.deflate <> None && (h.opcode = 1 || h.opcode = 2)))
    || (not (List.mem h.opcode [ 0; 1; 2; 8; 9; 10 ]))
    || (is_control h && ((not h.final) || h.length > 125))
    || ((not (is_control h)) && Option.is_some pending <> (h.opcode = 0))
  ;;

  let unmask key data =
    match key with
    | None -> data
    | Some key ->
      String.mapi (fun i c -> Char.chr (Char.code c lxor byte key (i mod 4))) data
  ;;

  let finish settings deflate { kind; compressed; data } =
    let text =
      match deflate with
      | Some t when compressed ->
        Deflate.decompress t ~max_size:settings.max_message_size data
      | _ -> Ok data
    in
    match text with
    | Error Too_big -> Close 1009
    | Error (Corrupt _) -> Close 1007
    | Ok text when kind = 1 && not (String.is_valid_utf_8 text) -> Close 1007
    | Ok text -> Message (kind, text)
  ;;

  let receive settings deflate s =
    let rec go pos pending events =
      match header s pos with
      | None -> events
      | Some h when breaks_rules settings pending h -> Close 1002 :: events
      | Some h ->
        let start = { kind = h.opcode; compressed = h.rsv <> 0; data = "" } in
        let message =
          match pending with
          | Some message when not (is_control h) -> message
          | _ -> start
        in
        if is_too_big settings message h
        then Close 1009 :: events
        else (
          let arrived = min h.length (String.length s - h.payload) in
          let data = unmask h.key (String.sub s h.payload arrived) in
          let message = { message with data = message.data ^ data } in
          let is_whole = arrived = h.length in
          let next = go (h.payload + arrived) in
          if
            message.kind = 1
            && (not message.compressed)
            && not (Fuzz_main.begins_utf8 message.data)
          then Close 1007 :: events
          else if not is_whole
          then events
          else if is_control h
          then next pending (Message (h.opcode, data) :: events)
          else if not h.final
          then next (Some message) events
          else (
            match finish settings deflate message with
            | Close _ as close -> close :: events
            | Message _ as message -> next None (message :: events)))
    in
    List.rev (go 0 None [])
  ;;
end

let message { Frame.header; payload } =
  let length = String.length payload in
  require
    (Header.equal header (Header.create ~length header.opcode))
    "delivered with the header of a fragment";
  Message (Opcode.to_int header.opcode, payload)
;;

(* Feed as Async's reader does: what is not consumed comes again, with more. *)
let receive settings deflate ~chunk s =
  let { max_message_size; role; _ } = settings in
  let t = Decoder.create ?deflate ~max_message_size role in
  let buf = Bigstringaf.of_string s ~off:0 ~len:(String.length s) in
  let events = ref [] in
  let f frame = events := message frame :: !events in
  let consumed ~pos ~stop = function
    | `Continue -> stop
    | `Consumed (n, `Need_unknown) -> pos + n
    | `Consumed (n, `Need more) ->
      let left = stop - pos - n in
      require (n >= 0 && left >= 0) "consumed more than there was";
      require (more > left && more <= 14) "asked for a wrong number of bytes";
      pos + n
  in
  let rec go ~pos ~stop =
    match Decoder.feed t buf ~pos ~len:(stop - pos) ~f with
    | Error { status; _ } -> events := Close (Status.to_int status) :: !events
    | Ok progress ->
      let pos = consumed ~pos ~stop progress in
      if stop < String.length s then go ~pos ~stop:(min (String.length s) (stop + chunk))
  in
  go ~pos:0 ~stop:(min chunk (String.length s));
  List.rev !events
;;

let show events =
  let show = function
    | Message (opcode, payload) -> Printf.sprintf "%d %S" opcode payload
    | Close status -> Printf.sprintf "close %d" status
  in
  String.concat "; " (List.map show events)
;;

let check input =
  if String.length input > 2
  then (
    let settings = settings (Char.code input.[0]) in
    let s = String.sub input 2 (String.length input - 2) in
    let expected =
      with_deflate settings (fun deflate -> Reference.receive settings deflate s)
    in
    let check_chunk chunk =
      let events =
        with_deflate settings (fun deflate -> receive settings deflate ~chunk s)
      in
      if events <> expected
      then
        Printf.ksprintf
          failwith
          "in chunks of %d: [%s], not [%s]"
          chunk
          (show events)
          (show expected)
    in
    List.iter check_chunk [ String.length s; 1 + Char.code input.[1] ])
;;

let () = Fuzz_main.run check
