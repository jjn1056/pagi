# PAGI Examples

These are raw-protocol PAGI applications -- each is a plain `async sub` working
directly with `$scope`/`$receive`/`$send`, using no helper modules. They
illustrate the protocol itself, and what you can build on it, which is what the
`PAGI` distribution is about.

## Start here: build a framework on PAGI

**`mini-framework`** -- a complete little web framework (routing, path
parameters, genuinely non-blocking async dispatch) in about **fifty lines** on
raw PAGI, plus an application that uses it. It is the single best demonstration
of why PAGI is a foundation worth building on. If you read one example, read
this one.

## Requirements

The disconnect examples target Core 0.7 and WWW 0.8. Check the versions
your server advertises. With WWW 0.7 a send can succeed after a client
leaves and an interrupted upload can end with a disconnect event.
See [Upgrading](../lib/PAGI/Upgrading.pod) for both versions.

Each example has a `cpanfile` listing its Perl version, modules and the
reference server. To install the dependencies and run the
[SSE broadcaster](05-sse-broadcaster/README.md), use these commands
from the PAGI root.

```bash
cpanm --installdeps ./examples/05-sse-broadcaster
pagi-server --app examples/05-sse-broadcaster/app.pl --port 5000
```

The examples and `PAGI::Cookbook` use Perl 5.40 for signatures and
`try`/`catch`. PAGI itself still runs on Perl 5.24. For examples that
run on older Perls, see [PAGI::Tutorial](../lib/PAGI/Tutorial.pod).
Examples 14, 17, 18 and 20 also use `Future::Selector`.

### Reading the disconnect examples

**[Report room](22-report-room/README.md)** lets you try disconnects in a
browser. Run one SQLite transaction, close either of two live SSE streams
and rejoin to see the result. The duplicate ticket case verifies rollback
even after every viewer has left. This example uses `Future::IO::Function`
to run DBI and DBD::SQLite in a child process.

Start with [02](02-streaming-response/README.md) for HTTP or
[05](05-sse-broadcaster/README.md) for SSE. Both let a one-second pause
finish. If the client left during the pause, the next send fails.
[03](03-request-body/README.md) shows the other direction, an interrupted
upload. [21](21-sse-endings/README.md) shows how to interrupt a long
timer promptly using raw Futures.
[14](14-periodic-events/README.md) gives each viewer a separate wait
on a shared worker. [18](18-bidirectional-websocket/README.md)
and [20](20-streaming-echo/README.md) show the harder case where a send
and a receive can both be inside middleware when the peer leaves.

Examples assume you understand the core specification -- see L<PAGI::Tutorial>
and L<PAGI::Spec>.

## Testing the examples

How you poke an example depends on its protocol:

- **HTTP, streaming, SSE** -- `curl`. Add `-N` (unbuffered) for streaming and SSE
  endpoints so you see events as they arrive: `curl -N localhost:5000/`.
- **WebSocket** -- a WebSocket-aware client. `curl` and `socat` **can't** speak
  it: WebSocket needs an HTTP `Upgrade` handshake and client-side frame masking
  that raw TCP tools don't do. Use [`websocat`](https://github.com/vi/websocat):

  ```bash
  websocat ws://localhost:5018/
  ```

  ...or, with nothing to install, your browser's dev console:

  ```js
  let ws = new WebSocket('ws://localhost:5018/');
  ws.onmessage = e => console.log(e.data);
  ws.onopen    = () => ws.send('hello');
  ```

## Example List
1. `01-hello-http` - minimal HTTP response
2. [02-streaming-response](02-streaming-response/README.md) - await each chunk before sending trailers
3. `03-request-body` - reads multi-event request bodies
4. [04-websocket-echo](04-websocket-echo/README.md) - echo text and bytes, then close once on `bye`
5. [05-sse-broadcaster](05-sse-broadcaster/README.md) - send three events a second apart and close the stream
6. `06-lifespan-state` - lifespan protocol with shared state
7. `07-extension-fullflush` - use `http.fullflush` between lines when the server supports it
8. `08-tls-introspection` - prints TLS metadata when present
9. `11-job-runner` - background job processing with `Future::IO` timers
10. `12-utf8` - UTF-8 handling demonstration
11. `13-flow-control` - conflation under backpressure via the `pagi.transport` handle
12. [14-periodic-events](14-periodic-events/README.md) - release one viewer’s wait while the worker keeps both timers running
13. [17-event-middleware](17-event-middleware/README.md) - combine protocol events and ticks in middleware and deliver both through `$receive`
14. [18-bidirectional-websocket](18-bidirectional-websocket/README.md) - keep a receive across ticks and let one loop handle echo and Close
15. `19-shutdown-cleanup` - per-connection cleanup that finishes before the process exits: a WebSocket app saves each session asynchronously on its `server_shutdown` disconnect, and `lifespan.shutdown` runs after them all
16. [20-streaming-echo](20-streaming-echo/README.md) - keep every upload chunk across ticks and finish the last send before reporting the total
17. [21-sse-endings](21-sse-endings/README.md) - interrupt a long timer, set a deadline and distinguish source failures from send failures
18. [22-report-room](22-report-room/README.md) - watch a SQLite batch from two independent SSE requests and rejoin after commit or rollback

## Embedding & event loops

- `15-embedded-ioasync` - embed `PAGI::Server` in a larger IO::Async program (caller owns the loop)
- `16-foreign-loop` - run `PAGI::Server` under an EV-backed IO::Async loop

For the full story -- loop-agnostic apps, non-blocking I/O, and binding a
server to a loop -- see L<PAGI::EventLoops>.

## More examples

Examples that use the convenience helpers (routers, middleware, ready-made
apps, request/response sugar) live with the toolkit, in the `PAGI-Tools`
distribution. The protocol examples here need none of that.

Each example has its own `README.md` explaining how to run it and which spec
sections to review. For an annotated tour of these examples with the key code
inline, see the `PAGI::Cookbook` documentation.
