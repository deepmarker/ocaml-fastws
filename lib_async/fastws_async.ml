(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker. All rights reserved.
   Distributed under the ISC license, see terms at the end of the file.
  ---------------------------------------------------------------------------*)

open Core
open Async
module Time_ns = Time_ns_unix
open Fastws
open Fastws_async_raw

module State = struct
  type t =
    { on_pong : Time_ns.t option -> unit
    ; on_close : Close_frame.t -> unit
    ; opened : Time_ns.t
    ; mutable last_recv : Time_ns.t
      (** When the peer's application last sent something, a text or a binary
          message. What {!liveness} watches. *)
    ; mutable late_pong : Frame.t option
      (** The answer to the last ping, held back while {!Pipe.pushback} says
          that the peer is not reading. *)
    ; mutable last_frame : Frame.t option
      (** The Close frame to end with, once the peer has ended the connection:
          the answer to its own, or what it did wrong. *)
    }

  let create ?(on_pong = Fn.ignore) ?(on_close = Fn.ignore) () =
    let now = Time_ns.now () in
    { on_pong
    ; on_close
    ; opened = now
    ; last_recv = now
    ; late_pong = None
    ; last_frame = None
    }
  ;;
end

(* A peer that sends pings and does not read the pongs must not fill the
   memory: past this many frames waiting to be written, only the last ping is
   answered, as RFC 6455 (section 5.5.3) allows. *)
let max_queued_for_pong = 64

let pong (st : State.t) w2 payload =
  let frame = Frame.String.pong payload in
  match st.late_pong with
  | Some _ -> st.late_pong <- Some frame
  | None when Pipe.length w2 < max_queued_for_pong ->
    Pipe.write_without_pushback_if_open w2 frame
  | None ->
    st.late_pong <- Some frame;
    Pipe.pushback w2
    >>> fun () ->
    Option.iter st.late_pong ~f:(Pipe.write_without_pushback_if_open w2);
    st.late_pong <- None
;;

(* The time a pong carries back, when it answers one of our {!heartbeat}s. The
   peer may send a pong unasked, with anything in it. *)
let sent_at (st : State.t) payload =
  match String.length payload with
  | 8 ->
    Int63.of_int64 (Stdlib.String.get_int64_ne payload 0)
    |> Option.map ~f:Time_ns.of_int63_ns_since_epoch
    |> Option.filter ~f:(Time_ns.between ~low:st.opened ~high:(Time_ns.now ()))
  | _ -> None
;;

