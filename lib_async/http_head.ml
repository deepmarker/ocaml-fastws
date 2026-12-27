open Core
open Async

type headers = (string * string) list

let get headers name = List.Assoc.find headers name ~equal:String.Caseless.equal

let get_all headers name =
  List.filter_map headers ~f:(fun (n, value) ->
    Option.some_if (String.Caseless.equal n name) value)
;;

type t =
  { first_line : string
  ; headers : headers
  }

(* The end of the blank line that ends the head, looking for it from [from].
   A line may end with a bare LF (RFC 7230, section 3.5). *)
let rec end_of_head buf ~from ~stop =
  let is pos c = pos < stop && Char.equal (Bigstring.get buf pos) c in
  if from >= stop
  then None
  else if not (is from '\n')
  then end_of_head buf ~from:(from + 1) ~stop
  else if is (from + 1) '\n'
  then Some (from + 2)
  else if is (from + 1) '\r' && is (from + 2) '\n'
  then Some (from + 3)
  else end_of_head buf ~from:(from + 1) ~stop
;;

let is_control = function
  | '\t' -> false
  | '\000' .. '\031' | '\127' -> true
  | _ -> false
;;

(* RFC 7230, section 3.2.6. *)
let is_token_char = function
  | '0' .. '9' | 'a' .. 'z' | 'A' .. 'Z' -> true
  | c -> String.mem "!#$%&'*+-.^_`|~" c
;;

let is_token s = (not (String.is_empty s)) && String.for_all s ~f:is_token_char
let is_clean s = not (String.exists s ~f:is_control)

(* No space before the colon, and no control character in a value (RFC 7230,
   section 3.2.4): a bare CR would come out again in a header that repeats it. *)
let parse_header line =
  match String.lsplit2 line ~on:':' with
  | Some (name, value) when is_token name && is_clean value ->
    Ok (name, String.strip value)
  | Some _ | None -> Error (sprintf "malformed header line %S" (String.prefix line 80))
;;

let parse head =
  let lines =
    String.split head ~on:'\n'
    |> List.map ~f:(fun line -> String.chop_suffix_if_exists line ~suffix:"\r")
    |> List.filter ~f:(Fn.non String.is_empty)
  in
  match lines with
  | first_line :: header_lines when is_clean first_line ->
    List.map header_lines ~f:parse_header
    |> Result.all
    |> Result.map ~f:(fun headers -> { first_line; headers })
  | line :: _ -> Error (sprintf "malformed first line %S" (String.prefix line 80))
  | [] -> Error "empty"
;;

(* The head stays in the reader's buffer until it is whole. [Reader.read_line]
   would set aside a buffer of 128 KiB for every piece a line comes in, and it is
   the peer that chooses how many. *)
let read ~max_bytes r =
  let searched = ref 0 in
  let handle_chunk buf ~pos ~len =
    let stop = pos + Int.min len max_bytes in
    let from = pos + Int.max 0 (!searched - 2) in
    searched := stop - pos;
    return
      (match end_of_head buf ~from ~stop with
       | Some end_ ->
         let head = Bigstring.to_string buf ~pos ~len:(end_ - pos) in
         `Stop_consumed (parse head, end_ - pos)
       | None when len >= max_bytes -> `Stop_consumed (Error "too large", 0)
       | None -> `Consumed (0, `Need_unknown))
  in
  Monitor.try_with ~rest:`Log ~extract_exn:true (fun () ->
    Async_uri.Chunk_reader.read_one_chunk_at_a_time r ~handle_chunk)
  >>| function
  | Ok (`Stopped head) -> head
  | Ok (`Eof | `Eof_with_unconsumed_data _) -> Error "the connection was closed"
  | Error exn -> Error (sprintf "the connection failed: %s" (Exn.to_string exn))
;;

let write w { first_line; headers } =
  let bad_header =
    List.find_map headers ~f:(fun (name, value) ->
      if not (is_token name)
      then Some (sprintf "invalid header name %S" name)
      else if not (is_clean value)
      then
        (* Not the value, which may be a credential: errors end up in logs. *)
        Some (sprintf "a control character in the value of %S" name)
      else None)
  in
  if not (is_clean first_line)
  then Error (sprintf "a control character in %S" first_line)
  else (
    match bad_header with
    | Some err -> Error err
    | None when Writer.is_closed w -> Error "the writer is closed"
    | None ->
      Writer.write w first_line;
      Writer.write w "\r\n";
      List.iter headers ~f:(fun (name, value) ->
        Writer.write w name;
        Writer.write w ": ";
        Writer.write w value;
        Writer.write w "\r\n");
      Writer.write w "\r\n";
      Ok ())
;;
