(* The WebSocket server side, checked against fastws's own client where the
   handshake has to work end to end, and against raw bytes where what matters
   is exactly what the server says. *)

open Core
open Async
open Alcotest
open Alcotest_async

let text = Fastws.Frame.String.textf "%s"
let payload (f : Fastws.Frame.t) = f.payload

(* An echo server that records what it was asked for. *)
let echo_server ?protocol () =
  let targets = ref [] in
  let closed = Ivar.create () in
  Fastws_async.Server.serve ?protocol Tcp.Where_to_listen.of_port_chosen_by_os payload
    text (fun _addr request conn ->
    targets := request.target :: !targets;
    Pipe.transfer_id (Fastws_async.r conn) (Fastws_async.w conn)
    >>| fun () -> Ivar.fill_if_empty closed ())
  >>| fun server -> server, targets, closed
;;

let url server path =
  Uri.make ~scheme:"ws" ~host:"127.0.0.1" ~port:(Tcp.Server.listening_on server) ~path ()
;;

(* The connection a client opens keeps the socket under it, so whoever holds
   the connection can ask the kernel about it; the one a server accepts does
   not own its socket, and says so. [of_pipes] builds a connection with
   neither. *)
let transport_is_kept () =
  let server_side = Ivar.create () in
  Fastws_async.Server.serve Tcp.Where_to_listen.of_port_chosen_by_os payload text
    (fun _addr _request conn ->
       Ivar.fill_if_empty server_side (Option.is_some (Fastws_async.transport conn));
       Pipe.transfer_id (Fastws_async.r conn) (Fastws_async.w conn))
  >>= fun server ->
  Fastws_async.connect_or_error payload text (url server "/")
  >>| Or_error.ok_exn
  >>= fun conn ->
  (match Fastws_async.transport conn with
   | None -> fail "a client connection keeps its socket"
   | Some { socket; tls } ->
     let peer = Socket.getpeername socket in
     check int "the socket is the one connected to the server"
       (Tcp.Server.listening_on server)
       (Socket.Address.Inet.port peer);
     check bool "plain TCP has no TLS info" true (Option.is_none tls));
  Pipe.write (Fastws_async.w conn) "ping"
  >>= fun () ->
  Pipe.read (Fastws_async.r conn)
  >>= fun _ ->
  Ivar.read server_side
  >>= fun has_transport ->
  check bool "an accepted connection has none" false has_transport;
  let r, w = Pipe.create () in
  let w' = Pipe.create_writer (fun _ -> Deferred.unit) in
  check bool "of_pipes without a transport" true
    (Option.is_none (Fastws_async.transport (Fastws_async.of_pipes r w')));
  Pipe.close w;
  Pipe.close (Fastws_async.w conn);
  Tcp.Server.close server
;;

let echo_round_trip () =
  echo_server ()
  >>= fun (server, targets, closed) ->
  Fastws_async.connect_or_error payload text (url server "/ws/v5/public")
  >>| Or_error.ok_exn
  >>= fun conn ->
  Pipe.write (Fastws_async.w conn) "hello"
  >>= fun () ->
  Pipe.read (Fastws_async.r conn)
  >>= fun reply ->
  check (option string) "echoed" (Some "hello")
    (match reply with
     | `Ok s -> Some s
     | `Eof -> None);
  check (list string) "the server saw the target" [ "/ws/v5/public" ] !targets;
  Pipe.close (Fastws_async.w conn);
  Clock_ns.with_timeout (Time_ns.Span.of_int_sec 5) (Ivar.read closed)
  >>= fun r ->
  check bool "a client close ends the server's handler" true
    (match r with
     | `Result () -> true
     | `Timeout -> false);
  Tcp.Server.close server
;;

let many_frames () =
  echo_server ()
  >>= fun (server, _, _) ->
  Fastws_async.connect_or_error payload text (url server "/")
  >>| Or_error.ok_exn
  >>= fun conn ->
  let n = 1_000 in
  let sent = List.init n ~f:(fun i -> String.make (i % 300) 'x' ^ Int.to_string i) in
  Deferred.List.iter sent ~how:`Sequential ~f:(Pipe.write (Fastws_async.w conn))
  >>= fun () ->
  Pipe.read_exactly (Fastws_async.r conn) ~num_values:n
  >>= fun got ->
  let got =
    match got with
    | `Exactly q -> Queue.to_list q
    | `Fewer q -> Queue.to_list q
    | `Eof -> []
  in
  check (list string) "every frame, in order" sent got;
  Pipe.close (Fastws_async.w conn);
  Tcp.Server.close server
;;

let subprotocol () =
  echo_server ~protocol:(List.find ~f:(String.equal "v2")) ()
  >>= fun (server, _, _) ->
  Fastws_async.connect_or_error ~protocols:[ "v1"; "v2" ] payload text (url server "/")
  >>| Or_error.ok_exn
  >>= fun conn ->
  Pipe.write (Fastws_async.w conn) "ok"
  >>= fun () ->
  Pipe.read (Fastws_async.r conn)
  >>= fun reply ->
  check bool "a negotiated connection works" true
    (match reply with
     | `Ok "ok" -> true
     | _ -> false);
  Pipe.close (Fastws_async.w conn);
  Tcp.Server.close server
;;

(* What the server writes in answer to a raw request, up to the blank line. *)
let raw_exchange server request =
  Tcp.connect
    (Tcp.Where_to_connect.of_host_and_port
       (Host_and_port.create ~host:"127.0.0.1" ~port:(Tcp.Server.listening_on server)))
  >>= fun (_, r, w) ->
  Writer.write w request;
  let rec head acc =
    Reader.read_line r
    >>= function
    | `Ok "" | `Eof -> return (List.rev acc)
    | `Ok l -> head (l :: acc)
  in
  head [] >>= fun lines -> Writer.close w >>| fun () -> lines
;;

let upgrade ?(version = "13") ?(key = "dGhlIHNhbXBsZSBub25jZQ==") ?(extra = "") () =
  sprintf
    "GET /chat HTTP/1.1\r\n\
     Host: server.example.com\r\n\
     Upgrade: websocket\r\n\
     Connection: keep-alive, Upgrade\r\n\
     Sec-WebSocket-Key: %s\r\n\
     Sec-WebSocket-Version: %s\r\n\
     %s\r\n"
     key version extra
;;

let has lines l = List.mem lines l ~equal:String.equal

(* RFC 6455 section 1.3's own example: this key must produce this proof. *)
let rfc_accept_proof () =
  echo_server ()
  >>= fun (server, _, _) ->
  raw_exchange server (upgrade ())
  >>= fun lines ->
  check bool "101" true (has lines "HTTP/1.1 101 Switching Protocols");
  check bool "the RFC's accept proof" true
    (has lines "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
  Tcp.Server.close server
;;

let refusals () =
  echo_server ~protocol:List.hd ()
  >>= fun (server, _, _) ->
  raw_exchange server "GET / HTTP/1.1\r\nHost: x\r\n\r\n"
  >>= fun lines ->
  check bool "a plain GET is a 400" true (has lines "HTTP/1.1 400 Bad Request");
  raw_exchange server (upgrade ~version:"12" ())
  >>= fun lines ->
  check bool "an old version is a 426" true (has lines "HTTP/1.1 426 Upgrade Required");
  check bool "naming the one supported" true (has lines "Sec-WebSocket-Version: 13");
  raw_exchange server (upgrade ~key:"c2hvcnQ=" ())
  >>= fun lines ->
  check bool "a short key is a 400" true (has lines "HTTP/1.1 400 Bad Request");
  raw_exchange server (upgrade ~extra:"Sec-WebSocket-Protocol: chat, superchat\r\n" ())
  >>= fun lines ->
  check bool "the chosen subprotocol is announced" true
    (has lines "Sec-WebSocket-Protocol: chat");
  Tcp.Server.close server
;;

(* A client's ping carries its masking key; the pong answering it must not:
   a server's frames are never masked, and a strict client closes on one that
   is (python websockets did, with 1002). Bytes, since fastws's own client
   does not check. *)
let pong_is_unmasked () =
  echo_server ()
  >>= fun (server, _, _) ->
  Tcp.connect
    (Tcp.Where_to_connect.of_host_and_port
       (Host_and_port.create ~host:"127.0.0.1" ~port:(Tcp.Server.listening_on server)))
  >>= fun (_, r, w) ->
  Writer.write w (upgrade ());
  let rec head () =
    Reader.read_line r
    >>= function
    | `Ok "" | `Eof -> Deferred.unit
    | `Ok _ -> head ()
  in
  head ()
  >>= fun () ->
  (* FIN + ping, masked, payload "hi" under key 01 02 03 04. *)
  let key = "\x01\x02\x03\x04" in
  let masked =
    String.mapi "hi" ~f:(fun i c ->
      Char.of_int_exn (Char.to_int c lxor Char.to_int key.[i % 4]))
  in
  Writer.write w
    (String.of_char_list [ '\x89'; Char.of_int_exn (0x80 lor 2) ] ^ key ^ masked);
  let buf = Bytes.create 4 in
  Reader.really_read r buf
  >>= fun result ->
  check bool "a full pong frame" true
    (match result with
     | `Ok -> true
     | `Eof _ -> false);
  check int "it is a pong" 0x8a (Char.to_int (Bytes.get buf 0));
  check int "unmasked" 0 (Char.to_int (Bytes.get buf 1) land 0x80);
  check string "echoing the ping's payload" "hi" (Bytes.To_string.sub buf ~pos:2 ~len:2);
  Writer.close w >>= fun () -> Tcp.Server.close server
;;

(* A read that fails with an error Async's Reader does not count as an end
   of file (EISDIR here; ECONNABORTED on a socket killed under the client).
   The frame pipe must end as it does on an end of file. It used to raise past
   the pipe, which then stayed open until a write failed. *)
let read_error_ends_the_pipe () =
  Reader.open_file "."
  >>= fun reader ->
  Writer.of_pipe (Info.of_string "sink") (snd (Pipe.create ()))
  >>= fun (writer, _) ->
  let monitor = Monitor.create () in
  let failures = ref 0 in
  Monitor.detach_and_iter_errors monitor ~f:(fun _ -> incr failures);
  let conn =
    Fastws_async.of_initialized ~monitor
      (Async_uri.Chunk_reader.of_reader reader)
      writer [] payload text
  in
  Clock_ns.with_timeout (Time_ns.Span.of_int_sec 2) (Pipe.read (Fastws_async.r conn))
  >>= fun r ->
  check bool "the frame pipe ends at once" true
    (match r with
     | `Result `Eof -> true
     | `Result (`Ok _) | `Timeout -> false);
  Scheduler.yield_until_no_jobs_remain ()
  >>| fun () -> check int "and the monitor is told, once" 1 !failures
;;

let within ?(sec = 3) what d =
  Clock_ns.with_timeout (Time_ns.Span.of_int_sec sec) d
  >>| function
  | `Result x -> x
  | `Timeout -> failf "%s: not in time" what
;;

let status server request =
  raw_exchange server request
  >>| function
  | [] -> "no answer"
  | status :: _ -> status
;;

(* A browser sends cookies along with an upgrade that any page asks for: the
   Origin is what tells them apart. *)
let authorization () =
  let handled = ref 0 in
  let authorize (r : Fastws_async.Server.request) =
    match List.Assoc.find r.headers "origin" ~equal:String.Caseless.equal with
    | Some "https://good.example" -> Deferred.Or_error.ok_unit
    | _ -> Deferred.Or_error.error_string "origin"
  in
  Fastws_async.Server.serve ~authorize Tcp.Where_to_listen.of_port_chosen_by_os payload
    text (fun _ _ _ ->
    incr handled;
    Deferred.unit)
  >>= fun server ->
  status server (upgrade ~extra:"Origin: https://evil.example\r\n" ())
  >>= fun evil ->
  check string "another origin" "HTTP/1.1 403 Forbidden" evil;
  check int "never reaches the handler" 0 !handled;
  status server (upgrade ~extra:"Origin: https://good.example\r\n" ())
  >>= fun good ->
  check string "ours" "HTTP/1.1 101 Switching Protocols" good;
  Tcp.Server.close server
;;

let bad_heads () =
  echo_server ~protocol:List.hd ()
  >>= fun (server, _, _) ->
  let refused what request =
    status server request >>| check string what "HTTP/1.1 400 Bad Request"
  in
  let with_ extra = upgrade ~extra () in
  Deferred.List.iter ~how:`Sequential
    [ "two hosts", with_ "Host: other\r\n"
    ; "two keys", with_ "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n"
    ; "a bare CR, to be repeated", with_ "Sec-WebSocket-Protocol: a\rX-Injected: 1\r\n"
    ; "a space before the colon", with_ "X : 1\r\n"
    ; "a folded line", with_ "X: 1\r\n 2\r\n"
    ; "no target", String.substr_replace_first (upgrade ()) ~pattern:"/chat" ~with_:""
    ; "too large", with_ (sprintf "X: %s\r\n" (String.make 17_000 'x'))
    ; ( "no host"
      , String.substr_replace_all (upgrade ()) ~pattern:"Host: server.example.com\r\n"
          ~with_:"" )
    ]
    ~f:(fun (what, request) -> refused what request)
  >>= fun () -> Tcp.Server.close server
;;

(* A client that is gone before it is refused. The write of the refusal fails, and a
   writer that has failed is never flushed: [accept] used to wait for that. *)
let nobody_to_refuse () =
  let accept_after what prepare =
    Unix.pipe (Info.of_string "request")
    >>= fun (`Reader request, `Writer to_server) ->
    Unix.pipe (Info.of_string "answer")
    >>= fun (`Reader from_server, `Writer answer) ->
    let r = Reader.create request
    and w = Writer.create ~raise_when_consumer_leaves:false answer in
    prepare ~to_server:(Writer.create to_server) ~from_server w
    >>= fun () ->
    within what (Fastws_async.Server.accept r w payload text)
    >>| fun result -> check bool what true (Or_error.is_error result)
  in
  accept_after "after a bad request" (fun ~to_server ~from_server _ ->
    Writer.write to_server "junk\r\n\r\n";
    Fd.close from_server)
  >>= fun () ->
  accept_after "without a request" (fun ~to_server ~from_server _ ->
    Writer.close to_server >>= fun () -> Fd.close from_server)
  >>= fun () ->
  accept_after "with its writer closed" (fun ~to_server ~from_server:_ w ->
    Writer.write to_server "junk\r\n\r\n";
    Writer.close w)
;;

let slow_handshake () =
  Fastws_async.Server.serve ~handshake_timeout:(Time_ns.Span.of_int_ms 100)
    Tcp.Where_to_listen.of_port_chosen_by_os payload text (fun _ _ _ -> Deferred.unit)
  >>= fun server ->
  within "the refusal" (status server "GET / HTTP/1.1\r\nHost:")
  >>= fun line ->
  check string "told so" "HTTP/1.1 408 Request Timeout" line;
  Tcp.Server.close server
;;

let compressed_echo () =
  Fastws_async.Server.serve ~deflate:true Tcp.Where_to_listen.of_port_chosen_by_os payload
    text (fun _ (request : Fastws_async.Server.request) conn ->
    check (option string) "offered by default" (Some "permessage-deflate")
      (List.Assoc.find request.headers "sec-websocket-extensions" ~equal:String.Caseless.equal);
    Pipe.transfer_id (Fastws_async.r conn) (Fastws_async.w conn))
  >>= fun server ->
  Fastws_async.connect_or_error payload text (url server "/")
  >>| Or_error.ok_exn
  >>= fun conn ->
  Deferred.List.iter ~how:`Sequential [ "hello"; ""; ""; "hello" ] ~f:(fun m ->
    Pipe.write (Fastws_async.w conn) m
    >>= fun () ->
    within "the echo" (Pipe.read_exactly (Fastws_async.r conn) ~num_values:1)
    >>| function
    | `Exactly q -> check string "echoed" m (Queue.get q 0)
    | _ -> fail "closed")
  >>= fun () ->
  Fastws_async.close conn;
  Tcp.Server.close server
;;

let live_bytes () =
  Gc.full_major ();
  (Gc.stat ()).live_words * Core.Sys.word_size_in_bits / 8
;;

(* Forty messages in one chunk of 11 kB, none over the limit, ten megabytes in all,
   and nothing after them. They wait in the chunk for a slow user, who gets them
   all. *)
let large_messages_wait reader () =
  let module Deflate = Fastws_async__.Permessage_deflate in
  let size = 256 * 1024 in
  let count = 40 in
  let message =
    let peer = Deflate.of_params `Client [] |> Result.ok_or_failwith in
    let payload = Deflate.compress peer (String.make size 'a') in
    let length = String.length payload in
    let mask = "\x00\x00\x00\x00" in
    let header = Fastws.Header.create ~rsv:Fastws.Header.rsv1 ~mask ~length Text in
    Fastws.Frame.to_bytes { header; payload } |> Bytes.to_string
  in
  reader (String.concat (List.init count ~f:(fun _ -> message)))
  >>= fun reader ->
  Writer.of_pipe (Info.of_string "sink") (snd (Pipe.create ()))
  >>= fun (writer, _) ->
  let conn =
    Fastws_async.of_initialized ~max_message_size:size reader writer
      [ "Sec-WebSocket-Extensions", "permessage-deflate" ]
      payload text
  in
  let r = Fastws_async.r conn in
  let before = live_bytes () in
  within "the first" (Pipe.values_available r)
  >>= fun _ ->
  Clock_ns.after (Time_ns.Span.of_int_ms 50)
  >>= fun () ->
  let more = live_bytes () - before in
  check bool (sprintf "%d bytes more in memory" more) true (more < 3_000_000);
  within "the others" (Pipe.read_exactly r ~num_values:count)
  >>| fun got ->
  let is_whole m = String.length m = size in
  check bool "all of them" true
    (match got with
     | `Exactly q -> Queue.for_all q ~f:is_whole
     | `Fewer _ | `Eof -> false);
  Fastws_async.close conn
;;

let of_fd bytes =
  Unix.pipe (Info.of_string "from the peer")
  >>| fun (`Reader from_peer, `Writer peer_out) ->
  Writer.write (Writer.create peer_out) bytes;
  Async_uri.Chunk_reader.of_reader (Reader.create from_peer)
;;

let of_strings bytes =
  let strings, from_peer = Pipe.create () in
  Pipe.write_without_pushback from_peer bytes;
  return (Async_uri.Chunk_reader.of_string_pipe strings)
;;

(* A server whose every byte the test chooses. [answer] gets the 101 this client
   expects; the deferred is what the client sent after its request, up to its
   end of file. *)
let raw_server ?(read = Reader.contents) answer =
  let ended = Ivar.create () in
  Tcp.Server.create ~on_handler_error:`Raise Tcp.Where_to_listen.of_port_chosen_by_os
    (fun _ r w ->
       let rec key acc =
         Reader.read_line r
         >>= function
         | `Eof | `Ok "" -> return acc
         | `Ok l ->
           (match String.lsplit2 l ~on:':' with
            | Some (k, v) when String.Caseless.equal k "sec-websocket-key" ->
              key (String.strip v)
            | _ -> key acc)
       in
       key ""
       >>= fun key ->
       answer w
         (sprintf
            "HTTP/1.1 101 Switching Protocols\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Accept: %s\r\n\
             \r\n"
            (Fastws_async.Raw.accept_proof key));
       read r >>| Ivar.fill_if_empty ended)
  >>| fun server -> server, Ivar.read ended
;;

let connect ?timeout server =
  Fastws_async.connect_or_error ?timeout payload text (url server "/")
;;

(* It used to spin on the first half, at 100% of a processor, for ever. *)
let split_answer () =
  raw_server (fun w answer ->
    let half = String.length answer / 2 in
    Writer.write w (String.prefix answer half);
    Clock_ns.after (Time_ns.Span.of_int_ms 50)
    >>> fun () -> Writer.write w (String.drop_prefix answer half ^ "\x81\x02hi"))
  >>= fun (server, _) ->
  within "the connection" (connect server)
  >>| ok_exn
  >>= fun conn ->
  within "the message" (Pipe.read (Fastws_async.r conn))
  >>= fun got ->
  check bool "the first message is not lost" true (Poly.equal got (`Ok "hi"));
  Fastws_async.close conn;
  Tcp.Server.close server
;;

(* Whether a client takes this answer to its offer of compression. *)
let takes_compression ?extensions value =
  raw_server (fun w answer ->
    Writer.write w
      (String.chop_suffix_exn answer ~suffix:"\r\n"
       ^ sprintf "Sec-WebSocket-Extensions: %s\r\n\r\n" value))
  >>= fun (server, _) ->
  Fastws_async.connect_or_error ?extensions payload text (url server "/")
  >>= fun result ->
  Result.iter result ~f:Fastws_async.close;
  Tcp.Server.close server >>| fun () -> Or_error.is_ok result
;;

(* The offer that counts is the one on the wire. *)
let limited_offer () =
  let extensions = [ "permessage-deflate", None; "server_max_window_bits", Some "10" ] in
  Deferred.List.iter ~how:`Sequential
    [ "permessage-deflate; server_max_window_bits=9", true
    ; "permessage-deflate; server_max_window_bits=10", true
    ; "permessage-deflate; server_max_window_bits=12", false
    ; "permessage-deflate", false
    ]
    ~f:(fun (value, expected) ->
      takes_compression ~extensions value >>| check bool value expected)
;;

(* A server must not limit a window that the client did not offer to limit. Some do,
   and it costs nothing to respect. *)
let unoffered_window () =
  Deferred.List.iter ~how:`Sequential [ "15"; "9" ] ~f:(fun bits ->
    let value = "permessage-deflate; client_max_window_bits=" ^ bits in
    takes_compression value >>| check bool value true)
;;

(* A sender that puts its lists together from parts leaves some empty, or splits
   Sec-WebSocket-Extensions across header lines (RFC 6455, section 9.1). *)
let empty_elements () =
  Deferred.List.iter ~how:`Sequential
    [ "permessage-deflate;"; "permessage-deflate,"; ", permessage-deflate ; "; "" ]
    ~f:(fun value -> takes_compression value >>| check bool (sprintf "%S" value) true)
  >>= fun () ->
  raw_server (fun w answer ->
    Writer.write w
      (String.chop_suffix_exn answer ~suffix:"\r\n"
       ^ "Sec-WebSocket-Extensions:\r\nSec-WebSocket-Extensions: permessage-deflate\r\n\r\n"))
  >>= fun (server, _) ->
  Fastws_async.connect_or_error payload text (url server "/")
  >>= fun result ->
  Result.iter result ~f:Fastws_async.close;
  Tcp.Server.close server
  >>| fun () -> check bool "multiple Sec-WebSocket-Extensions lines" true (Or_error.is_ok result)
;;

(* Quoted parameters with commas or semicolons do not break extension parsing. *)
let quoted_extension_params () =
  let headers =
    
      [ "Sec-WebSocket-Extensions"
      , {|x-other; p="a,b;c", permessage-deflate; server_max_window_bits="10"|}
      ]
  in
  let exts = Fastws_async.Raw.get_extensions headers in
  check int "two extensions" 2 (List.length exts);
  check (option (list (pair string (option string))))
    "permessage-deflate accepted"
    (Some [ "server_max_window_bits", Some "10" ])
    (Fastws_async__.Permessage_deflate.accept exts);
  Deferred.unit
;;

(* The peer accepts the TCP connection and says nothing, not even for TLS. *)
let timeout_of_any_step () =
  Tcp.Server.create ~on_handler_error:`Raise Tcp.Where_to_listen.of_port_chosen_by_os
    (fun _ r _ -> Reader.contents r |> Deferred.ignore_m)
  >>= fun server ->
  let timeout = Time_ns.Span.of_int_ms 50 in
  Deferred.List.iter ~how:`Sequential [ "ws"; "wss" ] ~f:(fun scheme ->
    let uri = Uri.with_scheme (url server "/") (Some scheme) in
    Fastws_async.connect_or_result ~timeout payload text uri
    >>| function
    | Error `Timeout -> ()
    | Error e -> failf "%s: %s" scheme (Error.to_string_hum (Fastws_async.Raw.to_error e))
    | Ok _ -> failf "%s: connected" scheme)
  >>= fun () -> Tcp.Server.close server
;;

let host_header () =
  let host_for uri =
    Unix.pipe (Info.of_string "answer")
    >>= fun (`Reader answer, `Writer _) ->
    Unix.pipe (Info.of_string "request")
    >>= fun (`Reader request, `Writer to_server) ->
    let r = Async_uri.Chunk_reader.of_reader (Reader.create answer) in
    let timeout = Time_ns.Span.of_int_ms 10 in
    Fastws_async.connect ~timeout uri r (Writer.create to_server) payload text
    |> Deferred.ignore_m
    |> don't_wait_for;
    Reader.contents (Reader.create request)
    >>| fun head ->
    String.split_lines head |> List.find_map ~f:(String.chop_prefix ~prefix:"Host: ")
  in
  Deferred.List.iter ~how:`Sequential
    [ "ws://x.example/", "x.example"
    ; "ws://x.example:8080/", "x.example:8080"
    ; "ws://x.example:80/", "x.example"
    ; "wss://x.example:443/", "x.example"
    ; "wss://x.example:80/", "x.example:80"
    ; "ws://[::1]/", "[::1]"
    ; "ws://[::1]:8080/", "[::1]:8080"
    ]
    ~f:(fun (uri, expected) ->
      host_for (Uri.of_string uri) >>| check (option string) uri (Some expected))
;;

(* What the peer sends right behind its answer reaches the functions given after the
   connection has reached its caller, whichever way it was made. *)
let caller_comes_first () =
  raw_server (fun w answer -> Writer.write w (answer ^ "\x81\x01m\x88\x00"))
  >>= fun (server, _) ->
  let url = url server "/" in
  let timeout = Time_ns.Span.of_int_sec 2 in
  let check_with what connect =
    let called = ref false in
    let of_frame frame =
      called := true;
      payload frame
    in
    connect ~of_frame ~on_close:(fun _ -> called := true)
    >>= fun conn ->
    check bool what false !called;
    within what (Pipe.to_list (Fastws_async.r conn))
    >>| fun got -> check (list string) what [ "m" ] got
  in
  let ok_exn result = Result.map_error result ~f:Fastws_async.Raw.to_error |> ok_exn in
  check_with "connect" (fun ~of_frame ~on_close ->
    Async_uri.Chunked.connect url
    >>= fun { r; w; _ } -> Fastws_async.connect ~on_close url r w of_frame text >>| ok_exn)
  >>= fun () ->
  check_with "connect_or_result" (fun ~of_frame ~on_close ->
    Fastws_async.connect_or_result ~on_close of_frame text url >>| ok_exn)
  >>= fun () ->
  check_with "with a timeout" (fun ~of_frame ~on_close ->
    Fastws_async.connect_or_result ~timeout ~on_close of_frame text url >>| ok_exn)
  >>= fun () ->
  check_with "connect_or_error" (fun ~of_frame ~on_close ->
    Fastws_async.connect_or_error ~timeout ~on_close of_frame text url >>| Or_error.ok_exn)
  >>= fun () -> Tcp.Server.close server
;;

(* What a client may get instead of an answer. All are errors, none raises, and
   none leaves its socket behind. *)
let bad_answers () =
  let timeout = Time_ns.Span.of_int_ms 200 in
  Deferred.List.iter ~how:`Parallel
    [ ("nothing", fun _ -> "")
    ; ("half of it", fun a -> String.prefix a 40)
    ; ("junk", fun _ -> "junk\r\n\r\n")
    ; ("a refusal", fun _ -> "HTTP/1.1 403 Forbidden\r\n\r\njunk")
    ; ("a status out of range", fun _ -> "HTTP/1.1 9999 X\r\n\r\n")
    ; ( "a status in hexadecimal"
      , fun a -> String.substr_replace_first a ~pattern:"101" ~with_:"0x65" )
    ; ("an endless head", fun _ -> "HTTP/1.1 101 X\r\nX: " ^ String.make 100_000 'x')
    ; ( "compression answered wrong"
      , fun a ->
          String.chop_suffix_exn a ~suffix:"\r\n"
          ^ "Sec-WebSocket-Extensions: permessage-deflate; x\r\n\r\n" )
    ; ( "the proof twice"
      , fun a ->
          let proof =
            List.find_exn (String.split_lines a)
              ~f:(String.is_prefix ~prefix:"Sec-WebSocket-Accept:")
          in
          String.chop_suffix_exn a ~suffix:"\r\n" ^ proof ^ "\r\n\r\n" )
    ; ( "a wrong proof before the right one"
      , fun a ->
          let proof =
            List.find_exn (String.split_lines a)
              ~f:(String.is_prefix ~prefix:"Sec-WebSocket-Accept:")
          in
          String.substr_replace_first a ~pattern:proof
            ~with_:("Sec-WebSocket-Accept: WRONG\r\n" ^ proof) )
    ; ( "two offered protocols"
      , fun a ->
          String.chop_suffix_exn a ~suffix:"\r\n"
          ^ "Sec-WebSocket-Protocol: a\r\nSec-WebSocket-Protocol: b\r\n\r\n" )
    ; ( "a subprotocol not offered"
      , fun a ->
          String.chop_suffix_exn a ~suffix:"\r\n" ^ "Sec-WebSocket-Protocol: x\r\n\r\n" )
    ]
    ~f:(fun (what, f) ->
      raw_server (fun w answer -> Writer.write w (f answer))
      >>= fun (server, ended) ->
      within what
        (Fastws_async.connect_or_error ~timeout ~protocols:[ "a"; "b" ] payload text
           (url server "/"))
      >>= fun result ->
      Result.iter result ~f:Fastws_async.close;
      check bool what true (Or_error.is_error result);
      within (what ^ ": the end of its socket") ended
      >>= fun (_ : string) -> Tcp.Server.close server)
;;

(* Masked frames, in the clear: how many texts, and whether a Close is last. *)
let count_frames bytes =
  let rec go pos texts =
    match Char.to_int bytes.[pos] land 0xf with
    | 8 -> texts, pos + 6 = String.length bytes
    | _ -> go (pos + 6 + (Char.to_int bytes.[pos + 1] land 0x7f)) (texts + 1)
    | exception _ -> texts, false
  in
  go 0 0
;;

(* A peer that hangs up as soon as it has the Close frame, [Reader.contents]
   being one that never does. *)
let until_close r =
  let bytes = Bytes.create ((1000 * (6 + String.length "message")) + 6) in
  Reader.really_read r bytes
  >>| function
  | `Ok -> Bytes.to_string bytes
  | `Eof len -> Bytes.To_string.sub bytes ~pos:0 ~len
;;

(* All that was written before the close used to be lost past what fitted in one
   Async cycle, and the Close frame always was. *)
let close_flushes ?read how () =
  raw_server ?read (fun w answer -> Writer.write w answer)
  >>= fun (server, ended) ->
  Fastws_async.connect_or_error ~extensions:[] payload text (url server "/")
  >>| ok_exn
  >>= fun conn ->
  for _ = 1 to 1000 do
    Pipe.write_without_pushback (Fastws_async.w conn) "message"
  done;
  how conn;
  within ~sec:8 "the end" ended
  >>= fun bytes ->
  check (pair int bool) "everything, then a Close" (1000, true) (count_frames bytes);
  Tcp.Server.close server
;;

(* The write system calls of this process so far, where the kernel counts them. *)
let write_calls () =
  Option.try_with (fun () ->
    In_channel.read_lines "/proc/self/io"
    |> List.find_map_exn ~f:(String.chop_prefix ~prefix:"syscw: ")
    |> Int.of_string)
  |> Option.value ~default:0
;;

(* Messages written together leave together. Each used to take a system call of
   its own. *)
let burst_is_sent_together () =
  let before = write_calls () in
  close_flushes ~read:until_close Fastws_async.close ()
  >>| fun () ->
  let calls = write_calls () - before in
  check bool (sprintf "1000 messages in %d system calls" calls) true (calls < 100)
;;

(* The Close frame of the peer used to throw away what the user had not read. *)
let unread_messages_survive ending () =
  let message = "\x81\x01m" in
  raw_server (fun w answer ->
    Writer.write w answer;
    for _ = 1 to 1000 do
      Writer.write w message
    done;
    match ending with
    | `Close -> Writer.write w "\x88\x00"
    | `Eof -> don't_wait_for (Writer.close w))
  >>= fun (server, _) ->
  connect server
  >>| ok_exn
  >>= fun conn ->
  let slow = ref 0 in
  let f _ =
    incr slow;
    if !slow % 100 = 0 then Clock_ns.after (Time_ns.Span.of_int_ms 5) else Deferred.unit
  in
  within "the end of file" (Pipe.iter (Fastws_async.r conn) ~f)
  >>= fun () ->
  check int "all of them" 1000 !slow;
  within "the writer's end" (Pipe.closed (Fastws_async.w conn))
  >>= fun () -> Tcp.Server.close server
;;

(* The peer sends a message and its Close frame, ends its side, and reads on.
   The user is slow to take the message. *)
let peer_half_closes () =
  let fin = Ivar.create () in
  raw_server (fun w answer ->
    Writer.write w (answer ^ "\x81\x01m\x88\x00");
    Writer.flushed w
    >>> fun () ->
    Core_unix.shutdown (Fd.file_descr_exn (Writer.fd w)) ~mode:SHUTDOWN_SEND;
    Ivar.fill_exn fin ())
  >>= fun (server, ended) ->
  connect server
  >>| ok_exn
  >>= fun conn ->
  within "the end of the peer's side" (Ivar.read fin)
  >>= fun () ->
  Clock_ns.after (Time_ns.Span.of_int_ms 50)
  >>= fun () ->
  within "the message" (Pipe.read (Fastws_async.r conn))
  >>= fun got ->
  check bool "the message" true (Poly.equal got (`Ok "m"));
  within "the end of the socket" ended
  >>= fun bytes ->
  check (pair int bool) "no message, one Close" (0, true) (count_frames bytes);
  Tcp.Server.close server
;;

let conversion_failure () =
  raw_server (fun w answer -> Writer.write w (answer ^ "\x81\x01m"))
  >>= fun (server, ended) ->
  let monitor = Monitor.create () in
  let error = Monitor.detach_and_get_next_error monitor in
  Fastws_async.connect_or_error ~monitor (fun _ -> failwith "no") text (url server "/")
  >>| ok_exn
  >>= fun (conn : (string, string) Fastws_async.t) ->
  within "the monitor" error
  >>= fun (_ : exn) ->
  within "the end" (Pipe.closed (Fastws_async.r conn))
  >>= fun () ->
  within "the Close" ended
  >>= fun bytes ->
  check int "a Close frame" 0x88 (Char.to_int bytes.[0]);
  Tcp.Server.close server
;;

(* The peer's answer to our Close is not the peer closing: a caller that takes
   it for a disconnection it did not ask for would be wrong. *)
let own_close_is_not_reported () =
  echo_server ()
  >>= fun (server, _, closed) ->
  let on_close _ = fail "on_close called for our own close" in
  Fastws_async.connect_or_error ~on_close payload text (url server "/")
  >>| ok_exn
  >>= fun conn ->
  Fastws_async.close conn;
  within "the other side's end" (Ivar.read closed)
  >>= fun () ->
  Clock_ns.after (Time_ns.Span.of_int_ms 50) >>= fun () -> Tcp.Server.close server
;;

let on_close_failure () =
  raw_server (fun w answer -> Writer.write w (answer ^ "\x88\x00"))
  >>= fun (server, ended) ->
  let monitor = Monitor.create () in
  let error = Monitor.detach_and_get_next_error monitor in
  let on_close _ = failwith "no" in
  Fastws_async.connect_or_error ~monitor ~on_close payload text (url server "/")
  >>| ok_exn
  >>= fun conn ->
  within "the monitor" error
  >>= fun (_ : exn) ->
  within "the end" (Pipe.closed (Fastws_async.w conn))
  >>= fun () -> within "its socket" ended >>= fun (_ : string) -> Tcp.Server.close server
;;

(* A peer that sends pings and does not read the pongs costs no more than what may
   wait for the socket, and gets an answer to the last one when it reads. *)
let ping_flood () =
  let count = 100_000 in
  let ping i = sprintf "%0125d" i in
  let reads = Ivar.create () in
  raw_server
    ~read:(fun r -> Ivar.read reads >>= fun () -> Reader.contents r)
    (fun w answer ->
       Writer.write w answer;
       for i = 1 to count do
         Writer.write w ("\x89\x7d" ^ ping i)
       done;
       Writer.write w "\x81\x04done")
  >>= fun (server, ended) ->
  Async_uri.Chunked.connect (url server "/")
  >>= fun { r; w; _ } ->
  Fastws_async.connect (url server "/") r w payload text
  |> Fastws_async.Raw.to_or_error
  >>| ok_exn
  >>= fun conn ->
  within "all the pings" (Pipe.read (Fastws_async.r conn))
  >>= fun (_ : [ `Ok of string | `Eof ]) ->
  check bool "little waits" true (Writer.bytes_to_write w < 70_000);
  Ivar.fill_exn reads ();
  Writer.flushed w
  >>= fun () ->
  Writer.close w
  >>= fun () ->
  within "the pongs" ended
  >>= fun bytes ->
  let size = 6 + 125 in
  let last = String.suffix bytes size in
  let pong = Bytes.of_string (String.drop_prefix last 6) in
  Fastws.Mask.apply (String.sub last ~pos:2 ~len:4) ~offset:0 pong ~pos:0 ~len:125;
  check string "the last ping is answered" (ping count) (Bytes.to_string pong);
  check bool "the others not all" true (String.length bytes < count * size);
  Tcp.Server.close server
;;

(* What a function given starts, and fails later, is the business of whoever made
   the connection, which goes on. *)
let late_failure () =
  raw_server (fun w answer -> Writer.write w (answer ^ "\x8a\x00"))
  >>= fun (server, _) ->
  let monitor = Monitor.create () in
  let error = Monitor.detach_and_get_next_error monitor in
  let on_pong _ =
    Clock_ns.after (Time_ns.Span.of_int_ms 5) >>> fun () -> failwith "later"
  in
  Scheduler.within' ~monitor (fun () ->
    Fastws_async.connect_or_error ~on_pong payload text (url server "/"))
  >>| ok_exn
  >>= fun conn ->
  within "the monitor" error
  >>= fun (_ : exn) ->
  Clock_ns.after (Time_ns.Span.of_int_ms 50)
  >>= fun () ->
  check bool "the connection goes on" false (Pipe.is_closed (Fastws_async.r conn));
  Fastws_async.close conn;
  Tcp.Server.close server
;;

let handler_says_goodbye () =
  Fastws_async.Server.serve Tcp.Where_to_listen.of_port_chosen_by_os payload text
    (fun _ _ conn ->
       for i = 1 to 100 do
         Pipe.write_without_pushback (Fastws_async.w conn) (Int.to_string i)
       done;
       Deferred.unit)
  >>= fun server ->
  let closed = Ivar.create () in
  Fastws_async.connect_or_error ~on_close:(Ivar.fill_exn closed) payload text
    (url server "/")
  >>| ok_exn
  >>= fun conn ->
  within "the messages" (Pipe.to_list (Fastws_async.r conn))
  >>= fun got ->
  check int "all it wrote" 100 (List.length got);
  within "the Close" (Ivar.read closed) >>= fun _ -> Tcp.Server.close server
;;

let sending_failure () =
  echo_server ()
  >>= fun (server, _, closed) ->
  let monitor = Monitor.create () in
  let error = Monitor.detach_and_get_next_error monitor in
  let to_frame m = if String.equal m "bad" then failwith "no" else text m in
  Async_uri.Chunked.connect (url server "/")
  >>= fun { r; w; _ } ->
  Fastws_async.connect ~monitor (url server "/") r w payload to_frame
  |> Fastws_async.Raw.to_or_error
  >>| ok_exn
  >>= fun conn ->
  List.iter [ "good"; "bad"; "late" ]
    ~f:(Pipe.write_without_pushback (Fastws_async.w conn));
  within "the monitor" error
  >>= fun (_ : exn) ->
  within "the end" (Pipe.to_list (Fastws_async.r conn))
  >>= fun echoed ->
  check bool "nothing after it" false (List.mem echoed "late" ~equal:String.equal);
  within "the other side's end" (Ivar.read closed) >>= fun () -> Tcp.Server.close server
;;

(* Compression fails when zlib has no memory left. Here its stream is closed. *)
let compression_failure () =
  let module Deflate = Fastws_async__.Permessage_deflate in
  let deflate = Deflate.of_params `Client [] |> Result.ok_or_failwith in
  ignore (Deflate.compress deflate "first" : string);
  Deflate.close deflate;
  let strings, from_peer = Pipe.create () in
  Writer.of_pipe (Info.of_string "sink") (snd (Pipe.create ()))
  >>= fun (writer, _) ->
  let monitor = Monitor.create () in
  let error = Monitor.detach_and_get_next_error monitor in
  let r, w =
    Fastws_async__.Connection.create ~src:Logs.default ~monitor ~deflate
      ~max_message_size:1_000 ~role:`Client ~of_frame:payload ~to_frame:text
      (Async_uri.Chunk_reader.of_string_pipe strings)
      writer
  in
  Pipe.write_without_pushback w "bad";
  within "the monitor" error
  >>= fun (_ : exn) ->
  within "the end" (Pipe.closed r) >>| fun () -> Pipe.close from_peer
;;

let user_writes_a_close () =
  Fastws_async.Server.serve Tcp.Where_to_listen.of_port_chosen_by_os payload Fn.id
    (fun _ _ conn ->
       let w = Fastws_async.w conn in
       Pipe.write_without_pushback w (text "one");
       Pipe.write_without_pushback w
         (Fastws.Frame.String.close ~status:(Fastws.Status.GoingAway, None) ());
       Pipe.closed w)
  >>= fun server ->
  let closed = Ivar.create () in
  Fastws_async.connect_or_error ~on_close:(Ivar.fill_exn closed) payload text
    (url server "/")
  >>| ok_exn
  >>= fun conn ->
  within "the messages" (Pipe.to_list (Fastws_async.r conn))
  >>= fun got ->
  check (list string) "what came before" [ "one" ] got;
  within "the Close" (Ivar.read closed)
  >>= fun { code; _ } ->
  check (option int) "with its status" (Some 1001) code;
  Tcp.Server.close server
;;

(* The handler above ends when [w] closes, not when the peer has answered. *)
let user_close_ends_the_writer () =
  let ended = Ivar.create () in
  Fastws_async.Server.serve Tcp.Where_to_listen.of_port_chosen_by_os payload Fn.id
    (fun _ _ conn ->
       let w = Fastws_async.w conn in
       Pipe.write_without_pushback w (Fastws.Frame.String.close ());
       Pipe.closed w >>| Ivar.fill_if_empty ended)
  >>= fun server ->
  Tcp.connect
    (Tcp.Where_to_connect.of_host_and_port
       (Host_and_port.create ~host:"127.0.0.1" ~port:(Tcp.Server.listening_on server)))
  >>= fun (_, _, w) ->
  Writer.write w (upgrade ());
  within "the end of w" (Ivar.read ended)
  >>= fun () -> Writer.close w >>= fun () -> Tcp.Server.close server
;;

(* The peer broke the protocol, and the user closes before having read what came
   first: the peer is still told why. *)
let verdict_is_kept () =
  Fastws_async.Server.serve Tcp.Where_to_listen.of_port_chosen_by_os payload text
    (fun _ _ (_ : (string, string) Fastws_async.t) ->
       Clock_ns.after (Time_ns.Span.of_int_ms 100))
  >>= fun server ->
  Tcp.connect
    (Tcp.Where_to_connect.of_host_and_port
       (Host_and_port.create ~host:"127.0.0.1" ~port:(Tcp.Server.listening_on server)))
  >>= fun (_, r, w) ->
  let masked = "\x81\x81\x00\x00\x00\x00a"
  and unmasked = "\x81\x01a" in
  Writer.write w (upgrade () ^ masked ^ unmasked);
  within "the end" (Reader.contents r)
  >>= fun got ->
  check bool "1002" true (String.is_substring got ~substring:"\x03\xea");
  Tcp.Server.close server
;;

(* Five seconds in all, though there are two limits on the way: the peer's answer
   to our Close frame, and what is left to write. *)
let peer_reads_nothing () =
  raw_server ~read:(fun _ -> Deferred.never ()) (fun w answer -> Writer.write w answer)
  >>= fun (server, _) ->
  connect server
  >>| ok_exn
  >>= fun conn ->
  let { Fastws_async.socket; _ } = Option.value_exn (Fastws_async.transport conn) in
  Pipe.write_without_pushback (Fastws_async.w conn) (String.make 30_000_000 'x');
  Fastws_async.close conn;
  within ~sec:7 "the end of the socket" (Fd.close_finished (Socket.fd socket))
  >>= fun () -> Tcp.Server.close server
;;

(* A server's connection over two pipes, and the
   peer's ends of them. *)
let over_pipes to_frame =
  Unix.pipe (Info.of_string "from the peer")
  >>= fun (`Reader from_peer, `Writer peer_out) ->
  Unix.pipe (Info.of_string "to the peer")
  >>| fun (`Reader peer_in, `Writer to_peer) ->
  let r = Reader.create from_peer in
  let conn =
    Fastws_async.of_initialized
      (Async_uri.Chunk_reader.of_reader r)
      (Writer.create to_peer) [] payload to_frame
  in
  conn, r, Reader.create peer_in, Writer.create peer_out
;;

let flush_after_close () =
  over_pipes Fn.id
  >>= fun (conn, _, peer_in, peer_out) ->
  let w = Fastws_async.w conn in
  Pipe.write_without_pushback w (Fastws.Frame.String.close ());
  Pipe.write_without_pushback w (text "too late");
  within "the batch" (Pipe.downstream_flushed w)
  >>= fun result ->
  Writer.close peer_out
  >>= fun () ->
  within "the close" (Reader.contents peer_in)
  >>= fun wire ->
  check string "only the Close" "\x88\x00" wire;
  check bool "the tail was dropped" true (Poly.equal result `Reader_closed);
  Reader.close peer_in
;;

(* A flush is about what was written before it, whatever comes behind. The messages
   that are read together used to share one answer: that of the last. *)
let flush_before_close () =
  over_pipes Fn.id
  >>= fun (conn, _, peer_in, peer_out) ->
  let w = Fastws_async.w conn in
  let check_flush what expected flush =
    within what flush
    >>| fun result ->
    let to_string = function
      | `Ok -> "flushed"
      | `Reader_closed -> "closed"
    in
    check string what expected (to_string result)
  in
  Pipe.write_without_pushback w (text "one");
  let of_one = Pipe.downstream_flushed w in
  Pipe.write_without_pushback w (Fastws.Frame.String.close ());
  let of_close = Pipe.downstream_flushed w in
  Pipe.write_without_pushback w (text "too late");
  let of_all = Pipe.downstream_flushed w in
  within "the end of w" (Pipe.closed w)
  >>= fun () ->
  let once_closed = Pipe.downstream_flushed w in
  check_flush "a message before the Close" "flushed" of_one
  >>= fun () ->
  check_flush "the Close" "flushed" of_close
  >>= fun () ->
  check_flush "a message behind it" "closed" of_all
  >>= fun () ->
  check_flush "asked once w is closed" "closed" once_closed
  >>= fun () ->
  check_flush "asked once the Close is out" "closed" (Pipe.downstream_flushed w)
  >>= fun () ->
  Writer.close peer_out
  >>= fun () ->
  within "the end" (Reader.contents peer_in)
  >>= fun wire ->
  check string "on the wire" "\x81\x03one\x88\x00" wire;
  Reader.close peer_in
;;

(* A flush of [w] that the socket did not take whole used to count as one, when what
   was left was too little to wait for before writing more. *)
let failed_flush size () =
  over_pipes text
  >>= fun (conn, _, peer_in, peer_out) ->
  let w = Fastws_async.w conn in
  let flush what =
    within what (Pipe.downstream_flushed w)
    >>| function
    | `Ok -> "flushed"
    | `Reader_closed -> "closed"
  in
  Pipe.write_without_pushback w (String.make 64_000 'x');
  flush "what a pipe can hold"
  >>= fun first ->
  check string "a pipe that is not read holds it" "flushed" first;
  Pipe.write_without_pushback w (String.make size 'x');
  let second = flush "the rest" in
  Clock_ns.after (Time_ns.Span.of_int_ms 20)
  >>= fun () ->
  Reader.close peer_in
  >>= fun () ->
  second
  >>= fun second ->
  check string "the peer is gone with it" "closed" second;
  Writer.close peer_out
;;

(* A connection that has ended is no more, nor what the functions given to it knew:
   no timer waits for five seconds, or for the first ping, to forget them. *)
let ended_is_forgotten ?hb ?(keep_w = false) () =
  let held = ref [] in
  let known = Stdlib.Weak.create 10 in
  let connect_once i =
    Unix.pipe (Info.of_string "from the peer")
    >>= fun (`Reader from_peer, `Writer peer_out) ->
    Writer.of_pipe (Info.of_string "sink") (snd (Pipe.create ()))
    >>= fun (writer, _) ->
    let knows = Bytes.create 1_000 in
    Stdlib.Weak.set known i (Some knows);
    let conn =
      Fastws_async.of_initialized ?hb
        ~on_close:(fun _ -> Bytes.set knows 0 'x')
        (Async_uri.Chunk_reader.of_reader (Reader.create from_peer))
        writer [] payload text
    in
    if keep_w then held := Fastws_async.w conn :: !held;
    Unix.close peer_out
    >>= fun () ->
    within "the end" (Pipe.closed (Fastws_async.w conn))
    >>= fun () -> within "the end of the writer" (Writer.close_finished writer)
  in
  Deferred.List.iter ~how:`Sequential (List.init 10 ~f:Fn.id) ~f:connect_once
  >>= fun () ->
  Clock_ns.after (Time_ns.Span.of_int_ms 100)
  >>| fun () ->
  Gc.full_major ();
  Gc.full_major ();
  check bool "the old handles are closed" true (List.for_all !held ~f:Pipe.is_closed);
  check int "still there" 0 (List.count (List.range 0 10) ~f:(Stdlib.Weak.check known))
;;

(* An unread message at peer close may outlive the connection. *)
let keeping_an_unread_message () =
  let known = Stdlib.Weak.create 1 in
  let connect () =
    let strings, from_peer = Pipe.create () in
    Writer.of_pipe (Info.of_string "sink") (snd (Pipe.create ()))
    >>= fun (writer, _) ->
    let mark = Bytes.create 1_000 in
    Stdlib.Weak.set known 0 (Some mark);
    let conn =
      Fastws_async.of_initialized
        ~on_pong:(fun _ -> Bytes.set mark 0 'x')
        (Async_uri.Chunk_reader.of_string_pipe strings)
        writer [] payload text
    in
    let frame op s =
      let header = Fastws.Header.create ~mask:"abcd" ~length:(String.length s) op in
      Fastws.Frame.to_bytes { header; payload = s } |> Bytes.to_string
    in
    Pipe.write_without_pushback from_peer (frame Text "a" ^ frame Close "");
    Pipe.close from_peer;
    within "the writer closed" (Writer.close_finished writer)
    >>| fun () -> Fastws_async.r conn
  in
  connect ()
  >>= fun r ->
  Clock_ns.after (Time_ns.Span.of_int_ms 100)
  >>= fun () ->
  Gc.full_major ();
  Gc.full_major ();
  check bool "callback released" false (Stdlib.Weak.check known 0);
  Pipe.to_list r >>| check (list string) "last message" [ "a" ]
;;

(* Pong does not fire after local close, and closing [w] inside [of_frame] suppresses
   [on_close] for a Close frame in the same chunk. *)
let post_close_callbacks_suppressed () =
  let strings, from_peer = Pipe.create () in
  Writer.of_pipe (Info.of_string "sink") (snd (Pipe.create ()))
  >>= fun (writer, _) ->
  let on_pong_calls = ref 0 in
  let conn =
    Fastws_async.of_initialized
      ~on_pong:(fun _ -> incr on_pong_calls)
      (Async_uri.Chunk_reader.of_string_pipe strings)
      writer [] payload text
  in
  Scheduler.yield ()
  >>= fun () ->
  Fastws_async.close conn;
  let key = "\x01\x02\x03\x04" in
  let mk op s =
    Fastws.Frame.to_bytes
      { header = Fastws.Header.create ~mask:key ~length:(String.length s) op; payload = s }
    |> Bytes.to_string
  in
  Pipe.write_without_pushback from_peer (mk Pong "");
  Clock_ns.after (Time_ns.Span.of_int_ms 50)
  >>= fun () ->
  check int "no on_pong after close" 0 !on_pong_calls;
  Pipe.close from_peer;
  (* Closing [w] inside [of_frame] when [Text; Close] arrive in the same chunk. *)
  let strings2, from_peer2 = Pipe.create () in
  Writer.of_pipe (Info.of_string "sink2") (snd (Pipe.create ()))
  >>= fun (writer2, _) ->
  let on_close_calls = ref 0 in
  let conn_ref = ref None in
  let of_frame fr =
    Option.iter !conn_ref ~f:(fun c -> Pipe.close (Fastws_async.w c));
    payload fr
  in
  let conn2 =
    Fastws_async.of_initialized
      ~on_close:(fun _ -> incr on_close_calls)
      (Async_uri.Chunk_reader.of_string_pipe strings2)
      writer2 [] of_frame text
  in
  conn_ref := Some conn2;
  Scheduler.yield ()
  >>= fun () ->
  Pipe.write_without_pushback from_peer2 (mk Text "hi" ^ mk Close "");
  Clock_ns.after (Time_ns.Span.of_int_ms 50)
  >>| fun () ->
  check int "no on_close when of_frame closed w" 0 !on_close_calls;
  Pipe.close from_peer2
;;

(* Invalid header names and unoffered subprotocols are refused with 500. *)
let bad_server_upgrade_choices () =
  Fastws_async.Server.serve
    ~extra_headers:[ "Bad Name", "1" ]
    Tcp.Where_to_listen.of_port_chosen_by_os payload text
    (fun _ _ _ -> Deferred.unit)
  >>= fun server1 ->
  status server1 (upgrade ())
  >>= fun line1 ->
  check string "invalid header name" "HTTP/1.1 500 Internal Server Error" line1;
  Tcp.Server.close server1
  >>= fun () ->
  Fastws_async.Server.serve
    ~protocol:(fun _ -> Some "unoffered")
    Tcp.Where_to_listen.of_port_chosen_by_os payload text
    (fun _ _ _ -> Deferred.unit)
  >>= fun server2 ->
  status server2 (upgrade ~extra:"Sec-WebSocket-Protocol: chat\r\n" ())
  >>= fun line2 ->
  check string "unoffered subprotocol" "HTTP/1.1 500 Internal Server Error" line2;
  Tcp.Server.close server2
;;

let invalid_connection_args () =
  let strings, _ = Pipe.create () in
  Writer.of_pipe (Info.of_string "sink") (snd (Pipe.create ()))
  >>| fun (writer, _) ->
  let mk ?hb ?max_idle ?max_message_size () =
    ignore
      (Fastws_async.of_initialized ?hb ?max_idle ?max_message_size
         (Async_uri.Chunk_reader.of_string_pipe strings)
         writer [] payload text)
  in
  check_raises "negative max_message_size"
    (Invalid_argument "Fastws_async: max_message_size must be non-negative")
    (fun () -> mk ~max_message_size:(-1) ());
  check_raises "zero hb"
    (Invalid_argument "Fastws_async: hb must be positive")
    (fun () -> mk ~hb:Time_ns.Span.zero ());
  check_raises "zero max_idle"
    (Invalid_argument "Fastws_async: max_idle must be positive")
    (fun () -> mk ~max_idle:Time_ns.Span.zero ())
;;

(* An option that cannot be is the caller's mistake, and the peer hears nothing of
   it: it used to be found once the handshake was done. *)
let invalid_options_come_first () =
  let zero = Time_ns.Span.zero in
  Deferred.List.iter ~how:`Sequential
    [ "hb must be positive", Some zero, None, None
    ; "max_idle must be positive", None, Some zero, None
    ; "max_message_size must be non-negative", None, None, Some (-1)
    ]
    ~f:(fun (why, hb, max_idle, max_message_size) ->
      let why = "Fastws_async: " ^ why in
      let raises what f =
        check_raises (what ^ ": " ^ why) (Invalid_argument why) (fun () ->
          don't_wait_for (Deferred.ignore_m (f ())))
      in
      raises "serve" (fun () ->
        Fastws_async.Server.serve ?hb ?max_idle ?max_message_size
          Tcp.Where_to_listen.of_port_chosen_by_os payload text (fun _ _ _ ->
          Deferred.unit));
      Unix.pipe (Info.of_string "from the peer")
      >>= fun (`Reader from_peer, `Writer peer_out) ->
      Unix.pipe (Info.of_string "to the peer")
      >>= fun (`Reader peer_in, `Writer to_peer) ->
      let r = Reader.create from_peer
      and w = Writer.create to_peer
      and peer_out = Writer.create peer_out in
      Writer.write peer_out (upgrade ());
      raises "accept" (fun () ->
        Fastws_async.Server.accept ?hb ?max_idle ?max_message_size r w payload text);
      let url = Uri.of_string "ws://localhost/" in
      raises "connect" (fun () ->
        Fastws_async.connect ?hb ?max_idle ?max_message_size url
          (Async_uri.Chunk_reader.of_reader r)
          w payload text);
      check bool "the caller keeps its writer" true (Writer.is_open w);
      Writer.close w
      >>= fun () ->
      within "what the peer gets" (Reader.contents (Reader.create peer_in))
      >>= fun wire ->
      check string "nothing" "" wire;
      Writer.close peer_out
      >>= fun () ->
      Reader.close r
      >>= fun () ->
      let connections = ref 0 in
      raw_server (fun w answer ->
        incr connections;
        Writer.write w answer)
      >>= fun (server, _) ->
      within "connect_or_error"
        (Fastws_async.connect_or_error ?hb ?max_idle ?max_message_size payload text
           (Uri.with_port url (Some (Tcp.Server.listening_on server))))
      >>= fun result ->
      check bool "an error" true (Or_error.is_error result);
      check int "and no connection" 0 !connections;
      Tcp.Server.close server)
;;

(* The end of the writer does not end such a reader. A peer that keeps its side
   open kept ours, for ever. *)
let separate_reader () =
  over_pipes text
  >>= fun (conn, r, peer_in, peer_out) ->
  Writer.write peer_out "\x88\x80\x00\x00\x00\x00";
  within "the end of r" (Pipe.closed (Fastws_async.r conn))
  >>= fun () ->
  within "the end of the reader" (Reader.close_finished r)
  >>= fun () -> Writer.close peer_out >>= fun () -> Reader.close peer_in
;;

(* The peer's Close comes before ours is out, and its payload of one byte is not
   valid: it is not to be sent back. *)
let close_crosses_an_invalid_one () =
  over_pipes text
  >>= fun (conn, _, peer_in, peer_out) ->
  Pipe.write_without_pushback (Fastws_async.w conn) (String.make 300_000 'x');
  Pipe.write_without_pushback (Fastws_async.w conn) "y";
  Fastws_async.close conn;
  Writer.write peer_out "\x88\x81\x00\x00\x00\x00Z";
  Clock_ns.after (Time_ns.Span.of_int_ms 50)
  >>= fun () ->
  within "the end" (Reader.contents peer_in)
  >>= fun sent ->
  check string "a Close of our own" "\x88\x00" (String.suffix sent 2);
  Writer.close peer_out
;;

(* What [to_frame] starts is not the connection's: its failure goes to whoever made
   the connection, which goes on. *)
let late_failure_of_to_frame () =
  let monitor = Monitor.create () in
  let failure = Monitor.detach_and_get_next_error monitor in
  let to_frame m =
    (Clock_ns.after (Time_ns.Span.of_int_ms 1) >>> fun () -> failwith "late");
    text m
  in
  Scheduler.within' ~monitor (fun () -> over_pipes to_frame)
  >>= fun (conn, _, peer_in, peer_out) ->
  Pipe.write_without_pushback (Fastws_async.w conn) "m";
  within "the failure" failure
  >>= fun (_ : exn) ->
  Scheduler.yield_until_no_jobs_remain ()
  >>= fun () ->
  check bool "goes on" false (Pipe.is_closed (Fastws_async.w conn));
  Writer.write peer_out "\x88\x80\x00\x00\x00\x00";
  within "the end" (Reader.contents peer_in)
  >>= fun sent ->
  check string "one message, one Close" "\x81\x01m\x88\x00" sent;
  Writer.close peer_out
;;

(* A header the application got wrong: the client is told, and so is the
   application. *)
let unwritable_answer () =
  let refused = Ivar.create () in
  Fastws_async.Server.serve
    ~extra_headers:[ "X", "a\r\nInjected: 1" ]
    ~on_refused:(fun _ e -> Ivar.fill_if_empty refused (Error.to_string_hum e))
    Tcp.Where_to_listen.of_port_chosen_by_os payload text
    (fun _ _ _ -> Deferred.unit)
  >>= fun server ->
  status server (upgrade ())
  >>= fun line ->
  check string "the client" "HTTP/1.1 500 Internal Server Error" line;
  within "the application" (Ivar.read refused)
  >>= fun why ->
  check bool "names the header" true (String.is_substring why ~substring:{|"X"|});
  check bool "not its value" false (String.is_substring why ~substring:"Injected");
  Tcp.Server.close server
;;

(* A token read from a file often ends with a newline. The error goes to the logs of
   the application, where the token must not. *)
let unwritable_credentials () =
  let extra_headers =  [ "Authorization", "Bearer secret\n" ] in
  raw_server (fun w answer -> Writer.write w answer)
  >>= fun (server, _) ->
  within "the refusal"
    (Fastws_async.connect_or_error ~extra_headers payload text (url server "/"))
  >>= fun result ->
  let why =
    match result with
    | Ok _ -> fail "a header with a newline was sent"
    | Error e -> Error.to_string_hum e
  in
  check bool "names the header" true (String.is_substring why ~substring:"Authorization");
  check bool "not its value" false (String.is_substring why ~substring:"secret");
  Tcp.Server.close server
;;

let slow_authorization () =
  Fastws_async.Server.serve ~handshake_timeout:(Time_ns.Span.of_int_ms 100)
    ~authorize:(fun _ -> Deferred.never ())
    Tcp.Where_to_listen.of_port_chosen_by_os payload text
    (fun _ _ _ -> Deferred.unit)
  >>= fun server ->
  within "the refusal" (status server (upgrade ()))
  >>= fun line ->
  check string "told so" "HTTP/1.1 503 Service Unavailable" line;
  Tcp.Server.close server
;;

let direct_echo_round_trip ~deflate () =
  let server_closed = Ivar.create () in
  Fastws_async.Direct.Server.serve
    ~deflate
    ~on_close:(fun c -> Ivar.fill_if_empty server_closed c)
    Tcp.Where_to_listen.of_port_chosen_by_os
    (fun _ _ conn ->
      Fastws_async.Direct.run conn ~on_message:(fun kind buf ~pos ~len ->
        Fastws_async.Direct.send_bigstring conn kind buf ~pos ~len))
  >>= fun server ->
  let pong_seen = Ivar.create () in
  let extensions = if deflate then None else Some [] in
  Fastws_async.Direct.connect_or_error
    ?extensions
    ~on_pong:(fun _ -> Ivar.fill_if_empty pong_seen ())
    (url server "/direct")
  >>| ok_exn
  >>= fun conn ->
  check bool "transport kept" true (Option.is_some (Fastws_async.Direct.transport conn));
  let expected =
    [ Fastws_async.Direct.Text, ""
    ; Text, "hello \xe2\x82\xac"
    ; Binary, String.init 16_384 ~f:(fun i -> Char.of_int_exn (i % 256))
    ; Text, String.make 100_000 'z'
    ]
  in
  let got = Queue.create () in
  let all_received = Ivar.create () in
  let running =
    Fastws_async.Direct.run conn ~on_message:(fun kind buf ~pos ~len ->
      Queue.enqueue got (kind, Bigstring.To_string.sub buf ~pos ~len);
      if Queue.length got = List.length expected then Ivar.fill_if_empty all_received ())
  in
  Fastws_async.Direct.send_ping conn ~payload:"hi" ();
  Fastws_async.Direct.send conn Text "";
  Fastws_async.Direct.send_sub conn Text ("xxhello \xe2\x82\xacyy") ~pos:2 ~len:9;
  let bin = snd (List.nth_exn expected 2) in
  Fastws_async.Direct.send_bytes conn Binary (Bytes.of_string bin) ~pos:0 ~len:(String.length bin);
  let big = Bigstring.of_string (snd (List.nth_exn expected 3)) in
  Fastws_async.Direct.send_bigstring conn Text big ~pos:0 ~len:(Bigstring.length big);
  within "pong" (Ivar.read pong_seen)
  >>= fun () ->
  within "all echoed" (Ivar.read all_received)
  >>= fun () ->
  let got_list = Queue.to_list got in
  check int "count" (List.length expected) (List.length got_list);
  List.iter2_exn expected got_list ~f:(fun (ek, es) (gk, gs) ->
    check bool "kind" true (Poly.equal ek gk);
    check string "payload" es gs);
  Fastws_async.Direct.send_close conn ~status:NormalClosure ~reason:"bye" ();
  within "closed" running
  >>= fun () ->
  within "server saw close" (Ivar.read server_closed)
  >>= fun cf ->
  check (option int) "close code" (Some 1000) cf.code;
  check string "close reason" "bye" cf.reason;
  Tcp.Server.close server
;;

let direct_violations_and_errors () =
  let client_closed = Ivar.create () in
  let monitor = Monitor.create () in
  let got_exn = Monitor.detach_and_get_next_error monitor in
  Fastws_async.Direct.Server.serve
    ~max_message_size:64
    ~monitor
    Tcp.Where_to_listen.of_port_chosen_by_os
    (fun _ _ conn ->
      Fastws_async.Direct.run conn ~on_message:(fun _kind buf ~pos ~len ->
        let s = Bigstring.To_string.sub buf ~pos ~len in
        if String.equal s "boom" then failwith "direct boom"
        else Fastws_async.Direct.send_bigstring conn Text buf ~pos ~len))
  >>= fun server ->
  (* 1. Oversize message triggers 1009 *)
  Fastws_async.Direct.connect_or_error
    ~extensions:[]
    ~on_close:(fun c -> Ivar.fill_if_empty client_closed c)
    (url server "/")
  >>| ok_exn
  >>= fun c1 ->
  let r1 = Fastws_async.Direct.run c1 ~on_message:(fun _ _ ~pos:_ ~len:_ -> ()) in
  Fastws_async.Direct.send c1 Text (String.make 100 'a');
  within "c1 closed" r1
  >>= fun () ->
  within "1009" (Ivar.read client_closed)
  >>= fun cf ->
  check (option int) "1009 status" (Some 1009) cf.code;
  (* 2. Exception inside on_message sends 1003 and notifies monitor *)
  let client_closed2 = Ivar.create () in
  Fastws_async.Direct.connect_or_error
    ~extensions:[]
    ~on_close:(fun c -> Ivar.fill_if_empty client_closed2 c)
    (url server "/")
  >>| ok_exn
  >>= fun c2 ->
  let r2 = Fastws_async.Direct.run c2 ~on_message:(fun _ _ ~pos:_ ~len:_ -> ()) in
  Fastws_async.Direct.send c2 Text "boom";
  within "c2 closed" r2
  >>= fun () ->
  within "1003" (Ivar.read client_closed2)
  >>= fun cf2 ->
  check (option int) "1003 status" (Some 1003) cf2.code;
  within "monitor exn" got_exn
  >>= fun _ ->
  Tcp.Server.close server
;;

(* More than the sockets hold, both ways at once: a side that waits for its own messages
   to leave before it reads would wait for ever. *)
let direct_both_sides_send () =
  let module Direct = Fastws_async.Direct in
  let size = 1_000_000 in
  let count = 32 in
  let message = Bigstring.of_string (String.make size 'a') in
  let exchange conn =
    let got = ref 0 in
    let all = Ivar.create () in
    for _ = 1 to count do
      Direct.send_bigstring conn Binary message ~pos:0 ~len:size
    done;
    don't_wait_for
      (Direct.run conn ~on_message:(fun _ _ ~pos:_ ~len ->
         got := !got + len;
         if !got = count * size then Ivar.fill_exn all ()));
    Ivar.read all
  in
  let server_got_all = Ivar.create () in
  Direct.Server.serve Tcp.Where_to_listen.of_port_chosen_by_os (fun _ _ conn ->
    exchange conn
    >>= fun () ->
    Ivar.fill_exn server_got_all ();
    Direct.closed conn)
  >>= fun server ->
  Direct.connect_or_error ~extensions:[] (url server "/")
  >>| ok_exn
  >>= fun conn ->
  within "both sides"
    (Deferred.all_unit [ exchange conn; Ivar.read server_got_all ])
  >>= fun () ->
  Direct.close conn;
  Tcp.Server.close server
;;

(* Reading still waits for the answers given in [on_message]: a peer that sends and does
   not read must not fill the memory. *)
let direct_waits_for_its_answers () =
  let module Direct = Fastws_async.Direct in
  let strings, from_peer = Pipe.create () in
  let sent, sink = Pipe.create () in
  Writer.of_pipe (Info.of_string "sink") sink
  >>= fun (writer, _) ->
  let conn =
    Direct.of_initialized (Async_uri.Chunk_reader.of_string_pipe strings) writer []
  in
  let got = ref 0 in
  let all = Ivar.create () in
  let answer = String.make 1_000_000 'x' in
  don't_wait_for
    (Direct.run conn ~on_message:(fun kind _ ~pos:_ ~len:_ ->
       incr got;
       Direct.send conn kind answer;
       if !got = 5 then Ivar.fill_exn all ()));
  Deferred.List.iter ~how:`Sequential (List.range 0 5) ~f:(fun _ ->
    Pipe.write_without_pushback from_peer "\x82\x81\x00\x00\x00\x00a";
    Clock_ns.after (Time_ns.Span.of_int_ms 20))
  >>= fun () ->
  check int "one answer waits" 1 !got;
  don't_wait_for (Pipe.drain sent);
  within "the others" (Ivar.read all)
  >>| fun () ->
  Direct.close conn;
  Pipe.close from_peer
;;

let direct_pending_replies () =
  let module Replies = Fastws_async__.Pending_replies in
  let replies = Replies.create () in
  let kib n = Int63.of_int (n * 1024) in
  let record ~before ~after ~written expected =
    let bytes =
      Replies.update replies ~before:(kib before) ~after:(kib after)
        ~written:(kib written)
    in
    check int "pending reply bytes" (expected * 1024) bytes
  in
  (* A partial flush leaves 8 KiB from the first reply. Adding the second
     reply brings the total to 40 KiB, below the 64 KiB read threshold. *)
  record ~before:12 ~after:72 ~written:12 60;
  record ~before:72 ~after:104 ~written:64 40;
  (* An independent 32 KiB send separates the second and third replies. *)
  record ~before:136 ~after:136 ~written:64 40;
  record ~before:136 ~after:144 ~written:70 42;
  record ~before:144 ~after:144 ~written:120 8;
  record ~before:144 ~after:144 ~written:144 0;
  record ~before:144 ~after:160 ~written:156 4;
  record ~before:160 ~after:176 ~written:176 0;
  Deferred.unit
;;

(* Force the first blit to end at a known byte, independently of Async's
   default buffer size. Cover every header cut and all four masking offsets. *)
let direct_writer_buffer_splits () =
  let module D = Fastws_async__.Connection.Direct in
  let send role src ~len ~cut kind =
    Unix.pipe (Info.of_string "split frame")
    >>= fun (`Reader rd, `Writer wr) ->
    let writer = Writer.create ~buf_len:cut wr in
    let contents = Reader.contents (Reader.create rd) in
    let input, peer = Pipe.create () in
    let conn =
      D.create ~src:Logs.default ~role ~max_message_size:100_000
        (Async_uri.Chunk_reader.of_string_pipe input)
        writer
    in
    (match kind with
     | `String -> D.send_sub conn Binary src ~pos:2 ~len
     | `Bytes -> D.send_bytes conn Binary (Bytes.of_string src) ~pos:2 ~len
     | `Bigstring -> D.send_bigstring conn Binary (Bigstring.of_string src) ~pos:2 ~len);
    Pipe.close peer;
    Writer.close writer
    >>= fun () ->
    contents
    >>| fun wire ->
    match Fastws.Header.parse (Bigstring.of_string wire) with
    | `Need _ -> fail "incomplete header"
    | `Ok (h, size) ->
      if
        not (h.final && h.rsv = 0 && Fastws.Opcode.equal h.opcode Binary && h.length = len)
      then fail "wrong split frame header";
      let payload = Bytes.of_string (String.drop_prefix wire size) in
      (match role, h.mask with
       | `Client, Some key -> Fastws.Mask.apply key payload ~offset:0 ~pos:0 ~len
       | `Server, None -> ()
       | _ -> fail "wrong split frame mask");
      if not (String.equal (Bytes.to_string payload) (String.sub src ~pos:2 ~len))
      then failf "wrong payload for length %d split at %d" len cut
  in
  let iter xs ~f = Deferred.List.iter ~how:`Sequential xs ~f in
  iter [ `Client; `Server ] ~f:(fun role ->
    iter [ 0; 1; 125; 126; 65_535; 65_536 ] ~f:(fun len ->
      let src = String.init (len + 3) ~f:(fun i -> Char.of_int_exn (i land 255)) in
      let header = if len < 126 then 2 else if len < 65_536 then 4 else 10 in
      let header =
        match role with
        | `Client -> header + 4
        | `Server -> header
      in
      iter
        (List.range 1 (header + 5))
        ~f:(fun cut -> iter [ `String; `Bytes; `Bigstring ] ~f:(send role src ~len ~cut))))
  |> within ~sec:15 "split frames"
;;

let direct_ended_is_forgotten () =
  let known = Stdlib.Weak.create 10 in
  let one i =
    let strings, from_peer = Pipe.create () in
    Writer.of_pipe (Info.of_string "sink") (snd (Pipe.create ()))
    >>= fun (writer, _) ->
    let mark = Bytes.create 1_000 in
    Stdlib.Weak.set known i (Some mark);
    let conn =
      Fastws_async.Direct.of_initialized
        ~hb:(Time_ns.Span.of_int_sec 3)
        ~max_idle:(Time_ns.Span.of_int_sec 3)
        ~on_pong:(fun _ -> Bytes.set mark 0 'x')
        (Async_uri.Chunk_reader.of_string_pipe strings)
        writer
        [ "Sec-WebSocket-Extensions", "permessage-deflate" ]
    in
    let run_d =
      Fastws_async.Direct.run conn ~on_message:(fun _ _ ~pos:_ ~len:_ ->
        Bytes.set mark 1 'y')
    in
    Pipe.close from_peer;
    within "direct ended" run_d
    >>= fun () ->
    within "writer closed" (Writer.close_finished writer)
  in
  Deferred.List.iter ~how:`Sequential (List.range 0 10) ~f:one
  >>= fun () ->
  Clock_ns.after (Time_ns.Span.of_int_ms 100)
  >>| fun () ->
  Gc.full_major ();
  Gc.full_major ();
  check int "still there" 0 (List.count (List.range 0 10) ~f:(Stdlib.Weak.check known))
;;

let () =
  don't_wait_for
    (Alcotest_async.run "fastws_server"
       [ ( "server"
         , [ test_case "echo round trip" `Quick echo_round_trip
           ; test_case "transport is kept" `Quick transport_is_kept
           ; test_case "many frames" `Quick many_frames
           ; test_case "subprotocol" `Quick subprotocol
           ; test_case "RFC accept proof" `Quick rfc_accept_proof
           ; test_case "refusals" `Quick refusals
           ; test_case "pong is unmasked" `Quick pong_is_unmasked
           ; test_case "read error ends the pipe" `Quick read_error_ends_the_pipe
           ; test_case "authorization" `Quick authorization
           ; test_case "bad heads" `Quick bad_heads
           ; test_case "nobody to refuse" `Quick nobody_to_refuse
           ; test_case "slow handshake" `Quick slow_handshake
           ; test_case "compressed echo" `Quick compressed_echo
           ; test_case "large messages wait" `Quick (large_messages_wait of_fd)
           ; test_case "large messages wait, over strings" `Quick
               (large_messages_wait of_strings)
           ; test_case "last messages of a handler" `Quick handler_says_goodbye
           ; test_case "slow authorization" `Quick slow_authorization
           ; test_case "an answer that cannot be written" `Quick unwritable_answer
           ; test_case "a verdict is kept" `Quick verdict_is_kept
           ; test_case "a Close the user writes" `Quick user_writes_a_close
           ; test_case "a Close the user writes ends w" `Quick user_close_ends_the_writer
           ; test_case "a reader apart from the writer" `Quick separate_reader
           ; test_case "an invalid Close before ours is out" `Quick
               close_crosses_an_invalid_one
           ; test_case "a late failure while sending" `Quick late_failure_of_to_frame
           ; test_case "a flush across a Close" `Quick flush_after_close
           ; test_case "a flush before a Close" `Quick flush_before_close
           ; test_case "a small flush that fails" `Quick (failed_flush 60_000)
           ; test_case "a large flush that fails" `Quick (failed_flush 300_000)
           ; test_case "what has ended is forgotten" `Quick (ended_is_forgotten ?hb:None)
           ; test_case "keeping an unread message" `Quick keeping_an_unread_message
           ; test_case "keeping the closed w" `Quick (ended_is_forgotten ~keep_w:true)
           ; test_case "even before its first ping" `Quick
               (ended_is_forgotten ~hb:(Time_ns.Span.of_int_sec 3))
           ; test_case "post-close callbacks suppressed" `Quick
               post_close_callbacks_suppressed
           ; test_case "bad server upgrade choices" `Quick bad_server_upgrade_choices
           ; test_case "invalid connection args" `Quick invalid_connection_args
           ; test_case "invalid options come first" `Quick invalid_options_come_first
           ] )
       ; ( "direct"
         , [ test_case "echo round trip (plain)" `Quick (direct_echo_round_trip ~deflate:false)
           ; test_case "echo round trip (deflate)" `Quick (direct_echo_round_trip ~deflate:true)
           ; test_case "violations and handler errors" `Quick direct_violations_and_errors
           ; test_case "both sides send at once" `Quick direct_both_sides_send
           ; test_case "waits for its answers" `Quick direct_waits_for_its_answers
           ; test_case "pending reply bytes" `Quick direct_pending_replies
           ; test_case "writer buffer splits" `Quick direct_writer_buffer_splits
           ; test_case "ended direct connection is forgotten" `Quick direct_ended_is_forgotten
           ] )
       ; ( "client"
         , [ test_case "answer in two pieces" `Quick split_answer
           ; test_case "bad answers" `Quick bad_answers
           ; test_case "the caller comes first" `Quick caller_comes_first
           ; test_case "compression offered with a limit" `Quick limited_offer
           ; test_case "a limit not offered" `Quick unoffered_window
           ; test_case "credentials that cannot be sent" `Quick unwritable_credentials
           ; test_case "empty elements in a list" `Quick empty_elements
           ; test_case "quoted extension params" `Quick quoted_extension_params
           ; test_case "the Host header" `Quick host_header
           ; test_case "a timeout at any step" `Quick timeout_of_any_step
           ; test_case "closing w flushes" `Quick
               (close_flushes ~read:until_close (fun c -> Pipe.close (Fastws_async.w c)))
           ; test_case "closing r flushes" `Quick
               (close_flushes ~read:until_close (fun c ->
                  Pipe.close_read (Fastws_async.r c)))
           ; test_case
               ~timeout:(Time_float.Span.of_int_sec 10)
               "closing both flushes, and ends without the peer's Close" `Quick
               (close_flushes Fastws_async.close)
           ; test_case
               ~timeout:(Time_float.Span.of_int_sec 10)
               "closing a peer that reads nothing" `Quick peer_reads_nothing
           ; test_case "unread messages, then a Close" `Quick
               (unread_messages_survive `Close)
           ; test_case "unread messages, then a hang-up" `Quick
               (unread_messages_survive `Eof)
           ; test_case "a Close, then the end of the peer's side" `Quick peer_half_closes
           ; test_case "our own close is not reported" `Quick own_close_is_not_reported
           ; test_case "on_close raises" `Quick on_close_failure
           ; test_case "a message the user cannot read" `Quick conversion_failure
           ; test_case "on_pong fails later" `Quick late_failure
           ; test_case "pings and no reading" `Quick ping_flood
           ; test_case "a burst is sent together" `Quick burst_is_sent_together
           ; test_case "a message that makes no frame" `Quick sending_failure
           ; test_case "a message that cannot be compressed" `Quick compression_failure
           ] )
       ]);
  never_returns (Scheduler.go ())
;;
