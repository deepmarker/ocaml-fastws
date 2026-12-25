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
  type state =
    | Open
    | Close_sent
    | Close_recv
    | Closed

  type t =
    { mutable conn_state : state
    ; on_pong : Time_ns.t option -> unit
    ; on_close : Close_frame.t -> unit
    ; mutable dec : Permessage_deflate.t option
    ; mutable late_pong : Frame.t option
      (** The answer to the last ping, held back while {!Pipe.pushback} says
          that the peer is not reading. *)
    ; mutable last_recv : Time_ns.t
      (** When a frame was last read from the peer, of any kind -- a pong, a
            close, a data frame. What {!liveness} watches. *)
    }

  let create ?dec ?(on_pong = Fn.ignore) ?(on_close = Fn.ignore) () =
    { on_pong
    ; on_close
    ; conn_state = Open
    ; dec
    ; late_pong = None
    ; last_recv = Time_ns.now ()
    }
  ;;

  let close t =
    Option.iter t.dec ~f:Permessage_deflate.close;
    t.dec <- None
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

let r3_of_r2 src (st : State.t) w2 ({ Frame.header; payload } as frame) =
  match header.opcode with
  | Ping ->
    pong st w2 payload;
    Ok None
  | Close ->
    (match Close_frame.of_payload payload with
     | Error Close_frame.Invalid_utf8_reason ->
       Error (Some (Status.InconsistentData, "close reason is not valid UTF-8"))
     | Error error ->
       Error
         (Some
            ( Status.ProtocolError
            , Format.asprintf "invalid close frame: %a" Close_frame.pp_error error ))
     | Ok close ->
       st.on_close close;
       let status = Option.map close.code ~f:Status.of_int in
       (match status with
        | None | Some (NormalClosure | GoingAway) ->
          Logs.debug ~src (fun m ->
            m "Remote endpoint closed connection %a" Close_frame.pp close)
        | Some _ ->
          Logs.err ~src (fun m ->
            m "Remote endpoint closed connection with error %a" Close_frame.pp close));
       Error None)
  | Pong ->
    (match String.length payload with
     | 0 ->
       st.on_pong None;
       Logs.debug ~src (fun m -> m "<- PONG");
       Ok None
     | _ ->
       if String.length payload = 8
       then (
         let old =
           let buf = Bytes.unsafe_of_string_promise_no_mutation payload in
           let ts = Bytes.unsafe_get_int64 buf 0 in
           Time_ns.of_int63_ns_since_epoch (Int63.of_int64_exn ts)
         in
         Logs.debug ~src (fun m -> m "<- PONG old: %a" Time_ns.pp old);
         st.on_pong (Some old))
       else (
         st.on_pong None;
         Logs.debug ~src (fun m -> m "<- PONG %s" payload));
       ();
       Ok None)
  | Text | Binary -> Ok (Some frame)
  | Continuation -> assert false
  | Ctrl _ | Nonctrl _ ->
    Error (Some (Status.UnsupportedExtension, "unsupported extension"))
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

let write_close (st : State.t) w fr =
  match st.conn_state with
  | Closed | Close_sent -> ()
  | Close_recv ->
    st.conn_state <- Closed;
    Pipe.write_without_pushback_if_open w fr
  | Open ->
    st.conn_state <- Close_sent;
    Pipe.write_without_pushback_if_open w fr
;;

let decr_conn_state (st : State.t) =
  st.conn_state
  <- (match st.conn_state with
      | Open | Close_recv -> Close_recv
      | Close_sent -> Closed
      | Closed -> Closed)
;;

exception Closing of Frame.t

let on_incoming src st of_frame w2 ret = function
  | Error { Decoder.status; reason } ->
    Logs.err ~src (fun m -> m "closing on a protocol violation: %s" reason);
    raise (Closing (Frame.String.closef ~status "%s" reason))
  | Ok fr ->
    Logs.debug ~src (fun m -> m "<- %a" Frame.pp fr);
    (match r3_of_r2 src st w2 fr with
     | Error None ->
       (* got a close frame *)
       decr_conn_state st;
       raise (Closing fr)
     | Error (Some (status, msg)) ->
       raise (Closing (Frame.String.closef ~status "%s" msg))
     | Ok for_r3 ->
       Option.iter for_r3 ~f:(fun fr ->
         (* Only a frame that reaches the application counts as liveness: see
            {!liveness}. *)
         st.State.last_recv <- Time_ns.now ();
         Queue.enqueue ret (of_frame fr)))
;;

