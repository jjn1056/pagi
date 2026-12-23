# PAGI Examples

These are raw-protocol PAGI applications -- each is a plain `async sub` working
directly with `$scope`/`$receive`/`$send`, using no helper modules. They
illustrate the protocol itself, and what you can build on it, which is what the
`PAGI` distribution is about.

Each example also has a [raw ASGI version in Python](#raw-asgi). You can
run the two versions against the same client.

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
Example 14 uses `also =>`, available since Future 0.51.
Examples 11 and 18 use `Future::Selector`. Examples 17, 22 and the
wrapped receive in 18 use [Future::Ready](https://metacpan.org/pod/Future::Ready).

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
on a shared worker. [20](20-streaming-echo/README.md) sends a running
total while the upload is still arriving. [18](18-bidirectional-websocket/README.md)
keeps a WebSocket read open across ticks. Its [wrapped receive examples](18-bidirectional-websocket/README.md#wrapped-receives)
show how to finish work inside receive middleware when the peer leaves.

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
9. `11-job-runner` - background jobs and per-viewer updates with `Future::Queue`
10. `12-utf8` - UTF-8 handling demonstration
11. `13-flow-control` - conflation under backpressure via the `pagi.transport` handle
12. [14-periodic-events](14-periodic-events/README.md) - release one viewer’s wait while the worker keeps both timers running
13. [17-event-middleware](17-event-middleware/README.md) - combine protocol events and ticks in middleware and deliver both through `$receive`
14. [18-bidirectional-websocket](18-bidirectional-websocket/README.md) - keep a receive across ticks and let one loop handle echo and Close
15. [19-shutdown-cleanup](19-shutdown-cleanup/README.md) - save the WebSocket session even if an acknowledgement fails. Compare the [optional Tools version](19-shutdown-cleanup/with-cleanup.pl).
16. [20-streaming-echo](20-streaming-echo/README.md) - echo numbers and a running total during an HTTP upload
17. [21-sse-endings](21-sse-endings/README.md) - interrupt a long timer, set a deadline and distinguish source failures from send failures
18. [22-report-room](22-report-room/README.md) - watch a SQLite batch from two independent SSE requests and rejoin after commit or rollback

## Embedding & event loops

- `15-embedded-ioasync` - embed `PAGI::Server` in a larger IO::Async program (caller owns the loop)
- `16-foreign-loop` - run `PAGI::Server` under an EV-backed IO::Async loop

For the full story -- loop-agnostic apps, non-blocking I/O, and binding a
server to a loop -- see L<PAGI::EventLoops>.

## Raw ASGI

What does a framework author have to write to get the same behavior?
Each README shows the Python code for the part worth comparing and links
to the complete app. Both versions use the gateway directly. The Python
apps use `asyncio` and the standard library. Uvicorn runs them.

Use Python 3.11 or newer. From the repository root, set up a separate
environment and try the first app.

```sh
python3 -m venv ~/.venvs/pagi-asgi
. ~/.venvs/pagi-asgi/bin/activate
python -m pip install uvicorn websockets
python -m uvicorn --app-dir examples/01-hello-http app:app --port 5000 --lifespan off
```

Example 16 also needs `python -m pip install uvloop`. The commands in
each README use the same port as the Perl example. Stop one server
before starting the other. Examples with shared state use a single
worker and a server that supports [lifespan state](https://asgi.readthedocs.io/en/latest/specs/lifespan.html).

Run `python examples/test_asgi.py` to exercise the disconnect, shared
work and extension cases directly. These tests supply the protocol
events themselves. They don't need a running server or any Python packages.

### Where the difference shows up

Start with [WebSocket echo](04-websocket-echo/README.md#raw-asgi). Both
apps are already waiting for input when the tab closes. Now try
[a five-minute pause](21-sse-endings/README.md#raw-asgi). PAGI can wake
the timer without reading a message. An ASGI app that wants to wake up
promptly needs a reader. That works well for a GET with no other reader.
It takes more care in a framework where the next message might belong
to an upload or to middleware.

| Comparison | Examples | What matters |
| --- | --- | --- |
| Same | [01](01-hello-http/README.md#raw-asgi), [04](04-websocket-echo/README.md#raw-asgi), [06](06-lifespan-state/README.md#raw-asgi), [12](12-utf8/README.md#raw-asgi), [14](14-periodic-events/README.md#raw-asgi), [17](17-event-middleware/README.md#raw-asgi), [18](18-bidirectional-websocket/README.md#raw-asgi), [20](20-streaming-echo/README.md#raw-asgi), [22](22-report-room/README.md#raw-asgi) | Both handle the same parsing, event ordering or shared waits. In 14 and 22, either version lets one viewer leave while others keep waiting. |
| PAGI advantage | [02](02-streaming-response/README.md#raw-asgi), [03](03-request-body/README.md#raw-asgi), [05](05-sse-broadcaster/README.md#raw-asgi), [08](08-tls-introspection/README.md#raw-asgi), [13](13-flow-control/README.md#raw-asgi), [Nano](mini-framework/README.md#raw-asgi) | The server can supply a signal, field or framing step the application would otherwise have to arrange. |
| Mixed | [11](11-job-runner/README.md#raw-asgi), [19](19-shutdown-cleanup/README.md#raw-asgi), [21](21-sse-endings/README.md#raw-asgi) | PAGI carries more information about how a scope ended. Python offers convenient task, timeout and cleanup constructs. |
| Different | [07](07-extension-fullflush/README.md#raw-asgi) | The closest portable ASGI version gives up an explicit flush request. |
| Server choice | [15](15-embedded-ioasync/README.md#raw-asgi), [16](16-foreign-loop/README.md#raw-asgi) | The host program chooses how to run the server and event loop. |

[asyncio.wait](https://docs.python.org/3/library/asyncio-task.html#asyncio.wait)
leaves pending inputs running. Perl's [Future->wait_any](https://metacpan.org/pod/Future#CONVERGENT-FUTURES)
cancels them by default. Example 14 protects the shared tick with
`also =>`. For a source that may stay pending through many waits,
`select_ready` shares one callback across viewers. It returns the ready
Futures in input order. Examples 17, 18 and 22 use that list to decide
which results to handle.

### What a disconnect means

The comparison uses the [PAGI WWW 0.8 draft](../lib/PAGI/Spec/Www.pod)
and [ASGI HTTP and WebSocket 2.5](https://asgi.readthedocs.io/en/latest/specs/www.html).
On an abnormal end, PAGI fails HTTP and SSE reads and all three protocols'
sends with `pagi.disconnected`. WebSocket readers still get a Close event.
ASGI delivers disconnect events to readers. Since HTTP and WebSocket
spec 2.4 a send on a closed connection should raise an `OSError` subclass.
Check `scope["asgi"].get("spec_version", "2.0")`. For example, Uvicorn
0.58.0 with h11 advertises HTTP 2.3 and can silently discard a send after
disconnect. Even on a server that raises, a completed send cannot tell
you how much data the browser received.

## More examples

Each raw application runs without PAGI::Tools. Example 19 also ships
an optional version using its cleanup helper. More examples using routers,
middleware and request and response classes live in the `PAGI-Tools` distribution.

Each example has its own `README.md` explaining how to run it and which spec
sections to review. For an annotated tour of these examples with the key code
inline, see the `PAGI::Cookbook` documentation.