(* The Close frame that answers the peer's: the same, or why it is wrong. *)
let answer_close src (st : State.t) ({ Frame.payload; _ } as frame) =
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
    st.on_close close;
    (match Option.map close.code ~f:Status.of_int with
     | None | Some (NormalClosure | GoingAway) ->
       Logs.debug ~src (fun m ->
         m "Remote endpoint closed connection %a" Close_frame.pp close)
     | Some _ ->
       Logs.err ~src (fun m ->
         m "Remote endpoint closed connection with error %a" Close_frame.pp close));
    frame
;;

let heartbeat src w span =
  let buf = Bytes.create 8 in
  let now_str () =
    Time_ns.(now () |> to_int63_ns_since_epoch)
    |> Int63.to_int64
    |> fun x ->
    Bytes.unsafe_set_int64 buf 0 x;
    Bytes.to_string buf
  in
  let write_ping () =
    Logs_async.debug ~src (fun m -> m "-> PING")
    >>= fun () ->
    let ping = Frame.String.ping (now_str ()) in
    Pipe.write_if_open w ping
  in
  let start = Time_ns.(add (now ()) span) in
  let stop = Pipe.closed w in
  Clock_ns.run_at_intervals' ~continue_on_error:false ~start ~stop span write_ping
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
let liveness src (st : State.t) span r2 w2 =
  (* Check several times per deadline: on a period equal to [span] a
     connection can go up to twice the deadline before anyone looks. The floor
     only keeps the timer off a hot loop -- real deadlines are seconds, so it
     does not bind in production. *)
  let period = Time_ns.Span.(max (span / 4.) (of_int_ms 100)) in
  Clock_ns.every ~stop:(Pipe.closed w2) period (fun () ->
    let elapsed = Time_ns.diff (Time_ns.now ()) st.last_recv in
    if Time_ns.Span.( > ) elapsed span && not (Pipe.is_closed r2)
    then (
      Logs.err ~src (fun m ->
        m
          "no frame received for %a, declaring the connection dead"
          Time_ns.Span.pp
          elapsed);
      Pipe.close_read r2;
      Pipe.close w2))
;;

(* The receiving side of a connection: [w2] takes the frames that answer the
   peer's, [to_user] the messages. *)
type 'r receiver =
  { src : Logs.src
  ; monitor : Monitor.t option
  ; st : State.t
  ; of_frame : Frame.t -> 'r
  ; w2 : Frame.t Pipe.Writer.t
  ; to_user : 'r Pipe.Writer.t
  }

(* What to do after a frame from the peer: read on, or end the connection with
   this Close frame. *)
type outcome =
  | Read_on
  | End of Frame.t

let deliver t messages frame =
  (* Only a frame that reaches the application counts as liveness: see
     {!liveness}. *)
  t.st.last_recv <- Time_ns.now ();
  Queue.enqueue messages (t.of_frame frame);
  Read_on
;;

let on_frame t messages (frame : Frame.t) =
  Logs.debug ~src:t.src (fun m -> m "<- %a" Frame.pp frame);
  match frame.header.opcode with
  | (Text | Binary | Close) when Pipe.is_closed t.to_user ->
    (* The user has closed the connection. A message comes too late, and a Close
       frame is only the peer's answer to ours. *)
    if Frame.is_close frame then End frame else Read_on
  | Text | Binary -> deliver t messages frame
  | Ping ->
    pong t.st t.w2 frame.payload;
    Read_on
  | Pong ->
    t.st.on_pong (sent_at t.st frame.payload);
    Read_on
  | Close -> End (answer_close t.src t.st frame)
  | (Continuation | Ctrl _ | Nonctrl _) as opcode ->
    raise_s [%message "BUG: the decoder let through" (opcode : Opcode.t)]
;;

(* The functions given are the user's. When one raises, the connection ends, and
   there is nobody to give the exception to but the monitor. *)
let report src monitor what exn =
  Logs.err ~src (fun m -> m "%s, closing: %a" what Exn.pp exn);
  Option.iter monitor ~f:(fun m -> Monitor.send_exn m exn)
;;

let on_incoming t messages = function
  | Ok frame ->
    (match on_frame t messages frame with
     | outcome -> outcome
     | exception exn ->
       report t.src t.monitor "cannot take a frame" exn;
       End (Frame.String.close ~status:(UnsupportedDataType, None) ()))
  | Error { Decoder.status; reason } ->
    Logs.err ~src:t.src (fun m -> m "closing on a protocol violation: %s" reason);
    End (Frame.String.closef ~status "%s" reason)
;;

let rec on_batch ~f q =
  match Queue.dequeue q with
  | None -> Read_on
  | Some incoming ->
    (match f incoming with
     | Read_on -> on_batch ~f q
     | End _ as outcome -> outcome)
;;

(* The peer ended the connection, properly or not. The messages it sent before
   that still count: the user has this long to take them and to answer on [w],
   and the Close frame goes out behind the answers. *)
let last_words = Time_ns.Span.of_int_sec 1

let wait_for_answers t w =
  let answered =
    Pipe.downstream_flushed t.to_user >>= fun _ -> Pipe.downstream_flushed w
  in
  Clock_ns.with_timeout last_words answered >>| ignore
;;

let give t messages =
  if Pipe.is_closed t.to_user
  then Deferred.unit
  else Pipe.transfer_in t.to_user ~from:messages
;;

let rec read_loop t ~incoming ~w =
  Pipe.read' incoming
  >>= function
  | `Eof -> Deferred.unit
  | `Ok batch ->
    let messages = Queue.create ~capacity:(Queue.length batch) () in
    (match on_batch batch ~f:(on_incoming t messages) with
     | Read_on -> give t messages >>= fun () -> read_loop t ~incoming ~w
     | End close ->
       t.st.last_frame <- Some close;
       Pipe.close_read incoming;
       don't_wait_for (give t messages);
       wait_for_answers t w >>| fun () -> Pipe.write_without_pushback_if_open t.w2 close)
;;

let compress deflate (frame : Frame.t) =
  match frame.header.opcode with
  | (Text | Binary) when frame.header.final ->
    Permessage_deflate.compress deflate frame.payload
    |> Frame.with_compressed_payload frame
  | _ -> frame
;;

(* How long a connection lasts once the user has closed it: to send what is
   still queued, the Close frame last, and for the peer to answer with its
   own. *)
let close_timeout = Time_ns.Span.of_int_sec 5

(* How many messages are turned into frames at a time. Fewer than
   [max_queued_for_pong], so that a pong need not wait for a long queue. *)
let max_batch = 32

let write_loop (st : State.t) to_frame ?deflate ~from_user ~w2 ~socket_writer () =
  let to_frame =
    match deflate with
    | None -> to_frame
    | Some deflate -> fun x -> compress deflate (to_frame x)
  in
  (* Nothing follows a Close frame: when the user writes one, that closes [w]. *)
  let to_last_frame x =
    let frame = to_frame x in
    if Frame.is_close frame then Pipe.close_read from_user;
    frame
  in
  let consumer =
    Pipe.add_consumer from_user ~downstream_flushed:(fun () -> Pipe.downstream_flushed w2)
  in
  (* Together, so that they leave in one system call, but one after the other:
     when one cannot be made into a frame, those before it are sent. *)
  let send messages =
    Queue.iter messages ~f:(fun x ->
      Pipe.write_without_pushback_if_open w2 (to_last_frame x));
    Pipe.pushback w2
  in
  let sending =
    Pipe.iter'
      from_user
      ~continue_on_error:false
      ~max_queue_length:max_batch
      ~flushed:(Consumer consumer)
      ~f:send
  in
  let closing_handshake =
    Deferred.any_unit [ sending; Pipe.closed w2 ]
    >>= fun () ->
    let close = Option.value st.last_frame ~default:(Frame.String.close ()) in
    Pipe.write_without_pushback_if_open w2 close;
    Pipe.closed w2
  in
  let too_late =
    Pipe.closed from_user
    >>= fun () ->
    Clock_ns.after close_timeout
    >>= fun () -> Writer.close ~force_close:Deferred.unit socket_writer
  in
  Deferred.any_unit [ closing_handshake; too_late ]
;;

type transport =
  { socket : ([ `Active ], Socket.Address.Inet.t) Socket.t
  ; tls : Async_uri.Chunked.tls_info option
  }

type ('r, 'w) t =
  { r : 'r Pipe.Reader.t
  ; w : 'w Pipe.Writer.t
  ; transport : transport option
  }
[@@deriving fields]

let of_pipes ?transport r w = { r; w; transport }

let close t =
  Pipe.close t.w;
  Pipe.close_read t.r
;;

let default_log = Logs.Src.create "fastws.async"

(* As large as a frame could be when frames were all that was limited. *)
let default_max_message_size = 100 * 1024 * 1024

(* Closing either pipe closes the connection, and the connection ending, for
   whatever reason, closes both. [w2] is what holds it up: closing it closes the
   socket, once what was written is flushed. *)
let after_init
      ?transport
      ?hb
      ?max_idle
      ?deflate
      ?on_pong
      ?on_close
      ?monitor
      src
      ~socket_writer
      (incoming, w2)
      of_frame
      to_frame
  =
  let st = State.create ?on_pong ?on_close () in
  Option.iter hb ~f:(heartbeat src w2);
  Option.iter max_idle ~f:(fun span -> liveness src st span incoming w2);
  let r, to_user = Pipe.create () in
  let from_user, w = Pipe.create () in
  let reading = read_loop { src; monitor; st; of_frame; w2; to_user } ~incoming ~w in
  let writing = write_loop st to_frame ?deflate ~from_user ~w2 ~socket_writer in
  (Monitor.try_with ~extract_exn:true writing
   >>> fun result ->
   Result.iter_error result ~f:(report src monitor "cannot send a message");
   Pipe.close w2;
   Pipe.close_read from_user;
   (* [reading] uses it too. *)
   upon reading (fun () -> Option.iter deflate ~f:Permessage_deflate.close));
  upon reading (fun () ->
    Pipe.close to_user;
    Pipe.close w2);
  upon (Pipe.closed r) (fun () -> Pipe.close w);
  (* When it is the user who closes, what [r] still holds is not wanted. When it
     is the connection that ended, it is. *)
  upon (Pipe.closed w) (fun () -> if not (Pipe.is_closed w2) then Pipe.close_read r);
  Fields.create ~r ~w ~transport
;;

let connect
      ?(src = default_log)
      ?transport
      ?timeout
      ?max_message_size:(max = default_max_message_size)
      ?on_pong
      ?on_close
      ?extra_headers
      ?extensions
      ?protocols
      ?monitor
      ?hb
      ?max_idle
      url
      r
      w
      of_frame
      to_frame
  =
  connect
    ?timeout
    ?extra_headers
    ?extensions
    ?protocols
    ?monitor
    ~max_message_size:max
    src
    url
    r
    w
  >>|? fun (deflate, incoming, w2) ->
  after_init
    ?transport
    ?hb
    ?max_idle
    ?deflate
    ?on_pong
    ?on_close
    ?monitor
    src
    ~socket_writer:w
    (incoming, w2)
    of_frame
    to_frame
;;

let deflate_of_headers headers =
  let params =
    List.Assoc.find
      (get_extensions headers)
      Permessage_deflate.extension_name
      ~equal:String.Caseless.equal
  in
  Option.map params ~f:(fun params ->
    match Permessage_deflate.of_params `Server params with
    | Ok deflate -> deflate
    | Error why -> invalid_arg ("Fastws_async.of_initialized: " ^ why))
;;

let of_initialized
      ?(src = default_log)
      ?transport
      ?max_message_size:(max = default_max_message_size)
      ?on_pong
      ?on_close
      ?monitor
      ?hb
      ?max_idle
      r
      w
      headers
      of_frame
      to_frame
  =
  let deflate = deflate_of_headers headers in
  after_init
    ?transport
    ?hb
    ?max_idle
    ?deflate
    ?on_pong
    ?on_close
    ?monitor
    src
    ~socket_writer:w
    (of_initialized ?monitor ?deflate ~max_message_size:max `Server src r w)
    of_frame
    to_frame
;;

(* The server side of the opening handshake (RFC 6455, section 4.2): read the
   client's upgrade request off the socket, check it, and answer 101 with the
   proof that this server read the key. The connection that follows is the
   same one [connect] gives a client, built by [of_initialized], whose frames
   go out unmasked, as a server's must. *)
module Server = struct
  type request =
    { target : string
    ; headers : Httpun.Headers.t
    }

  (* The whole request head, request line and header lines, is bounded: an
     upgrade request is a few hundred bytes, and a peer that sends more is not
     a WebSocket client. *)
  let max_head_bytes = 16 * 1024
  let default_handshake_timeout = Time_ns.Span.of_int_sec 10

  let write_response w ~status ~headers =
    Http_head.write
      w
      { first_line = "HTTP/1.1 " ^ status; headers = Httpun.Headers.of_list headers }
  ;;

  (* A refused request is answered, not dropped: a client learns why. *)
  let refuse w ~status ?(headers = []) error =
    if Writer.is_closed w
    then return (Error error)
    else (
      write_response
        w
        ~status
        ~headers:(headers @ [ "Content-Length", "0"; "Connection", "close" ])
      |> Result.ok_or_failwith;
      (* The client may be gone, and what it does not take is never flushed. *)
      Writer.flushed_or_failed_unit w >>| fun () -> Error error)
  ;;

  let bad_request w why = refuse w ~status:"400 Bad Request" (Error.of_string why)

  (* The value of a header that must be there once. *)
  let single headers name =
    match Httpun.Headers.get_multi headers name with
    | [ value ] -> Ok value
    | [] -> Error (`Bad ("missing " ^ name))
    | _ :: _ :: _ -> Error (`Bad ("more than one " ^ name))
  ;;

  let parse_request_line line =
    match String.split line ~on:' ' with
    | [ "GET"; target; "HTTP/1.1" ] when not (String.is_empty target) -> Ok target
    | _ -> Error (`Bad (sprintf "not a GET HTTP/1.1 request: %S" (String.prefix line 80)))
  ;;

  let parse_key headers =
    let open Result.Let_syntax in
    let%bind key = single headers "Sec-WebSocket-Key" in
    match Base64.decode key with
    | Ok raw when String.length raw = 16 -> Ok key
    | Ok _ | Error _ -> Error (`Bad "Sec-WebSocket-Key is not 16 base64 bytes")
  ;;

  let check_request ({ first_line; headers } : Http_head.t) =
    let open Result.Let_syntax in
    let%bind target = parse_request_line first_line in
    let must ok why = if ok then Ok () else Error (`Bad why) in
    let%bind (_ : string) = single headers "Host" in
    let%bind () =
      must (has_token headers "upgrade" "websocket") "missing Upgrade: websocket"
    in
    let%bind () =
      must (has_token headers "connection" "upgrade") "missing Connection: Upgrade"
    in
    let%bind () =
      match Httpun.Headers.get_multi headers "sec-websocket-version" with
      | [ "13" ] -> Ok ()
      | _ -> Error `Version
    in
    let%map key = parse_key headers in
    { target; headers }, key
  ;;

  (* The 101 and the connection behind it. The application chose some of its
     headers, and may have chosen one that cannot be written. *)
  let upgrade ~protocol ~deflate ~extra_headers ~connection w (request, key) =
    let subprotocol = protocol (tokens request.headers "sec-websocket-protocol") in
    let extensions =
      if deflate
      then
        Permessage_deflate.accept (get_extensions request.headers)
        |> Option.map ~f:(fun params -> Permessage_deflate.extension_name, params)
        |> Option.to_list
      else []
    in
    let extensions = set_extensions extensions in
    let response =
      write_response
        w
        ~status:"101 Switching Protocols"
        ~headers:
          ([ "Upgrade", "websocket"
           ; "Connection", "Upgrade"
           ; "Sec-WebSocket-Accept", accept_proof key
           ]
           @ Option.value_map subprotocol ~default:[] ~f:(fun p ->
             [ "Sec-WebSocket-Protocol", p ])
           @ Httpun.Headers.to_list extensions
           @ extra_headers)
    in
    match response with
    | Ok () -> Deferred.Or_error.return (request, connection extensions)
    | Error why -> refuse w ~status:"500 Internal Server Error" (Error.of_string why)
  ;;

  let accept
        ?(src = default_log)
        ?(handshake_timeout = default_handshake_timeout)
        ?max_message_size
        ?on_pong
        ?on_close
        ?monitor
        ?hb
        ?max_idle
        ?(authorize = fun (_ : request) -> Deferred.Or_error.ok_unit)
        ?(protocol = fun (_ : string list) -> None)
        ?(deflate = false)
        ?(extra_headers = [])
        r
        w
        of_frame
        to_frame
    =
    let r = Async_uri.Chunk_reader.of_reader r in
    let connection extensions =
      of_initialized
        ~src
        ?max_message_size
        ?on_pong
        ?on_close
        ?monitor
        ?hb
        ?max_idle
        r
        w
        extensions
        of_frame
        to_frame
    in
    let deadline = Time_ns.add (Time_ns.now ()) handshake_timeout in
    let in_time d = Clock_ns.with_timeout (Time_ns.diff deadline (Time_ns.now ())) d in
    in_time (Http_head.read ~max_bytes:max_head_bytes r)
    >>= function
    | `Timeout ->
      refuse
        w
        ~status:"408 Request Timeout"
        (Error.of_string "no complete request in time")
    | `Result (Error why) -> bad_request w ("request head: " ^ why)
    | `Result (Ok head) ->
      (match check_request head with
       | Error (`Bad why) -> bad_request w why
       | Error `Version ->
         refuse
           w
           ~status:"426 Upgrade Required"
           ~headers:[ "Sec-WebSocket-Version", "13" ]
           (Error.of_string "unsupported Sec-WebSocket-Version")
       | Ok ((request, _) as checked) ->
         in_time (authorize request)
         >>= (function
          | `Timeout ->
            refuse
              w
              ~status:"503 Service Unavailable"
              (Error.of_string "no authorization in time")
          | `Result (Error why) -> refuse w ~status:"403 Forbidden" why
          | `Result (Ok ()) ->
            upgrade ~protocol ~deflate ~extra_headers ~connection w checked))
  ;;

  (* Accepting one connection more than the process may have open files raises,
     and takes the server down: a quarter is left for everything else. *)
  let default_max_connections () =
    match Core_unix.RLimit.(get num_file_descriptors).cur with
    | Infinity -> 10_000
    | Limit files -> Int64.to_int_trunc files * 3 / 4 |> Int.clamp_exn ~min:1 ~max:10_000
  ;;

  (* One handler per connection. When it returns the connection is closed, and
     only then its socket, by the TCP server: closing the socket under it would
     lose the last messages and the Close frame. A request that is not a
     WebSocket upgrade is answered and closed without reaching the handler. *)
  let serve
        ?(src = default_log)
        ?(max_connections = default_max_connections ())
        ?handshake_timeout
        ?max_message_size
        ?on_pong
        ?on_close
        ?monitor
        ?hb
        ?max_idle
        ?authorize
        ?protocol
        ?deflate
        ?extra_headers
        ?(on_refused = fun (_ : Socket.Address.Inet.t) (_ : Error.t) -> ())
        where
        of_frame
        to_frame
        handler
    =
    let on_handler_error addr exn =
      Logs.err ~src (fun m ->
        m "%s: handler raised: %a" (Socket.Address.Inet.to_string addr) Exn.pp exn)
    in
    let on_handler_error = `Call on_handler_error in
    Tcp.Server.create ~max_connections ~on_handler_error where (fun addr r w ->
      accept
        ~src
        ?handshake_timeout
        ?max_message_size
        ?on_pong
        ?on_close
        ?monitor
        ?hb
        ?max_idle
        ?authorize
        ?protocol
        ?deflate
        ?extra_headers
        r
        w
        of_frame
        to_frame
      >>= function
      | Error e ->
        on_refused addr e;
        Deferred.unit
      | Ok (request, conn) ->
        Monitor.protect
          (fun () -> handler addr request conn)
          ~finally:(fun () ->
            close conn;
            Writer.close_finished w))
  ;;
end

let with_connection
      ?src
      ?timeout
      ?max_message_size
      ?on_pong
      ?on_close
      ?extra_headers
      ?extensions
      ?protocols
      ?monitor
      ?hb
      ?max_idle
      url
      r
      w
      of_frame
      to_frame
      f
  =
  connect
    ?timeout
    ?max_message_size
    ?on_pong
    ?on_close
    ?extra_headers
    ?extensions
    ?protocols
    ?monitor
    ?hb
    ?max_idle
    ?src
    url
    r
    w
    of_frame
    to_frame
  >>=? fun conn ->
  (* The caller closes the socket next: not before the Close frame is out. *)
  let finally () =
    close conn;
    Writer.close_finished w
  in
  Monitor.protect (fun () -> f conn.r conn.w >>| fun res -> Ok res) ~finally
;;

let with_connection'
      ?src
      ?timeout
      ?max_message_size
      ?on_pong
      ?on_close
      ?extra_headers
      ?extensions
      ?protocols
      ?monitor
      ?hb
      ?max_idle
      url
      r
      w
      of_frame
      to_frame
      f
  =
  Fastws_async_raw.to_or_error
    (with_connection
       ?timeout
       ?max_message_size
       ?on_pong
       ?on_close
       ?extra_headers
       ?extensions
       ?protocols
       ?monitor
       ?hb
       ?max_idle
       ?src
       url
       r
       w
       of_frame
       to_frame
       f)
;;

let of_frame_s { Frame.payload; _ } = payload
let to_frame_s msg = Frame.String.textf "%s" msg

let connect_or_result
      ?src
      ?timeout
      ?max_message_size
      ?on_pong
      ?on_close
      ?extra_headers
      ?extensions
      ?protocols
      ?monitor
      ?hb
      ?max_idle
      of_frame
      to_frame
      url
  =
  let started = Time_ns.now () in
  (* What the handshake has left once the socket is open. *)
  let left timeout = Time_ns.(Span.( - ) timeout (diff (now ()) started)) in
  let handshake ({ s; tls; r; w } : Async_uri.Chunked.t) =
    let timeout = Option.map timeout ~f:left in
    match timeout with
    | Some timeout when Time_ns.Span.( <= ) timeout Time_ns.Span.zero ->
      Deferred.all_unit [ Writer.close w; Async_uri.Chunk_reader.close r ]
      >>| fun () -> Error `Timeout
    | _ ->
      Monitor.try_with ~extract_exn:true (fun () ->
        connect
          ~transport:{ socket = s; tls }
          ?timeout
          ?max_message_size
          ?on_pong
          ?on_close
          ?extra_headers
          ?extensions
          ?protocols
          ?monitor
          ?hb
          ?max_idle
          ?src
          url
          r
          w
          of_frame
          to_frame)
      >>= (function
       | Error exn ->
         Deferred.all_unit [ Writer.close w; Async_uri.Chunk_reader.close r ]
         >>= fun () -> raise exn
       | Ok x -> return x)
  in
  let attempt =
    Monitor.try_with ~extract_exn:true (fun () ->
      Async_uri.Chunked.connect ?timeout url >>= handshake)
  in
  let result =
    match timeout with
    | None -> attempt >>| fun result -> `Result result
    | Some timeout -> Clock_ns.with_timeout timeout attempt
  in
  result
  >>| function
  | `Result (Ok result) -> result
  | `Result (Error exn) -> raise exn
  | `Timeout ->
    (* The TCP and the TLS connections each have [timeout] too, and the attempt may
       still succeed: nobody is there to close that connection. *)
    upon attempt (function
      | Ok (Ok conn) -> close conn
      | Ok (Error _) | Error _ -> ());
    Error `Timeout
;;

let connect_or_error
      ?src
      ?timeout
      ?max_message_size
      ?on_pong
      ?on_close
      ?extra_headers
      ?extensions
      ?protocols
      ?monitor
      ?hb
      ?max_idle
      of_frame
      to_frame
      url
  =
  Monitor.try_with ~extract_exn:true (fun () ->
    connect_or_result
      ?src
      ?timeout
      ?max_message_size
      ?on_pong
      ?on_close
      ?extra_headers
      ?extensions
      ?protocols
      ?monitor
      ?hb
      ?max_idle
      of_frame
      to_frame
      url)
  >>| function
  | Error exn -> Or_error.of_exn exn
  | Ok result -> Result.map_error result ~f:to_error
;;

module Raw = Fastws_async_raw

(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker

   Permission to use, copy, modify, and/or distribute this software for any
   purpose with or without fee is hereby granted, provided that the above
   copyright notice and this permission notice appear in all copies.

   THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES
   WITH REGARD TO THIS SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF
   MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE AUTHOR BE LIABLE FOR
   ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
   WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN
   ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF
   OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THIS SOFTWARE.
  ---------------------------------------------------------------------------*)
