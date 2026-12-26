# ocaml-fastws

A WebSocket library for OCaml ([RFC 6455]), client and server, for
[Async]. It carries DeepMarker's market-data feeds: long-lived connections to
crypto exchanges holding tens of thousands of streams each, where a
connection that looks alive but delivers nothing is the failure that matters.

- **Frames and pipes.** A connection is a pair of Async pipes. You supply a
  function from received frames to your message type and one from your
  message type to frames, so text, binary or already-parsed messages flow
  through the same interface. Fragmented messages are reassembled before they
  reach you.
- **Client.** `ws://` and `wss://` (TLS through [async-uri]), a connection
  timeout, subprotocols, extra handshake headers.
- **Server.** `Fastws_async.Server.accept` upgrades a connection you already
  hold. `Server.serve` runs a handler per connection on a TCP listener. The
  server answers malformed and wrong-version upgrades with 400 and 426, and
  never masks its frames.
- **permessage-deflate** ([RFC 7692]) on both sides, with every parameter of the
  RFC, and zlib streams reused across messages. The client offers it by default;
  the server accepts it with `~deflate:true`.
- **Liveness.** `hb` sends periodic pings to keep the socket warm. `max_idle`
  closes the connection when the peer has sent no data for that long. Pongs
  deliberately don't count: the peer's WebSocket library answers them even
  when the feed behind it has stopped. Without this, a dead peer can look
  connected for about fifteen minutes on Linux, until TCP gives up
  retransmitting.
- **Strict protocol checks.** The client and the server pass all 517 cases of
  the [Autobahn] test suite, strictly: a violation fails the connection as soon
  as it can be known, after the messages that came before it.

## Packages

| Package | Contents |
|---|---|
| `fastws` | Frame types, parser and serializer, handshake helpers. No I/O. |
| `fastws-async` | Async client and server, permessage-deflate, liveness. |
| `fastws-async-bin` | `wscat` (a console client), `wstest` (the Autobahn driver). |

## Client

```ocaml
open Core
open Async

let main () =
  Fastws_async.connect_or_error
    ~timeout:(Time_ns.Span.of_int_sec 10)
    ~hb:(Time_ns.Span.of_int_sec 20)
    Fastws_async.of_frame_s
    Fastws_async.to_frame_s
    (Uri.of_string "wss://ws.okx.com:8443/ws/v5/public")
  >>=? fun conn ->
  Pipe.write_without_pushback (Fastws_async.w conn)
    {|{"op":"subscribe","args":[{"channel":"tickers","instId":"BTC-USDT"}]}|};
  Pipe.iter_without_pushback (Fastws_async.r conn) ~f:print_endline |> Deferred.ok
```

`of_frame_s` and `to_frame_s` read payloads as strings and send strings as
text frames. Pass your own functions to work with frames directly.
`with_connection` connects over a reader and writer you already hold, and
closes the connection when your function returns.

## Server

```ocaml
open Async

(* An echo server *)
let main () =
  Fastws_async.Server.serve
    (Tcp.Where_to_listen.of_port 9001)
    Fastws_async.of_frame_s
    Fastws_async.to_frame_s
    (fun _addr request conn ->
       printf "connected: %s\n%!" request.target;
       Pipe.transfer_id (Fastws_async.r conn) (Fastws_async.w conn))
  >>= fun _server -> Deferred.never ()
```

`bin/wsecho.ml` is this example as a program.

## Security

What the library does by itself, for a client or a server:

- Unpredictable masking keys, from the system's generator.
- Bounds on everything a peer controls: the handshake's size and duration, the
  size of a message (`max_message_size`, also once decompressed), queued pongs,
  the time a closing connection lasts, and a server's connections.
- Certificates and host names are verified on `wss://`, by [async-uri].
- What a peer sends is escaped in logs, and credentials are left out of them.
  Logging at debug level does write the text of the messages.

What only the application can do:

- **Check the `Origin`.** Browsers do not apply the same-origin policy to
  WebSockets and send cookies along, so any page can open a connection as its
  visitor. `Server.accept ~authorize` is called before the upgrade is answered,
  and is also the place for authentication. By default everyone is accepted.
- **Use `wss://`.** `Server.serve` listens on plain TCP: put it behind a TLS
  proxy, or give `Server.accept` a TLS reader and writer.
- Validate what messages contain, and check permissions on each of them.
- Lower `max_message_size` on a server: the default, 100 MiB, is a client's.
- Limit the rate of messages and the connections per address.

## Building

```sh
opam install . --deps-only --with-test
dune build @install @runtest
```

fastws needs async-uri 0.6.0. Until opam has it:

```sh
opam pin add async-uri.0.6.0 'git+https://github.com/vbmithr/async-uri#0.6.0'
```

## Autobahn test suite

```sh
make autobahn
autobahn/run.sh server '9.*'   # some cases only
```

It needs docker and jq. A full run takes a few minutes for each side, four
parts at a time; `JOBS` changes that. Any case that is not strictly passed is a
failure, except the three for which the suite defines no right answer. The
reports are in `autobahn/_reports`.

## Fuzzing

```sh
make fuzz                         # every target, for a minute
MINUTES=30 fuzz/run.sh decoder    # one of them, for longer
```

[AFL++] looks for bytes that make the library fail, hang, or be wrong: what it
does is compared with a simpler way to do the same.

| Target | What it checks |
|---|---|
| `codec` | Headers, UTF-8, masking, Close payloads, and what is written to logs. |
| `decoder` | The receiving side delivers the same messages, and closes with the same status, as a receiver written straight from the RFCs, however the bytes are cut. |
| `deflate` | A message is the same once compressed and decompressed, for all parameters. What a peer claims to be compressed is refused or stays within the limit. |
| `handshake` | Requests and responses. A client takes the answer that a server gives to its request. |

The I/O around them is not fuzzed: timeouts, pings and the closing handshake are
left to the tests and to Autobahn. `fuzz/run.sh` says how to install what it
needs, and what to do with an input it finds. The tests replay `fuzz/corpus`,
and a job looks for new inputs every night.

## Benchmarking permessage-deflate

```sh
dune exec bin/bench_permessage_deflate.exe -- -iterations 100000
```

The benchmark decompresses representative message sizes offline, using
`server_no_context_takeover` as negotiated by feeds such as Binance. It
reports time and OCaml allocation per message. To compare a zlib-compatible
alternative without relinking, put the directory holding its `libz.so.1`
first in the dynamic loader's search path when running the benchmark.

## License

ISC. See [LICENSE.md](LICENSE.md).

[RFC 6455]: https://www.rfc-editor.org/rfc/rfc6455
[RFC 7692]: https://www.rfc-editor.org/rfc/rfc7692
[Async]: https://github.com/janestreet/async
[async-uri]: https://github.com/vbmithr/async-uri
[Autobahn]: https://github.com/crossbario/autobahn-testsuite
[AFL++]: https://github.com/AFLplusplus/AFLplusplus
