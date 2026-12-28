open Core
open Async
module Time_ns = Time_ns_unix
open Fastws

let empty_bytes = Bytes.create 0
let empty_bigstring = Bigstring.create 0
let d_continue = Deferred.return `Continue

(* 64 masking keys per getentropy syscall. *)
let key_pool_size = 256

let[@inline] is_debug src =
  match Logs.Src.level src with
  | Some Logs.Debug -> true
  | _ -> false
;;

let[@inline] header_size ~masked ~length =
  let base = if length < 126 then 2 else if length < 65536 then 4 else 10 in
  if masked then base + 4 else base
;;

(* The sending side: the socket's writer, reusable masking key pool, and mutable
   single-pass write context so frames are blitted and masked directly into the
   writer's off-heap Bigstring without allocating a frame-sized OCaml string. *)
type sender =
  { src : Logs.src
  ; key_pool : Bytes.t option (** 256-byte pool of masking keys, for a client. *)
  ; mutable key_pos : int
  ; mutable deflate : Permessage_deflate.t option
  ; writer : Writer.t
  ; mutable close_sent : bool
  ; mutable late_pong : Frame.t option
    (** The answer to the last ping, held back while the peer is not reading. *)
  ; w_hdr_buf : Bigstring.t
    (** 14-byte scratch when a frame splits across writer buffers *)
  ; mutable w_opcode : Opcode.t
  ; mutable w_rsv : int
  ; mutable w_final : bool
  ; mutable w_key_pos : int
  ; mutable w_hdr_len : int
  ; mutable w_payload_pos : int
  ; mutable w_payload_len : int
  ; mutable w_string : string
  ; mutable w_bytes : Bytes.t
  ; mutable w_bigstring : Bigstring.t
  }

let create_sender ~src ~role ~deflate writer =
  let key_pool =
    match role with
    | `Client -> Some (Bytes.create key_pool_size)
    | `Server -> None
  in
  { src
  ; key_pool
  ; key_pos = key_pool_size
  ; deflate
  ; writer
  ; close_sent = false
  ; late_pong = None
  ; w_hdr_buf = Bigstring.create 14
  ; w_opcode = Opcode.Text
  ; w_rsv = 0
  ; w_final = true
  ; w_key_pos = 0
  ; w_hdr_len = 0
  ; w_payload_pos = 0
  ; w_payload_len = 0
  ; w_string = ""
  ; w_bytes = empty_bytes
  ; w_bigstring = empty_bigstring
  }
;;

let close_sender s =
  s.close_sent <- true;
  s.late_pong <- None;
  s.w_string <- "";
  s.w_bytes <- empty_bytes;
  s.w_bigstring <- empty_bigstring;
  match s.deflate with
  | None -> ()
  | Some d ->
    s.deflate <- None;
    Permessage_deflate.close d
;;

(* {1 Sending} *)

(* How much may wait for the socket before more frames are written, one being
   written whole. It bounds what a peer that does not read costs. *)
let max_unsent = 64 * 1024
let[@inline] is_congested s = Writer.bytes_to_write s.writer >= max_unsent
let flushed s = Writer.flushed_or_failed_with_result s.writer >>| ignore

let[@inline] next_key_pos s pool =
  let p = s.key_pos in
  if p >= key_pool_size
  then (
    Crypto.fill pool ~pos:0 ~len:key_pool_size;
    s.key_pos <- 4;
    0)
  else (
    s.key_pos <- p + 4;
    p)
;;

let write_total_len s = s.w_hdr_len + s.w_payload_len

let[@inline] blit_frame_header s dst ~pos =
  match s.key_pool with
  | None ->
    ignore
      (Header.blit_unmasked_bigstring
         dst
         ~pos
         ~final:s.w_final
         ~rsv:s.w_rsv
         ~opcode:s.w_opcode
         ~length:s.w_payload_len
       : int)
  | Some pool ->
    ignore
      (Header.blit_masked_bigstring
         dst
         ~pos
         ~final:s.w_final
         ~rsv:s.w_rsv
         ~opcode:s.w_opcode
         ~length:s.w_payload_len
         ~key:pool
         ~key_pos:s.w_key_pos
       : int)
;;

(* Specialize the blit at the three Writer callbacks without an indirect
   function call per slice. *)
type payload_kind =
  | String_payload
  | Bytes_payload
  | Bigstring_payload

let[@inline always] blit_payload kind s ~offset ~dst ~dst_pos ~len =
  let src_pos = s.w_payload_pos + offset in
  match kind, s.key_pool with
  | String_payload, None ->
    Bigstringaf.blit_from_string s.w_string ~src_off:src_pos dst ~dst_off:dst_pos ~len
  | Bytes_payload, None ->
    Bigstringaf.blit_from_bytes s.w_bytes ~src_off:src_pos dst ~dst_off:dst_pos ~len
  | Bigstring_payload, None ->
    Bigstringaf.blit s.w_bigstring ~src_off:src_pos dst ~dst_off:dst_pos ~len
  | String_payload, Some pool ->
    Mask.blit_string_to_bigstring_from_bytes_key
      ~key:pool
      ~key_pos:s.w_key_pos
      ~offset
      ~src:s.w_string
      ~src_pos
      ~dst
      ~dst_pos
      ~len
  | Bytes_payload, Some pool ->
    Mask.blit_bytes_to_bigstring_from_bytes_key
      ~key:pool
      ~key_pos:s.w_key_pos
      ~offset
      ~src:s.w_bytes
      ~src_pos
      ~dst
      ~dst_pos
      ~len
  | Bigstring_payload, Some pool ->
    Mask.blit_bigstring_to_bigstring_from_bytes_key
      ~key:pool
      ~key_pos:s.w_key_pos
      ~offset
      ~src:s.w_bigstring
      ~src_pos
      ~dst
      ~dst_pos
      ~len
;;

(* Blit a slice [src_pos .. src_pos + len) of the virtual frame [header ++ payload].
   When the frame fits in the writer's current buffer (the common case), writes
   the whole frame in one pass with zero extra copies. When it straddles a buffer
   boundary, [Writer] can use the available space before reserving the rest.
   A large remainder may still need a dedicated Bigstring. *)
let[@inline always] blit_frame_slice kind s ~src_pos ~dst ~dst_pos ~len =
  let hdr_len = s.w_hdr_len in
  if src_pos = 0 && len >= hdr_len
  then (
    blit_frame_header s dst ~pos:dst_pos;
    if len > hdr_len
    then
      blit_payload kind s ~offset:0 ~dst ~dst_pos:(dst_pos + hdr_len) ~len:(len - hdr_len))
  else if src_pos >= hdr_len
  then blit_payload kind s ~offset:(src_pos - hdr_len) ~dst ~dst_pos ~len
  else if len > 0
  then (
    blit_frame_header s s.w_hdr_buf ~pos:0;
    let h_take = Int.min len (hdr_len - src_pos) in
    Bigstring.blit ~src:s.w_hdr_buf ~src_pos ~dst ~dst_pos ~len:h_take;
    let rem = len - h_take in
    if rem > 0
    then blit_payload kind s ~offset:0 ~dst ~dst_pos:(dst_pos + h_take) ~len:rem)
;;

let blit_frame_string ~src:s ~src_pos ~dst ~dst_pos ~len =
  blit_frame_slice String_payload s ~src_pos ~dst ~dst_pos ~len
;;

let blit_frame_bytes ~src:s ~src_pos ~dst ~dst_pos ~len =
  blit_frame_slice Bytes_payload s ~src_pos ~dst ~dst_pos ~len
;;

let blit_frame_bigstring ~src:s ~src_pos ~dst ~dst_pos ~len =
  blit_frame_slice Bigstring_payload s ~src_pos ~dst ~dst_pos ~len
;;

let[@inline] prepare_header s ~final ~rsv ~opcode ~len =
  let masked =
    match s.key_pool with
    | None -> false
    | Some pool ->
      s.w_key_pos <- next_key_pos s pool;
      true
  in
  s.w_final <- final;
  s.w_rsv <- rsv;
  s.w_opcode <- opcode;
  s.w_hdr_len <- header_size ~masked ~length:len;
  s.w_payload_len <- len
;;

let write_raw_string s ~final ~rsv ~opcode payload ~pos ~len =
  prepare_header s ~final ~rsv ~opcode ~len;
  s.w_payload_pos <- pos;
  s.w_string <- payload;
  match
    Writer.write_gen
      s.writer
      s
      ~blit_to_bigstring:blit_frame_string
      ~length:write_total_len
  with
  | () -> s.w_string <- ""
  | exception exn ->
    s.w_string <- "";
    raise exn
;;

let write_raw_bytes s ~final ~rsv ~opcode payload ~pos ~len =
  prepare_header s ~final ~rsv ~opcode ~len;
  s.w_payload_pos <- pos;
  s.w_bytes <- payload;
  match
    Writer.write_gen
      s.writer
      s
      ~blit_to_bigstring:blit_frame_bytes
      ~length:write_total_len
  with
  | () -> s.w_bytes <- empty_bytes
  | exception exn ->
    s.w_bytes <- empty_bytes;
    raise exn
;;

let write_raw_bigstring s ~final ~rsv ~opcode payload ~pos ~len =
  prepare_header s ~final ~rsv ~opcode ~len;
  s.w_payload_pos <- pos;
  s.w_bigstring <- payload;
  match
    Writer.write_gen
      s.writer
      s
      ~blit_to_bigstring:blit_frame_bigstring
      ~length:write_total_len
  with
  | () -> s.w_bigstring <- empty_bigstring
  | exception exn ->
    s.w_bigstring <- empty_bigstring;
    raise exn
;;

let log_outgoing_frame s ~final ~rsv ~opcode ~payload =
  if is_debug s.src
  then (
    let length = String.length payload in
    let mask = if Option.is_some s.key_pool then Some "****" else None in
    let frame =
      { Frame.header = { opcode; rsv; final; length; mask }; payload }
    in
    Logs.debug ~src:s.src (fun m -> m "-> %a" Frame.pp frame))
;;

(* Nothing goes out behind a Close frame, whoever sent it (RFC 6455, section
   5.5.1). A server never masks (section 5.1), whatever the frame carries. *)
let send s (frame : Frame.t) =
  if Writer.is_open s.writer && not s.close_sent
  then (
    let { Header.opcode; rsv; final; _ } = frame.header in
    s.close_sent <- Opcode.equal opcode Opcode.Close;
    match s.deflate, opcode with
    | Some deflate, (Opcode.Text | Opcode.Binary) when final ->
      let payload = frame.payload in
      let buf, len =
        Permessage_deflate.compress_slice_into
          deflate
          payload
          ~pos:0
          ~len:(String.length payload)
      in
      if is_debug s.src
      then
        log_outgoing_frame
          s
          ~final:true
          ~rsv:Header.rsv1
          ~opcode
          ~payload:(Bigstring.To_string.sub buf ~pos:0 ~len);
      write_raw_bigstring s ~final:true ~rsv:Header.rsv1 ~opcode buf ~pos:0 ~len;
      Permessage_deflate.trim deflate
    | _ ->
      let payload = frame.payload in
      if is_debug s.src then log_outgoing_frame s ~final ~rsv ~opcode ~payload;
      write_raw_string s ~final ~rsv ~opcode payload ~pos:0 ~len:(String.length payload))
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

let start_heartbeat ~sender ~stop span =
  let buf = Bytes.create 8 in
  let write_ping () =
    let now_i64 = Time_ns.(now () |> to_int63_ns_since_epoch) |> Int63.to_int64 in
    Bytes.unsafe_set_int64 buf 0 now_i64;
    if Writer.is_open sender.writer && not sender.close_sent
    then (
      if is_debug sender.src
      then
        log_outgoing_frame
          sender
          ~final:true
          ~rsv:0
          ~opcode:Opcode.Ping
          ~payload:(Bytes.to_string buf);
      write_raw_bytes sender ~final:true ~rsv:0 ~opcode:Opcode.Ping buf ~pos:0 ~len:8);
    flushed sender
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
  Clock_ns.run_at_intervals' ~continue_on_error:false ~stop span tick
;;

(* How long a connection lasts once the user has closed it: to send what is still
   queued, the Close frame last, and for the peer to answer with its own. A peer
   that does not read, or does not answer, must not keep the connection. *)
let close_timeout = Time_ns.Span.of_int_sec 5

(* The time a pong carries back, when it answers one of our {!start_heartbeat}s.
   The peer may send a pong unasked, with anything in it. *)
let sent_at ~opened payload =
  match String.length payload with
  | 8 ->
    Int63.of_int64 (Stdlib.String.get_int64_ne payload 0)
    |> Option.map ~f:Time_ns.of_int63_ns_since_epoch
    |> Option.filter ~f:(Time_ns.between ~low:opened ~high:(Time_ns.now ()))
  | _ -> None
;;

(* The Close frame that answers the peer's: the same, or why it is wrong. *)
let answer_close ~src ~on_close ({ Frame.payload; _ } as frame) =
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
    on_close close;
    (match Option.map close.code ~f:Status.of_int with
     | None | Some (NormalClosure | GoingAway) ->
       if is_debug src
       then
         Logs.debug ~src (fun m ->
           m "Remote endpoint closed connection %a" Close_frame.pp close)
     | Some _ ->
       Logs.err ~src (fun m ->
         m "Remote endpoint closed connection with error %a" Close_frame.pp close));
    frame
;;

let report_exn ~src ~monitor what exn =
  Logs.err ~src (fun m -> m "%s, closing: %a" what Exn.pp exn);
  Option.iter monitor ~f:(fun m -> Monitor.send_exn m exn)
;;

(* The socket's writer is what tells that the connection was lost. *)
let watch_writer ~writer ~monitor ~on_dead =
  Deferred.any_unit
    [ Writer.close_started writer
    ; Writer.stopped_permanently writer
    ; (Monitor.detach_and_get_next_error (Writer.monitor writer)
       >>| fun exn -> Option.iter monitor ~f:(fun m -> Monitor.send_exn m exn))
    ]
  >>> on_dead
;;

(* The reader is closed behind the writer, never before it. They may share the
   socket, and a peer that ended its side right behind its Close frame may still
   read ours: closing the socket would lose what is left to write. They may also
   not share it, and then nothing else ends a read from a silent peer. *)
let close_reader_last ~writer reader =
  Writer.close_finished writer
  >>> fun () -> don't_wait_for (Async_uri.Chunk_reader.close reader)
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
let start_liveness ~src ~stop ~get_last_recv ~has_ended ~on_dead span =
  (* Check several times per deadline: on a period equal to [span] a
     connection can go up to twice the deadline before anyone looks. The floor
     only keeps the timer off a hot loop -- real deadlines are seconds, so it
     does not bind in production. *)
  let period = Time_ns.Span.(max (span / 4.) (of_int_ms 100)) in
  Clock_ns.every ~stop period (fun () ->
    let elapsed = Time_ns.diff (Time_ns.now ()) (get_last_recv ()) in
    if Time_ns.Span.( > ) elapsed span && not (has_ended ())
    then (
      Logs.err ~src (fun m ->
        m
          "no frame received for %a, declaring the connection dead"
          Time_ns.Span.pp
          elapsed);
      on_dead ()))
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

(* {1 Pipe connection} *)

type ('r, 'w) t =
  { sender : sender
  ; decoder : Decoder.t
  ; monitor : Monitor.t option
  ; on_pong : Time_ns.t option -> unit
  ; on_close : Close_frame.t -> unit
  ; opened : Time_ns.t
  ; track_idle : bool
  ; mutable chunk_saw_data : bool
  ; mutable last_recv : Time_ns.t
    (** When the peer's application last sent something, a text or a binary
        message. What {!start_liveness} watches. *)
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
    close_sender t.sender;
    Decoder.clear t.decoder;
    Pipe.close t.to_user;
    Pipe.close_read t.from_user;
    don't_wait_for (Writer.close ~force_close:t.too_late t.sender.writer))
;;

let send_message t ~to_frame message =
  match send t.sender (to_frame message) with
  | () -> ()
  | exception exn ->
    report_exn ~src:t.sender.src ~monitor:t.monitor "cannot send a message" exn;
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

(* What to do after a frame from the peer: read on, or end the connection with
   this Close frame. *)
type outcome =
  | Read_on
  | End of Frame.t

let deliver t frame =
  (* Only a frame that reaches the application counts as liveness. *)
  if t.track_idle then t.chunk_saw_data <- true;
  Pipe.write_without_pushback_if_open t.to_user (t.of_frame frame);
  Read_on
;;

let on_frame t (frame : Frame.t) =
  if is_debug t.sender.src
  then Logs.debug ~src:t.sender.src (fun m -> m "<- %a" Frame.pp frame);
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
    t.on_pong (sent_at ~opened:t.opened frame.payload);
    Read_on
  | Close -> End (answer_close ~src:t.sender.src ~on_close:t.on_close frame)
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
      report_exn ~src:t.sender.src ~monitor:t.monitor "cannot take a frame" exn;
      end_with t (Frame.String.close ~status:(UnsupportedDataType, None) ()))
;;

(* Once the connection has ended what still comes in is dropped: the reader goes
   on, so that the socket is closed by the writer, after the Close frame, and
   not under it. *)
let handle_chunk t =
  let decoder = t.decoder in
  let f = receive t in
  let stop () = has_ended t in
  (* The chunk ends at [stop_pos], and is decoded up to [pos]. *)
  let rec go buf ~start ~pos ~stop_pos =
    if has_ended t
    then (
      Decoder.clear decoder;
      d_continue)
    else (
      let res =
        Scheduler.within_context t.context (fun () ->
          Decoder.feed ~stop decoder buf ~pos ~len:(stop_pos - pos) ~f)
      in
      if t.chunk_saw_data
      then (
        t.chunk_saw_data <- false;
        t.last_recv <- Time_ns.now ());
      match res with
      | Error () ->
        (* The exception is with the monitor of [context]. *)
        Decoder.clear decoder;
        finish t;
        d_continue
      | Ok (Ok _) when has_ended t ->
        Decoder.clear decoder;
        d_continue
      | Ok (Ok progress) ->
        let pb = Pipe.pushback t.to_user in
        if Deferred.is_determined pb
        then (
          match progress with
          | `Continue -> d_continue
          | `Consumed (n, need) -> return (`Consumed (pos - start + n, need))
          | `Paused n -> Scheduler.yield () >>= fun () -> go buf ~start ~pos:(pos + n) ~stop_pos)
        else
          pb
          >>= fun () ->
          (match progress with
           | `Continue -> d_continue
           | `Consumed (n, need) -> return (`Consumed (pos - start + n, need))
           | `Paused n -> go buf ~start ~pos:(pos + n) ~stop_pos)
      | Ok (Error { status; reason }) ->
        if not (has_ended t)
        then (
          Logs.err ~src:t.sender.src (fun m ->
            m "closing on a protocol violation: %s" reason);
          end_with t (Frame.String.closef ~status "%s" reason));
        d_continue)
  in
  fun buf ~pos ~len -> go buf ~start:pos ~pos ~stop_pos:(pos + len)
;;

let receive_all t r =
  let handle_chunk = handle_chunk t in
  let read () =
    Async_uri.Chunk_reader.read_one_chunk_at_a_time r ~handle_chunk |> Deferred.ignore_m
  in
  (* [handle_chunk] does not raise, but the read itself does when the socket
     fails (a reset, an aborted connection), where a hang-up is a plain end of
     file. Either ends the connection. *)
  Monitor.try_with ~rest:`Log read
  >>> fun result ->
  Result.iter_error result ~f:(fun exn ->
    if is_debug t.sender.src
    then Logs.debug ~src:t.sender.src (fun m -> m "read failed: %a" Exn.pp exn);
    if not (has_ended t) then Option.iter t.monitor ~f:(fun m -> Monitor.send_exn m exn));
  if not (has_ended t) then finish t
