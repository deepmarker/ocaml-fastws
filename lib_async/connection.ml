open Core
open Async
module Time_ns = Time_ns_unix
open Fastws

(* The sending side: the socket's writer, and what decides whether a frame may
   still go out. *)
type sender =
  { src : Logs.src
  ; next_key : (unit -> string) option (** The masking keys, for a client. *)
  ; writer : Writer.t
  ; mutable close_sent : bool
  ; mutable late_pong : Frame.t option
    (** The answer to the last ping, held back while the peer is not reading. *)
  }

type ('r, 'w) t =
  { sender : sender
  ; monitor : Monitor.t option
  ; on_pong : Time_ns.t option -> unit
  ; on_close : Close_frame.t -> unit
  ; opened : Time_ns.t
  ; mutable last_recv : Time_ns.t
    (** When the peer's application last sent something, a text or a binary
        message. What {!liveness} watches. *)
  ; mutable last_frame : Frame.t option
    (** The Close frame to end with, once the peer has ended the connection: the
        answer to its own, or what it did wrong. Nothing it sends after that
        counts. *)
  ; over : unit Ivar.t (** Filled when nothing more is to be sent or received. *)
  ; of_frame : Frame.t -> 'r
  ; to_user : 'r Pipe.Writer.t
  ; from_user : 'w Pipe.Reader.t
  ; w : 'w Pipe.Writer.t
    (** The other end of [from_user], to close it and keep what it holds. *)
  ; flush_target : Writer.t option ref
    (** The pipe keeps its consumer after close. The consumer holds only this
        reference, cleared when nothing more can be flushed. *)
  ; too_late : unit Deferred.t
    (** {!close_timeout} after the user closed the connection, or after it was over:
        the socket is closed, whatever is left to send. *)
  ; context : Execution_context.t
    (** The one the connection was made in, for the functions the user gave. *)
  }

let is_over t = Ivar.is_full t.over

(* {1 Ending} *)

(* How long a connection lasts once the user has closed it: to send what is still
   queued, the Close frame last, and for the peer to answer with its own. A peer
   that does not read, or does not answer, must not keep the connection. *)
let close_timeout = Time_ns.Span.of_int_sec 5

(* [close_timeout] after [from_user] closes, unless the socket is closed by then: a
   timer keeps all that waits for it, here the connection and the functions the
   user gave. *)
let start_deadline ~from_user writer =
  let too_late = Ivar.create () in
  let start () =
    if not (Deferred.is_determined (Writer.close_finished writer))
    then (
      let timer = Clock_ns.Event.run_after close_timeout (Ivar.fill_exn too_late) () in
      upon (Writer.close_finished writer) (Clock_ns.Event.abort_if_possible timer))
  in
  upon (Pipe.closed from_user) start;
  Ivar.read too_late
;;

(* The end, whatever the reason. The user still reads what [to_user] holds, and
   what was written still goes out. *)
