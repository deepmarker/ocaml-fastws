let require ok what = if not ok then failwith what

(* AFL writes every input of a persistent process to the one file that is stdin,
   and rewinds it. A channel would go on with what it has buffered. *)
let read_stdin () =
  let chunk = Bytes.create 65_536 in
  let input = Buffer.create 65_536 in
  let rec go () =
    match Unix.read Unix.stdin chunk 0 (Bytes.length chunk) with
    | 0 -> Buffer.contents input
    | n ->
      Buffer.add_subbytes input chunk 0 n;
      go ()
  in
  go ()
;;

let files path =
  if Sys.is_directory path
  then (
    let names = Sys.readdir path in
    Array.sort compare names;
    List.map (Filename.concat path) (Array.to_list names)
    |> List.filter (Fun.negate Sys.is_directory))
  else [ path ]
;;

let replay check file =
  try check (In_channel.with_open_bin file In_channel.input_all) with
  | exn ->
    let trace = Printexc.get_raw_backtrace () in
    prerr_endline ("failed on " ^ file);
    Printexc.raise_with_backtrace exn trace
;;

(* An exception would abort, and where core dumps go to some program, that takes so
   long that AFL sees a hang. *)
let check_stdin check () =
  try check (read_stdin ()) with
  | exn ->
    prerr_endline (Printexc.to_string exn);
    Unix.kill (Unix.getpid ()) Sys.sigkill
;;

let run check =
  match List.tl (Array.to_list Sys.argv) with
  | [] -> Persistent.run (check_stdin check)
  | paths -> List.iter (replay check) (List.concat_map files paths)
;;

(* What can complete a character cut anywhere: each lead byte takes some of
   these after it, or none at all. *)
let completions = [ ""; "\x80"; "\x80\x80"; "\x80\x80\x80"; "\xa0\x80"; "\x90\x80\x80" ]

let begins_utf8 s =
  let rec cut_character pos =
    if pos = String.length s
    then ""
    else (
      let decoded = String.get_utf_8_uchar s pos in
      if Uchar.utf_decode_is_valid decoded
      then cut_character (pos + Uchar.utf_decode_length decoded)
      else String.sub s pos (String.length s - pos))
  in
  let cut = cut_character 0 in
  String.length cut < 4
  && List.exists (fun rest -> String.is_valid_utf_8 (cut ^ rest)) completions
;;