;;

(* Closing either pipe closes the connection, and the connection ending, for
   whatever reason, closes both. *)
let link_pipes t ~r ~w =
  upon (Pipe.closed r) (fun () -> Pipe.close w);
  (* When it is the user who closes, what [r] still holds is not wanted. When it
     is the connection that ended, it is. *)
  upon (Pipe.closed w) (fun () -> if not (is_over t) then Pipe.close_read r)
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
  let now = Time_ns.now () in
  let decoder = Decoder.create ?deflate ~max_message_size role in
  let sender = create_sender ~src ~role ~deflate writer in
  let t =
    { sender
    ; decoder
    ; monitor
    ; on_pong
    ; on_close
    ; opened = now
    ; track_idle = Option.is_some max_idle
    ; chunk_saw_data = false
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
  let stop = Ivar.read t.over in
  Option.iter hb ~f:(start_heartbeat ~sender:t.sender ~stop);
  Option.iter
    max_idle
    ~f:
      (start_liveness
         ~src
         ~stop
         ~get_last_recv:(fun () -> t.last_recv)
         ~has_ended:(fun () -> has_ended t)
         ~on_dead:(fun () -> finish t));
  watch_writer ~writer ~monitor ~on_dead:(fun () -> finish t);
  close_reader_last ~writer reader;
  link_pipes t ~r ~w;
  send_all t ~to_frame;
  (* The functions given may be about the connection. By the next cycle the caller
     has it, short of a program too busy to finish this one: waiting for that too
     could take as long as it is busy. *)
  upon (Scheduler.yield ()) (fun () -> if not (has_ended t) then receive_all t reader);
  r, w
;;

let send_frame = send

(* {1 Direct zero-copy connection} *)

module Direct = struct
  type kind =
    | Text
    | Binary

  let[@inline] opcode_of_kind = function
    | Text -> Opcode.Text
    | Binary -> Opcode.Binary
  ;;

  let[@inline] kind_of_opcode = function
    | Opcode.Text -> Text
    | _ -> Binary
  ;;

  type t =
    { sender : sender
    ; decoder : Decoder.t
    ; reader : Async_uri.Chunk_reader.t
    ; monitor : Monitor.t option
    ; on_pong : Time_ns.t option -> unit
    ; on_close : Close_frame.t -> unit
    ; opened : Time_ns.t
    ; track_idle : bool
    ; mutable chunk_saw_data : bool
    ; mutable last_recv : Time_ns.t
    ; mutable last_frame : Frame.t option
    ; mutable closing_locally : bool
    ; mutable running : bool
    ; mutable deadline_started : bool
    ; replies : Pending_replies.t
    ; too_late : unit Ivar.t
    ; over : unit Ivar.t
    ; context : Execution_context.t
    }

  let[@inline] is_over d = Ivar.is_full d.over
  let[@inline] has_ended d = is_over d || Option.is_some d.last_frame
  let is_closed d = is_over d || d.closing_locally
  let closed d = Ivar.read d.over
  let is_congested d = is_congested d.sender
  let flushed d = flushed d.sender

  let rec start_close_deadline d =
    if not d.deadline_started
    then (
      d.deadline_started <- true;
      let writer = d.sender.writer in
      if not (Deferred.is_determined (Writer.close_finished writer))
      then (
        let timer =
          Clock_ns.Event.run_after
            close_timeout
            (fun () ->
              Ivar.fill_if_empty d.too_late ();
              finish d)
            ()
        in
        upon (Writer.close_finished writer) (Clock_ns.Event.abort_if_possible timer)))

  and finish d =
    if not (is_over d)
    then (
      start_close_deadline d;
      Ivar.fill_exn d.over ();
      close_sender d.sender;
      Decoder.clear d.decoder;
      don't_wait_for (Writer.close ~force_close:(Ivar.read d.too_late) d.sender.writer))
  ;;

  let end_with d close =
    if not (has_ended d)
    then (
      d.last_frame <- Some close;
      send_frame d.sender close;
      finish d)
  ;;

  let send_sub d kind payload ~pos ~len =
    if pos < 0 || len < 0 || len > String.length payload - pos
    then invalid_arg "Fastws_async.Direct.send_sub";
    let s = d.sender in
    if Writer.is_open s.writer && not s.close_sent
    then (
      let opcode = opcode_of_kind kind in
      match s.deflate with
      | Some deflate ->
        let buf, clen = Permessage_deflate.compress_slice_into deflate payload ~pos ~len in
        if is_debug s.src
        then
          log_outgoing_frame
            s
            ~final:true
            ~rsv:Header.rsv1
            ~opcode
            ~payload:(Bigstring.To_string.sub buf ~pos:0 ~len:clen);
        write_raw_bigstring s ~final:true ~rsv:Header.rsv1 ~opcode buf ~pos:0 ~len:clen;
        Permessage_deflate.trim deflate
      | None ->
        if is_debug s.src
        then
          log_outgoing_frame
            s
            ~final:true
            ~rsv:0
            ~opcode
            ~payload:(String.sub payload ~pos ~len);
        write_raw_string s ~final:true ~rsv:0 ~opcode payload ~pos ~len)
  ;;

  let send d kind payload = send_sub d kind payload ~pos:0 ~len:(String.length payload)

  let send_bytes d kind payload ~pos ~len =
    if pos < 0 || len < 0 || len > Bytes.length payload - pos
    then invalid_arg "Fastws_async.Direct.send_bytes";
    let s = d.sender in
    if Writer.is_open s.writer && not s.close_sent
    then (
      let opcode = opcode_of_kind kind in
      match s.deflate with
      | Some deflate ->
        let buf, clen = Permessage_deflate.compress_bytes_into deflate payload ~pos ~len in
        if is_debug s.src
        then
          log_outgoing_frame
            s
            ~final:true
            ~rsv:Header.rsv1
            ~opcode
            ~payload:(Bigstring.To_string.sub buf ~pos:0 ~len:clen);
        write_raw_bigstring s ~final:true ~rsv:Header.rsv1 ~opcode buf ~pos:0 ~len:clen;
        Permessage_deflate.trim deflate
      | None ->
        if is_debug s.src
        then
          log_outgoing_frame
            s
            ~final:true
            ~rsv:0
            ~opcode
            ~payload:(Bytes.To_string.sub payload ~pos ~len);
        write_raw_bytes s ~final:true ~rsv:0 ~opcode payload ~pos ~len)
  ;;

  let send_bigstring d kind payload ~pos ~len =
    if pos < 0 || len < 0 || len > Bigstring.length payload - pos
    then invalid_arg "Fastws_async.Direct.send_bigstring";
    let s = d.sender in
    if Writer.is_open s.writer && not s.close_sent
    then (
      let opcode = opcode_of_kind kind in
      match s.deflate with
      | Some deflate ->
        let buf, clen =
          Permessage_deflate.compress_bigstring_into deflate payload ~pos ~len
        in
        if is_debug s.src
        then
          log_outgoing_frame
            s
            ~final:true
            ~rsv:Header.rsv1
            ~opcode
            ~payload:(Bigstring.To_string.sub buf ~pos:0 ~len:clen);
        write_raw_bigstring s ~final:true ~rsv:Header.rsv1 ~opcode buf ~pos:0 ~len:clen;
        Permessage_deflate.trim deflate
      | None ->
        if is_debug s.src
        then
          log_outgoing_frame
            s
            ~final:true
            ~rsv:0
            ~opcode
            ~payload:(Bigstring.To_string.sub payload ~pos ~len);
        write_raw_bigstring s ~final:true ~rsv:0 ~opcode payload ~pos ~len)
  ;;

  let send_ping d ?(payload = "") () =
    let len = String.length payload in
    if len > 125
    then invalid_arg "Fastws_async.Direct.send_ping: payload exceeds 125 bytes";
    let s = d.sender in
    if Writer.is_open s.writer && not s.close_sent
    then (
      if is_debug s.src
      then log_outgoing_frame s ~final:true ~rsv:0 ~opcode:Opcode.Ping ~payload;
      write_raw_string s ~final:true ~rsv:0 ~opcode:Opcode.Ping payload ~pos:0 ~len)
  ;;

  let send_close_frame d close_frame =
    if not (is_over d || d.closing_locally)
    then (
      d.closing_locally <- true;
      start_close_deadline d;
      send_frame d.sender close_frame;
      if not d.running then finish d)
  ;;

  let send_close d ?status ?reason () =
    let close_frame =
      match status, reason with
      | None, None -> Frame.String.close ()
      | Some status, reason -> Frame.String.close ~status:(status, reason) ()
      | None, Some reason -> Frame.String.close ~status:(NormalClosure, Some reason) ()
    in
    send_close_frame d close_frame
  ;;

  let close d = send_close_frame d (Frame.String.close ())

  let on_control d (frame : Frame.t) =
    if not (has_ended d)
    then (
      if is_debug d.sender.src
      then Logs.debug ~src:d.sender.src (fun m -> m "<- %a" Frame.pp frame);
      match frame.header.opcode with
      | (Close | Pong) when d.closing_locally ->
        if Frame.is_close frame then end_with d (Frame.String.close ())
      | Ping -> pong d.sender frame.payload
      | Pong ->
        (match d.on_pong (sent_at ~opened:d.opened frame.payload) with
         | () -> ()
         | exception exn ->
           report_exn ~src:d.sender.src ~monitor:d.monitor "cannot take a frame" exn;
           end_with d (Frame.String.close ~status:(UnsupportedDataType, None) ()))
      | Close ->
        (match answer_close ~src:d.sender.src ~on_close:d.on_close frame with
         | close -> end_with d close
         | exception exn ->
           report_exn ~src:d.sender.src ~monitor:d.monitor "cannot take a frame" exn;
           end_with d (Frame.String.close ~status:(UnsupportedDataType, None) ()))
      | opcode -> raise_s [%message "BUG: the decoder let through" (opcode : Opcode.t)])
  ;;

  let run d ~on_message =
    if d.running then invalid_arg "Fastws_async.Direct.run: already running";
    d.running <- true;
    if has_ended d
    then Ivar.read d.over
    else (
      let decoder = d.decoder in
      let stop () = has_ended d in
      let on_ctrl = on_control d in
      let on_msg opcode buf ~pos ~len =
        if (not d.closing_locally) && not (has_ended d)
        then (
          if d.track_idle then d.chunk_saw_data <- true;
          if is_debug d.sender.src
          then
            Logs.debug ~src:d.sender.src (fun m ->
              m
                "<- %a"
                Frame.pp
                { Frame.header = { opcode; rsv = 0; final = true; length = len; mask = None }
                ; payload = Bigstring.To_string.sub buf ~pos ~len
                });
          match on_message (kind_of_opcode opcode) buf ~pos ~len with
          | () -> ()
          | exception exn ->
            report_exn ~src:d.sender.src ~monitor:d.monitor "cannot take a message" exn;
            end_with d (Frame.String.close ~status:(UnsupportedDataType, None) ()))
      in
      let rec go buf ~start ~pos ~stop_pos =
        if has_ended d
        then (
          Decoder.clear decoder;
          d_continue)
        else (
          let writer = d.sender.writer in
          let before = Writer.bytes_received writer in
          let res =
            Scheduler.within_context d.context (fun () ->
              Decoder.feed_direct
                ~stop
                decoder
                buf
                ~pos
                ~len:(stop_pos - pos)
                ~on_message:on_msg
                ~on_control:on_ctrl)
          in
          if d.chunk_saw_data
          then (
            d.chunk_saw_data <- false;
            d.last_recv <- Time_ns.now ());
          match res with
          | Error () ->
            Decoder.clear decoder;
            finish d;
            d_continue
          | Ok (Ok _) when has_ended d ->
            Decoder.clear decoder;
            d_continue
          | Ok (Ok progress) ->
            let pending =
              Pending_replies.update
                d.replies
                ~before
                ~after:(Writer.bytes_received writer)
                ~written:(Writer.bytes_written writer)
            in
            if pending >= max_unsent && is_congested d
            then
              flushed d
              >>= fun () ->
              (match progress with
               | `Continue -> d_continue
               | `Consumed (n, need) -> return (`Consumed (pos - start + n, need))
               | `Paused n -> go buf ~start ~pos:(pos + n) ~stop_pos)
            else (
              match progress with
              | `Continue -> d_continue
              | `Consumed (n, need) -> return (`Consumed (pos - start + n, need))
              | `Paused n ->
                Scheduler.yield () >>= fun () -> go buf ~start ~pos:(pos + n) ~stop_pos)
          | Ok (Error { status; reason }) ->
            if not (has_ended d)
            then (
              Logs.err ~src:d.sender.src (fun m ->
                m "closing on a protocol violation: %s" reason);
              end_with d (Frame.String.closef ~status "%s" reason));
            d_continue)
      in
      let handle_chunk buf ~pos ~len = go buf ~start:pos ~pos ~stop_pos:(pos + len) in
      let read () =
        Async_uri.Chunk_reader.read_one_chunk_at_a_time d.reader ~handle_chunk
        |> Deferred.ignore_m
      in
      (Monitor.try_with ~rest:`Log read
       >>> fun result ->
       Result.iter_error result ~f:(fun exn ->
         if is_debug d.sender.src
         then Logs.debug ~src:d.sender.src (fun m -> m "read failed: %a" Exn.pp exn);
         if not (has_ended d)
         then Option.iter d.monitor ~f:(fun m -> Monitor.send_exn m exn));
       if not (has_ended d) then finish d);
      Ivar.read d.over)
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
        reader
        writer
    =
    check_options ~max_message_size ?hb ?max_idle ();
    let now = Time_ns.now () in
    let decoder = Decoder.create ?deflate ~max_message_size role in
    let sender = create_sender ~src ~role ~deflate writer in
    let d =
      { sender
      ; decoder
      ; reader
      ; monitor
      ; on_pong
      ; on_close
      ; opened = now
      ; track_idle = Option.is_some max_idle
      ; chunk_saw_data = false
      ; last_recv = now
      ; last_frame = None
      ; closing_locally = false
      ; running = false
      ; deadline_started = false
      ; replies = Pending_replies.create ()
      ; too_late = Ivar.create ()
      ; over = Ivar.create ()
      ; context = Scheduler.current_execution_context ()
      }
    in
    let stop = Ivar.read d.over in
    Option.iter hb ~f:(start_heartbeat ~sender:d.sender ~stop);
    Option.iter
      max_idle
      ~f:
        (start_liveness
           ~src
           ~stop
           ~get_last_recv:(fun () -> d.last_recv)
           ~has_ended:(fun () -> has_ended d)
           ~on_dead:(fun () -> finish d));
    watch_writer ~writer ~monitor ~on_dead:(fun () -> finish d);
    close_reader_last ~writer reader;
    d
  ;;
end
