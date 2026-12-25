open Core
open Async
open Alcotest
open Fastws
open Fastws_async

let url = Uri.make ~scheme:"https" ~host:"echo.websocket.org" ~path:"echo" ()
let frame = testable Frame.pp Frame.equal

let connect_f r w =
  (* hello frame *)
  Pipe.read_exn r
  >>= fun _fr ->
  (* write my frame *)
  let msg = Frame.String.textf "msg" in
  Pipe.write_if_open w msg
  >>= fun () ->
  Pipe.read_exn r
  >>= fun msg' ->
  check frame "" msg msg';
  Deferred.unit
;;

let src = Logs.Src.create "fastws.async.raw"

let connect () =
  Async_uri.Chunked.connect url
  >>= fun { r; w; _ } ->
  connect ~src url r w Fn.id Fn.id
  >>= function
  | Error e -> Error.raise (Raw.to_error e)
  | Ok conn -> connect_f (Fastws_async.r conn) (Fastws_async.w conn)
;;

let of_frame { Frame.payload; _ } = payload
let to_frame msg = Frame.String.textf "%s" msg
let msg = "msg"

let connect_ez () =
  Async_uri.Chunked.with_connection url (fun { r; w; _ } ->
    Fastws_async.Raw.to_or_error (Fastws_async.connect url r w of_frame to_frame)
    >>=? fun conn ->
    let r = Fastws_async.r conn
    and w = Fastws_async.w conn in
    Pipe.read r
    >>= fun _hello_frame ->
    Pipe.write w msg
    >>= fun () ->
    Pipe.read r
    >>= fun res ->
    Pipe.close w;
    Pipe.close_read r;
    Deferred.all_unit [ Pipe.closed w; Pipe.closed r ]
    >>= fun () ->
    match res with
    | `Eof -> Deferred.Or_error.fail (Error.of_string "did not receive echo")
    | `Ok msg' ->
      check string "" msg msg';
      Deferred.Or_error.ok_unit)
;;

let with_connection_ez () =
  Async_uri.Chunked.with_connection url (fun { r; w; _ } ->
    Fastws_async.with_connection url r w of_frame to_frame (fun r w ->
      Pipe.read r
      >>= fun _hello ->
      Pipe.write w msg
      >>= fun () ->
      Pipe.read r
      >>| function
      | `Eof -> failwith "did not receive echo"
      | `Ok msg' -> check string "" msg msg')
    |> Fastws_async.Raw.to_or_error)
;;

let runtest a b c =
  Alcotest_async.test_case a b (fun () -> Deferred.Or_error.ok_exn (c ()))
;;

let async =
  [ Alcotest_async.test_case "connect" `Quick connect
  ; runtest "connect_ez" `Quick connect_ez
  ; runtest "with_connection_ez" `Quick with_connection_ez
  ]
;;

let close_payload code reason =
  let payload = Bytes.create (2 + String.length reason) in
  Stdlib.Bytes.set_int16_be payload 0 code;
  Stdlib.Bytes.blit_string reason 0 payload 2 (String.length reason);
  Stdlib.Bytes.unsafe_to_string payload
;;

let close_callback () =
  Unix.pipe (Info.of_string "fastws close input")
  >>= fun (`Reader client_input, `Writer peer_output) ->
  Unix.pipe (Info.of_string "fastws close output")
  >>= fun (`Reader peer_input, `Writer client_output) ->
  let client_reader = Reader.create client_input in
  let client_writer = Writer.create client_output in
  let peer_writer = Writer.create peer_output in
  let peer_reader = Reader.create peer_input in
  let received = Ivar.create () in
  let conn =
    Fastws_async.of_initialized
      ~on_close:(Ivar.fill_if_empty received)
      (Async_uri.Chunk_reader.of_reader client_reader)
      client_writer
      Httpun.Headers.empty
      Fn.id
      Fn.id
  in
  let r = Fastws_async.r conn
  and w = Fastws_async.w conn in
  let mask = "\x01\x02\x03\x04" in
  let payload = Bytes.of_string (close_payload 4009 "subscription limit") in
  Mask.apply mask ~offset:0 payload ~pos:0 ~len:(Bytes.length payload);
  let header = Header.create ~length:(Bytes.length payload) ~mask Close in
  let serializer = Faraday.create 32 in
  Header.serialize serializer header;
  Faraday.write_bytes serializer payload;
  Faraday.close serializer;
  let wire_buf = Faraday.serialize_to_bigstring serializer in
  let wire = Bigstringaf.substring wire_buf ~off:0 ~len:(Bigstringaf.length wire_buf) in
  Writer.write peer_writer wire;
  Writer.flushed peer_writer
  >>= fun () ->
  Ivar.read received
  >>= fun { code; reason } ->
  check (option int) "code" (Some 4009) code;
  check string "reason" "subscription limit" reason;
  Pipe.close w;
  Pipe.close_read r;
  Deferred.all_unit
    [ Writer.close peer_writer
    ; Reader.close peer_reader
    ; Writer.close client_writer
    ; Reader.close client_reader
    ]
;;

let main () =
  Alcotest_async.run
    "fastws-async"
    [ "async", async
    ; "close", [ Alcotest_async.test_case "callback" `Quick close_callback ]
    ]
;;

let () =
  Logs.set_level (Some Debug);
  Logs.set_reporter (Logs_async_reporter.reporter ());
  don't_wait_for (main ());
  never_returns (Scheduler.go ())
;;
