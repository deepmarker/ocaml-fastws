(*---------------------------------------------------------------------------
   Copyright (c) 2020 DeepMarker. All rights reserved.
   Distributed under the ISC license, see terms at the end of the file.
  ---------------------------------------------------------------------------*)

open Core
open Async
module Time_ns = Time_ns_unix
open Fastws
open Fastws_async_raw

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

let connect
      ?(src = default_log)
      ?transport
      ?timeout
      ?(max_message_size = default_max_message_size)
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
  Connection.check_options ~max_message_size ?hb ?max_idle ();
  connect ?timeout ?extra_headers ?extensions ?protocols src url r w
  >>|? fun deflate ->
  let r, w =
    Connection.create
      ~src
      ?monitor
      ?on_pong
      ?on_close
      ?hb
      ?max_idle
      ?deflate
      ~max_message_size
      ~role:`Client
      ~of_frame
      ~to_frame
      r
      w
  in
  { r; w; transport }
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
      ?(max_message_size = default_max_message_size)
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
  let r, w =
    Connection.create
      ~src
      ?monitor
      ?on_pong
      ?on_close
      ?hb
      ?max_idle
      ?deflate:(deflate_of_headers headers)
      ~max_message_size
      ~role:`Server
      ~of_frame
      ~to_frame
      r
      w
  in
  { r; w; transport }
;;