let mk_r3 ?monitor of_frame src st r2 w2 =
  let close_all () =
    Pipe.close_read r2;
    Pipe.close w2
  in
  let transferf q =
    let ret = Queue.create () in
    (try Queue.iter q ~f:(on_incoming src st of_frame w2 ret) with
     | Closing fr ->
       write_close st w2 fr;
       close_all ()
     | exn ->
       let status = Status.UnsupportedDataType in
       let close_frame = Frame.String.close ~status:(status, None) () in
       write_close st w2 close_frame;
       close_all ();
       Option.iter monitor ~f:(fun m -> Monitor.send_exn m exn));
    return ret
  in
  Pipe.create_reader ~close_on_exception:false (fun to_r3 ->
    Pipe.transfer' r2 to_r3 ~f:transferf)
;;

let mk_w3 (st : State.t) to_frame w2 =
  let to_frame =
    match st.dec with
    | None -> to_frame
    | Some dec ->
      let to_frame_compressed x =
        let frame = to_frame x in
        (* Compress frame *)
        match frame.Frame.header.opcode with
        | Text | Binary ->
          (* Compress text/binary frames. *)
          let compressed = Permessage_deflate.compress dec frame.Frame.payload in
          Frame.with_compressed_payload frame compressed
        | _ -> frame
      in
      to_frame_compressed
  in
  Pipe.create_writer (fun from_w3 ->
    Pipe.transfer from_w3 w2 ~f:to_frame
    >>= fun () ->
    (* at this point from_w3 is closed, send close frame *)
    write_close st w2 (Frame.String.close ());
    Deferred.unit)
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

let after_init
      ?transport
      ?hb
      ?max_idle
      ?deflate
      ?on_pong
      ?on_close
      ?monitor
      src
      (r2, w2)
      of_frame
      to_frame
  =
  let st = State.create ?dec:deflate ?on_pong ?on_close () in
  Option.iter hb ~f:(heartbeat src w2);
  Option.iter max_idle ~f:(fun span -> liveness src st span r2 w2);
  let r3 = mk_r3 ?monitor of_frame src st r2 w2 in
  let w3 = mk_w3 st to_frame w2 in
  (Pipe.closed w3 >>> fun () -> Pipe.close_read r3);
  (Pipe.closed r3 >>> fun () -> Pipe.close_read r2);
  (Deferred.all_unit [ Pipe.closed w3; Pipe.closed r3 ]
   >>> fun () ->
   State.close st;
   Pipe.close w2);
  Fields.create ~r:r3 ~w:w3 ~transport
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
    (of_initialized ?monitor ?deflate ~max_message_size:max `Server src r w)
    of_frame
    to_frame
;;

(* The server side of the opening handshake (RFC 6455, section 4.2): read the
   client's upgrade request off the socket, check it, and answer 101 with the
   proof that this server read the key. The connection that follows is the
   same one [connect] gives a client, built by [of_initialized], whose frames
   go out unmasked, as a server's must.

   permessage-deflate is not offered: the RFC lets a server decline every
   extension, and a client then sends and expects plain frames. *)
module Server = struct
  type request =
    { target : string
    ; headers : Httpun.Headers.t
    }

  (* The whole request head, request line and header lines, is bounded: an
     upgrade request is a few hundred bytes, and a peer that sends more is not
     a WebSocket client. *)
  let max_head_bytes = 16 * 1024

  (* An answer is all the application's, except for what it repeats of the
     request, which [Http_head] has checked. *)
  let write_response w ~status ~headers =
    let head =
      { Http_head.first_line = "HTTP/1.1 " ^ status
      ; headers = Httpun.Headers.of_list headers
      }
    in
    match Http_head.write w head with
    | Ok () -> ()
    | Error why -> invalid_arg ("Fastws_async.Server: " ^ why)
  ;;

  (* A refused request is answered, not dropped: a client learns why. *)
  let refuse w ~status ?(headers = []) error =
    if Writer.is_closed w
    then return (Error error)
    else (
      write_response
        w
        ~status
        ~headers:(headers @ [ "Content-Length", "0"; "Connection", "close" ]);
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

  (* The 101 and the connection behind it. *)
  let upgrade ~protocol ~extra_headers ~connection w (request, key) =
    let subprotocol = protocol (tokens request.headers "sec-websocket-protocol") in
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
         @ extra_headers);
    request, connection ()
  ;;

  let accept
        ?(src = default_log)
        ?max_message_size
        ?on_pong
        ?on_close
        ?monitor
        ?hb
        ?max_idle
        ?(protocol = fun (_ : string list) -> None)
        ?(extra_headers = [])
        r
        w
        of_frame
        to_frame
    =
    let r = Async_uri.Chunk_reader.of_reader r in
    let connection () =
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
        Httpun.Headers.empty
        of_frame
        to_frame
    in
    Http_head.read ~max_bytes:max_head_bytes r
    >>= function
    | Error why -> bad_request w ("request head: " ^ why)
    | Ok head ->
      (match check_request head with
       | Error (`Bad why) -> bad_request w why
       | Error `Version ->
         refuse
           w
           ~status:"426 Upgrade Required"
           ~headers:[ "Sec-WebSocket-Version", "13" ]
           (Error.of_string "unsupported Sec-WebSocket-Version")
       | Ok checked ->
         upgrade ~protocol ~extra_headers ~connection w checked
         |> Deferred.Or_error.return)
  ;;

  (* One handler per connection. When it returns, the connection is closed, as
     the TCP server closes the socket it came on. A request that is not a
     WebSocket upgrade is answered and closed without reaching the handler. *)
  let serve
        ?src
        ?max_message_size
        ?on_pong
        ?on_close
        ?monitor
        ?hb
        ?max_idle
        ?protocol
        ?extra_headers
        ?(on_refused = fun (_ : Socket.Address.Inet.t) (_ : Error.t) -> ())
        where
        of_frame
        to_frame
        handler
    =
    Tcp.Server.create ~on_handler_error:`Ignore where (fun addr r w ->
      accept
        ?src
        ?max_message_size
        ?on_pong
        ?on_close
        ?monitor
        ?hb
        ?max_idle
        ?protocol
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
            Pipe.close conn.w;
            Pipe.close_read conn.r;
            Deferred.unit))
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
  >>=? fun { r = r3; w = w3; transport = _ } ->
  let finally () =
    (* Do closing stuff but do not report exn on this to avoid
         hiding cause of previous error or eat results. *)
    Monitor.try_with (fun () ->
      Pipe.close_read r3;
      Pipe.close w3;
      Deferred.unit)
    >>= fun _ign -> Deferred.unit
  in
  Monitor.protect (fun () -> f r3 w3 >>| fun res -> Ok res) ~finally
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