let finish t =
  if not (is_over t)
  then (
    t.flush_target := None;
    Ivar.fill_exn t.over ();
    Pipe.close t.to_user;
    Pipe.close_read t.from_user;
    don't_wait_for (Writer.close ~force_close:t.too_late t.sender.writer))
;;

(* The functions given are the user's. When one raises, the connection ends, and
   there is nobody to give the exception to but the monitor. *)
let report t what exn =
  Logs.err ~src:t.sender.src (fun m -> m "%s, closing: %a" what Exn.pp exn);
  Option.iter t.monitor ~f:(fun m -> Monitor.send_exn m exn)
;;

(* {1 Sending} *)

(* How much may wait for the socket before more frames are written, one being
   written whole. It bounds what a peer that does not read costs. *)
let max_unsent = 64 * 1024
let is_congested s = Writer.bytes_to_write s.writer >= max_unsent
let flushed s = Writer.flushed_or_failed_with_result s.writer >>| ignore

let write_frame { src; next_key; writer; _ } (frame : Frame.t) =
  (* A server never masks (RFC 6455, section 5.1), whatever the frame carries:
     one built from a frame the client sent may still hold its masking key. *)
  let mask = Option.map next_key ~f:(fun next_key -> next_key ()) in
  let length = String.length frame.payload in
  let frame = { frame with header = { frame.header with mask; length } } in
  Logs.debug ~src (fun m -> m "-> %a" Frame.pp frame);
  if Option.is_some mask
  then Writer.write_bytes writer (Frame.to_bytes frame)
  else (
    (* As it is, the payload needs no copy other than the writer's. *)
    Writer.write_bytes writer (Header.to_bytes frame.header);
    Writer.write writer frame.payload)
;;

(* Nothing goes out behind a Close frame, whoever sent it (RFC 6455, section
   5.5.1). *)
let send s frame =
  if Writer.is_open s.writer && not s.close_sent
  then (
    s.close_sent <- Frame.is_close frame;
    write_frame s frame)
;;

(* A peer that sends pings and does not read the pongs must not fill the
   memory: while the socket is congested only the last ping is answered, as RFC
   6455 (section 5.5.3) allows. *)
let pong s payload =
  let frame = Frame.String.pong payload in
  match s.late_pong with
  | Some _ -> s.late_pong <- Some frame
  | None when not (is_congested s) -> send s frame
  | None ->
    s.late_pong <- Some frame;
    flushed s
    >>> fun () ->
    Option.iter s.late_pong ~f:(send s);
    s.late_pong <- None
;;

let heartbeat t span =
  let buf = Bytes.create 8 in
  let now_str () =
    Time_ns.(now () |> to_int63_ns_since_epoch)
    |> Int63.to_int64
    |> fun x ->
    Bytes.unsafe_set_int64 buf 0 x;
    Bytes.to_string buf
  in
  (* The next ping waits until this one is out. *)
  let write_ping () =
    send t.sender (Frame.String.ping (now_str ()));
    flushed t.sender
  in
  (* The first call comes at once, and sends nothing. With [~start] instead, [stop]
     would only count from the first ping on, and the timer would keep until then a
     connection that ended before. *)
  let is_first = ref true in
  let tick () =
    if !is_first
    then (
      is_first := false;
      Deferred.unit)
    else write_ping ()
  in
  let stop = Ivar.read t.over in
  Clock_ns.run_at_intervals' ~continue_on_error:false ~stop span tick
;;

let compress deflate (frame : Frame.t) =
  match frame.header.opcode with
  | (Text | Binary) when frame.header.final ->
    Permessage_deflate.compress deflate frame.payload
    |> Frame.with_compressed_payload frame
  | _ -> frame
;;

let send_message t ~to_frame message =
  match to_frame message with
  | frame -> send t.sender frame
  | exception exn ->
    report t "cannot send a message" exn;
    finish t
;;

(* When the user writes a Close frame, that closes [w]. What is behind the frame is
   dropped once it is out, and no sooner: until then the flushes of what came before
   are still to be answered, and [flush_target] is for all of them. *)
let end_with_own_close t =
  Pipe.close t.w;
  flushed t.sender
  >>> fun () ->
  if not (Pipe.is_empty t.from_user) then t.flush_target := None;
  Pipe.close_read t.from_user
;;

(* The messages written together leave in one system call: the writer sends at
   the end of the Async cycle. They are taken one by one all the same, as a pipe
   has a single answer for all the flushes that a read covers. *)
let send_all t ~to_frame =
  let target = t.flush_target in
  let downstream_flushed () =
    match !target with
    | None -> return `Reader_closed
    | Some writer ->
      Writer.flushed_or_failed_with_result writer
      >>| (function
       | Flushed _ -> `Ok
       | Consumer_left | Error | Force_closed -> `Reader_closed)
  in
  let consumer = Pipe.add_consumer t.from_user ~downstream_flushed in
  (t.too_late >>> fun () -> finish t);
  let rec go () =
    match Pipe.read_now t.from_user ~consumer with
    | `Eof -> send t.sender (Option.value t.last_frame ~default:(Frame.String.close ()))
    | `Nothing_available -> wait ()
    | `Ok message ->
      send_message t ~to_frame message;
      Pipe.Consumer.values_sent_downstream consumer;
      if t.sender.close_sent
      then end_with_own_close t
      else if is_congested t.sender
      then flushed t.sender >>> go
      else go ()
  and wait () = Pipe.values_available t.from_user >>> fun (_ : [ `Eof | `Ok ]) -> go () in
  wait ()
;;

(* The peer ended the connection, properly or not. The messages it sent before
   that still count: the user has this long to take them and to answer, and the
   Close frame goes out behind the answers. *)
let last_words = Time_ns.Span.of_int_sec 1

let is_closing_locally t =
  Pipe.is_closed t.to_user || Pipe.is_closed t.from_user || t.sender.close_sent
;;

let end_with t close =
  t.last_frame <- Some close;
  let wait =
    if is_closing_locally t
    then
      (* The user already initiated close; let queued writes finish within
         [close_timeout] rather than truncating them to [last_words]. *)
      Deferred.any_unit [ (Pipe.downstream_flushed t.from_user >>| ignore); t.too_late ]
    else (
      let from_user = t.from_user in
      let answered =
        Pipe.downstream_flushed t.to_user >>= fun _ -> Pipe.downstream_flushed from_user
      in
      Clock_ns.with_timeout last_words answered >>| ignore)
  in
  wait
  >>> fun () ->
  send t.sender close;
  finish t
;;

(* {1 Receiving} *)

(* The time a pong carries back, when it answers one of our {!heartbeat}s. The
   peer may send a pong unasked, with anything in it. *)
let sent_at t payload =
  match String.length payload with
  | 8 ->
    Int63.of_int64 (Stdlib.String.get_int64_ne payload 0)
    |> Option.map ~f:Time_ns.of_int63_ns_since_epoch
    |> Option.filter ~f:(Time_ns.between ~low:t.opened ~high:(Time_ns.now ()))
  | _ -> None
;;

(* The Close frame that answers the peer's: the same, or why it is wrong. *)
let answer_close t ({ Frame.payload; _ } as frame) =
  match Close_frame.of_payload payload with
  | Error Close_frame.Invalid_utf8_reason ->
    Frame.String.closef ~status:InconsistentData "close reason is not valid UTF-8"
  | Error error ->
    Frame.String.closef
      ~status:ProtocolError
      "invalid close frame: %a"
      Close_frame.pp_error
      error
  | Ok close ->
    t.on_close close;
    let src = t.sender.src in
    (match Option.map close.code ~f:Status.of_int with
     | None | Some (NormalClosure | GoingAway) ->
       Logs.debug ~src (fun m ->
         m "Remote endpoint closed connection %a" Close_frame.pp close)
     | Some _ ->
       Logs.err ~src (fun m ->
         m "Remote endpoint closed connection with error %a" Close_frame.pp close));
    frame
;;

(* What to do after a frame from the peer: read on, or end the connection with
   this Close frame. *)
type outcome =
  | Read_on
  | End of Frame.t

let deliver t frame =
  (* Only a frame that reaches the application counts as liveness: see
     {!liveness}. *)
  t.last_recv <- Time_ns.now ();
  Pipe.write_without_pushback_if_open t.to_user (t.of_frame frame);
  Read_on
;;

let on_frame t (frame : Frame.t) =
  Logs.debug ~src:t.sender.src (fun m -> m "<- %a" Frame.pp frame);
  match frame.header.opcode with
  | (Text | Binary | Close | Pong) when is_closing_locally t ->
    (* The user has closed the connection. A message or pong comes too late, and
       a Close frame is only the peer's answer to ours, which goes out if it has
       not yet. *)
    if Frame.is_close frame then End (Frame.String.close ()) else Read_on
  | Text | Binary -> deliver t frame
  | Ping ->
    pong t.sender frame.payload;
    Read_on
  | Pong ->
    t.on_pong (sent_at t frame.payload);
    Read_on
  | Close -> End (answer_close t frame)
  | (Continuation | Ctrl _ | Nonctrl _) as opcode ->
    raise_s [%message "BUG: the decoder let through" (opcode : Opcode.t)]
;;

let has_ended t = is_over t || Option.is_some t.last_frame

let receive t frame =
  if not (has_ended t)
  then (
    match on_frame t frame with
    | Read_on -> ()
    | End close -> end_with t close
    | exception exn ->
      report t "cannot take a frame" exn;
      end_with t (Frame.String.close ~status:(UnsupportedDataType, None) ()))
;;

(* Once the connection has ended what still comes in is dropped: the reader goes
   on, so that the socket is closed by the writer, after the Close frame, and
   not under it. *)
let handle_chunk t decoder =
  let f = receive t in
  let stop () = has_ended t in
  (* The chunk ends at [stop_pos], and is decoded up to [pos]. *)
  let rec go buf ~start ~pos ~stop_pos =
    if has_ended t
    then (
      Decoder.clear decoder;
      return `Continue)
    else (
      match
        Scheduler.within_context t.context (fun () ->
          Decoder.feed ~stop decoder buf ~pos ~len:(stop_pos - pos) ~f)
      with
      | Error () ->
        (* The exception is with the monitor of [context]. *)
        Decoder.clear decoder;
        finish t;
        return `Continue
      | Ok (Ok _) when has_ended t ->
        Decoder.clear decoder;
        return `Continue
      | Ok (Ok progress) ->
        Pipe.pushback t.to_user
        >>= fun () ->
        (match progress with
         | `Continue -> return `Continue
         | `Consumed (n, need) -> return (`Consumed (pos - start + n, need))
         | `Paused n -> go buf ~start ~pos:(pos + n) ~stop_pos)
      | Ok (Error { status; reason }) ->
        if not (has_ended t)
        then (
          Logs.err ~src:t.sender.src (fun m ->
            m "closing on a protocol violation: %s" reason);
          end_with t (Frame.String.closef ~status "%s" reason));
        return `Continue)
  in
  fun buf ~pos ~len -> go buf ~start:pos ~pos ~stop_pos:(pos + len)
;;

let receive_all t decoder r =
  let handle_chunk = handle_chunk t decoder in
  let read () =
    Async_uri.Chunk_reader.read_one_chunk_at_a_time r ~handle_chunk |> Deferred.ignore_m
  in
  (* [handle_chunk] does not raise, but the read itself does when the socket
     fails (a reset, an aborted connection), where a hang-up is a plain end of
     file. Either ends the connection. *)
  Monitor.try_with ~rest:`Log read
  >>> fun result ->
  Result.iter_error result ~f:(fun exn ->
    Logs.debug ~src:t.sender.src (fun m -> m "read failed: %a" Exn.pp exn);
    if not (has_ended t) then Option.iter t.monitor ~f:(fun m -> Monitor.send_exn m exn));
  if not (has_ended t) then finish t
;;

(* Declare a connection dead when the peer's *application* has sent nothing for
   [span].

   A write proves nothing about the peer: it succeeds into the kernel's send
   buffer whether or not anyone is still listening, and the failure only
   surfaces when TCP gives up retransmitting -- [tcp_retries2], a quarter of an
   hour on a default Linux. That is what a machine resuming from suspend
   produces: sockets still ESTABLISHED, data piling up unacknowledged, and a
   feed that reads as subscribed while delivering nothing.

   So the clock runs on what arrives -- but only on what arrives *for the
   application*, which is Text and Binary. A native pong does not count, and
   that is the whole point of the distinction: RFC 6455 ping/pong is answered
   by the peer's websocket library, below and independently of whatever is
   producing market data, so a pong says the library is alive and says nothing
   about the feed behind it. A venue whose publisher has wedged while its
   library keeps pouring out pongs is exactly the connection this exists to
   catch, and counting pongs would make it invisible.

   What that costs is that native pings can no longer keep a quiet connection
   off the deadline. The evidence has to be application traffic: the venue's
   data, or its answer to the venue's own application-level ping, which is an
   ordinary Text frame and counts like any other. Every venue that defines such
   a ping wants it used, and this is why. *)
let liveness t span =
  (* Check several times per deadline: on a period equal to [span] a
     connection can go up to twice the deadline before anyone looks. The floor
     only keeps the timer off a hot loop -- real deadlines are seconds, so it
     does not bind in production. *)
  let period = Time_ns.Span.(max (span / 4.) (of_int_ms 100)) in
  Clock_ns.every ~stop:(Ivar.read t.over) period (fun () ->
    let elapsed = Time_ns.diff (Time_ns.now ()) t.last_recv in
    if Time_ns.Span.( > ) elapsed span && not (has_ended t)
    then (
      Logs.err ~src:t.sender.src (fun m ->
        m
          "no frame received for %a, declaring the connection dead"
          Time_ns.Span.pp
          elapsed);
      finish t))
;;

(* {1 Both} *)

(* The socket's writer is what tells that the connection was lost. *)
let watch_writer t =
  let w = t.sender.writer in
  Deferred.any_unit
    [ Writer.close_started w
    ; Writer.stopped_permanently w
    ; (Monitor.detach_and_get_next_error (Writer.monitor w)
       >>| fun exn -> Option.iter t.monitor ~f:(fun m -> Monitor.send_exn m exn))
    ]
  >>> fun () -> finish t
;;

(* The reader is closed behind the writer, never before it. They may share the
   socket, and a peer that ended its side right behind its Close frame may still
   read ours: closing the socket would lose what is left to write. They may also
   not share it, and then nothing else ends a read from a silent peer. *)
let close_reader_last t reader =
  Writer.close_finished t.sender.writer
  >>> fun () -> don't_wait_for (Async_uri.Chunk_reader.close reader)
;;

(* Closing either pipe closes the connection, and the connection ending, for
   whatever reason, closes both. *)
let link_pipes t ~r ~w =
  upon (Pipe.closed r) (fun () -> Pipe.close w);
  (* When it is the user who closes, what [r] still holds is not wanted. When it
     is the connection that ended, it is. *)
  upon (Pipe.closed w) (fun () -> if not (is_over t) then Pipe.close_read r)
;;

let check_options ?max_message_size ?hb ?max_idle () =
  let check option ~is_valid why =
    if not (Option.for_all option ~f:is_valid) then invalid_arg ("Fastws_async: " ^ why)
  in
  let is_positive span = Time_ns.Span.( > ) span Time_ns.Span.zero in
  check max_message_size ~is_valid:(Int.( <= ) 0) "max_message_size must be non-negative";
  check hb ~is_valid:is_positive "hb must be positive";
  check max_idle ~is_valid:is_positive "max_idle must be positive"
;;

let create
      ~src
      ?monitor
      ?(on_pong = Fn.ignore)
      ?(on_close = Fn.ignore)
      ?hb
      ?max_idle
      ?deflate
      ~max_message_size
      ~role
      ~of_frame
      ~to_frame
      reader
      writer
  =
  check_options ~max_message_size ?hb ?max_idle ();
  let r, to_user = Pipe.create () in
  let from_user, w = Pipe.create () in
  let next_key =
    match role with
    | `Client -> Some (masking_keys ())
    | `Server -> None
  in
  let now = Time_ns.now () in
  let t =
    { sender = { src; next_key; writer; close_sent = false; late_pong = None }
    ; monitor
    ; on_pong
    ; on_close
    ; opened = now
    ; last_recv = now
    ; last_frame = None
    ; over = Ivar.create ()
    ; of_frame
    ; to_user
    ; from_user
    ; w
    ; flush_target = ref (Some writer)
    ; too_late = start_deadline ~from_user writer
    ; context = Scheduler.current_execution_context ()
    }
  in
  let to_frame =
    match deflate with
    | None -> to_frame
    | Some deflate -> fun message -> compress deflate (to_frame message)
  in
  let decoder = Decoder.create ?deflate ~max_message_size role in
  Option.iter hb ~f:(heartbeat t);
  Option.iter max_idle ~f:(liveness t);
  watch_writer t;
  close_reader_last t reader;
  link_pipes t ~r ~w;
  send_all t ~to_frame;
  (* The functions given may be about the connection. By the next cycle the caller
     has it, short of a program too busy to finish this one: waiting for that too
     could take as long as it is busy. *)
  upon (Scheduler.yield ()) (fun () ->
    if not (has_ended t) then receive_all t decoder reader);
  (* Neither side uses them once the connection is over. *)
  upon (Ivar.read t.over) (fun () ->
    Decoder.clear decoder;
    Option.iter deflate ~f:Permessage_deflate.close);
  r, w
;;