(* The server side of the opening handshake (RFC 6455, section 4.2): read the
   client's upgrade request off the socket, check it, and answer 101 with the
   proof that this server read the key. The connection that follows is the
   same one [connect] gives a client, built by [of_initialized], whose frames
   go out unmasked, as a server's must. *)
module Server = struct
  type request =
    { target : string
    ; headers : Http_head.headers
    }

  (* The whole request head, request line and header lines, is bounded: an
     upgrade request is a few hundred bytes, and a peer that sends more is not
     a WebSocket client. *)
  let max_head_bytes = 16 * 1024
  let default_handshake_timeout = Time_ns.Span.of_int_sec 10

  let write_response w ~status ~headers =
    Http_head.write w { first_line = "HTTP/1.1 " ^ status; headers }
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
    match Http_head.get_all headers name with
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
      match Http_head.get_all headers "sec-websocket-version" with
      | [ "13" ] -> Ok ()
      | _ -> Error `Version
    in
    let%map key = parse_key headers in
    { target; headers }, key
  ;;

  (* The 101 and the connection behind it. The application chose some of its
     headers, and may have chosen one that cannot be written. *)
  let upgrade ~protocol ~deflate ~extra_headers ~connection w (request, key) =
    let offered_protocols = tokens request.headers "sec-websocket-protocol" in
    let subprotocol = protocol offered_protocols in
    match subprotocol with
    | Some chosen when not (List.mem offered_protocols chosen ~equal:String.equal) ->
      refuse
        w
        ~status:"500 Internal Server Error"
        (Error.createf "selected subprotocol %S was not offered by client" chosen)
    | _ ->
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
             @ extensions
             @ extra_headers)
      in
      (match response with
       | Ok () -> Deferred.Or_error.return (request, connection extensions)
       | Error why -> refuse w ~status:"500 Internal Server Error" (Error.of_string why))
  ;;

  let accept_with
        ?(handshake_timeout = default_handshake_timeout)
        ?(authorize = fun (_ : request) -> Deferred.Or_error.ok_unit)
        ?(protocol = fun (_ : string list) -> None)
        ?(deflate = false)
        ?(extra_headers = [])
        ~make_connection
        r
        w
    =
    let r = Async_uri.Chunk_reader.of_reader r in
    let connection extensions = make_connection r w extensions in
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

  let accept
        ?(src = default_log)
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
    =
    Connection.check_options ?max_message_size ?hb ?max_idle ();
    accept_with
      ?handshake_timeout
      ?authorize
      ?protocol
      ?deflate
      ?extra_headers
      ~make_connection:(fun r w extensions ->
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
          to_frame)
      r
      w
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
    Connection.check_options ?max_message_size ?hb ?max_idle ();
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
let to_frame_s = Frame.String.text

let connect_transport_or_result ~timeout ~close_conn ~handshake_fn url =
  let started = Time_ns.now () in
  let timed_out = Ivar.create () in
  let interrupt = Option.map timeout ~f:(fun _ -> Ivar.read timed_out) in
  let close_transport r w =
    Writer.close ~force_close:Deferred.unit w
    >>= fun () -> Async_uri.Chunk_reader.close r
  in
  (* What the handshake has left once the socket is open. *)
  let left timeout = Time_ns.(Span.( - ) timeout (diff (now ()) started)) in
  let handshake ({ s; tls; r; w } : Async_uri.Chunked.t) =
    let timeout = Option.map timeout ~f:left in
    match timeout with
    | Some timeout when Time_ns.Span.( <= ) timeout Time_ns.Span.zero ->
      close_transport r w >>| fun () -> Error `Timeout
    | _ ->
      Monitor.try_with ~extract_exn:true (fun () ->
        handshake_fn ~transport:{ socket = s; tls } ~timeout r w)
      >>= (function
       | Error exn -> close_transport r w >>= fun () -> raise exn
       | Ok x -> return x)
  in
  let attempt =
    Monitor.try_with ~extract_exn:true (fun () ->
      Async_uri.Chunked.connect ?timeout ?interrupt url >>= handshake)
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
    Ivar.fill_if_empty timed_out ();
    (* The TCP and the TLS connections each have [timeout] too, and the attempt may
       still succeed: nobody is there to close that connection. *)
    upon attempt (function
      | Ok (Ok conn) -> close_conn conn
      | Ok (Error _) | Error _ -> ());
    Error `Timeout
;;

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
  Connection.check_options ?max_message_size ?hb ?max_idle ();
  connect_transport_or_result
    ~timeout
    ~close_conn:close
    ~handshake_fn:(fun ~transport ~timeout r w ->
      connect
        ~transport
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
    url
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

module Direct = struct
  type kind = Connection.Direct.kind =
    | Text
    | Binary

  type t =
    { conn : Connection.Direct.t
    ; transport : transport option
    }

  let transport t = t.transport
  let run t ~on_message = Connection.Direct.run t.conn ~on_message
  let send t kind s = Connection.Direct.send t.conn kind s
  let send_sub t kind s ~pos ~len = Connection.Direct.send_sub t.conn kind s ~pos ~len
  let send_bytes t kind b ~pos ~len = Connection.Direct.send_bytes t.conn kind b ~pos ~len

  let send_bigstring t kind b ~pos ~len =
    Connection.Direct.send_bigstring t.conn kind b ~pos ~len
  ;;

  let send_ping t ?payload () = Connection.Direct.send_ping t.conn ?payload ()
  let send_close t ?status ?reason () = Connection.Direct.send_close t.conn ?status ?reason ()
  let close t = Connection.Direct.close t.conn
  let is_closed t = Connection.Direct.is_closed t.conn
  let closed t = Connection.Direct.closed t.conn
  let is_congested t = Connection.Direct.is_congested t.conn
  let flushed t = Connection.Direct.flushed t.conn

  let of_initialized
        ?(src = default_log)
        ?transport
        ?(max_message_size = default_max_message_size)
        ?on_pong
        ?on_close
        ?monitor
        ?hb
        ?max_idle
        r
        w
        headers
    =
    let conn =
      Connection.Direct.create
        ~src
        ?monitor
        ?on_pong
        ?on_close
        ?hb
        ?max_idle
        ?deflate:(deflate_of_headers headers)
        ~max_message_size
        ~role:`Server
        r
        w
    in
    { conn; transport }
  ;;

  let connect
        ?(src = default_log)
        ?transport
        ?timeout
        ?(max_message_size = default_max_message_size)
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
    =
    Connection.check_options ~max_message_size ?hb ?max_idle ();
    Fastws_async_raw.connect ?timeout ?extra_headers ?extensions ?protocols src url r w
    >>|? fun deflate ->
    let conn =
      Connection.Direct.create
        ~src
        ?monitor
        ?on_pong
        ?on_close
        ?hb
        ?max_idle
        ?deflate
        ~max_message_size
        ~role:`Client
        r
        w
    in
    { conn; transport }
  ;;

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
        url
    =
    Connection.check_options ?max_message_size ?hb ?max_idle ();
    connect_transport_or_result
      ~timeout
      ~close_conn:close
      ~handshake_fn:(fun ~transport ~timeout r w ->
        connect
          ~transport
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
          w)
      url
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
        url)
    >>| function
    | Error exn -> Or_error.of_exn exn
    | Ok result -> Result.map_error result ~f:to_error
  ;;

  module Server = struct
    let accept
          ?(src = default_log)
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
      =
      Connection.check_options ?max_message_size ?hb ?max_idle ();
      Server.accept_with
        ?handshake_timeout
        ?authorize
        ?protocol
        ?deflate
        ?extra_headers
        ~make_connection:(fun r w extensions ->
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
            extensions)
        r
        w
    ;;

    let serve
          ?(src = default_log)
          ?(max_connections = Server.default_max_connections ())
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
          handler
      =
      Connection.check_options ?max_message_size ?hb ?max_idle ();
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
end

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
