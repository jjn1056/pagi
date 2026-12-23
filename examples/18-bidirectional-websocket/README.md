# 18 – Bidirectional WebSocket (send and receive at once)

A client message gets an uppercase echo. Type `bye` to stop the timer and send one local Close. A peer Close needs no application reply.

[app.pl](app.pl) keeps one receive and one timer in a `Future::Selector`.
An echo leaves the timer running. A tick leaves the receive running.
When both are ready, the loop handles input first. A normal message gets
its echo and then the tick. A `bye` or peer Close ends the loop immediately.

The app reads directly from the server. On exit it can cancel the timer
and any pending read. If middleware does work inside `$receive` that must
finish, see [Wrapped receives](#wrapped-receives).

The basic handler uses Perl 5.40 or newer and `Future::Selector`.
The wrapped version uses `Future::Ready`. See the local [cpanfile](cpanfile).

## Quick Start

Run the [handler](app.pl) from the PAGI root.

```bash
pagi-server --app examples/18-bidirectional-websocket/app.pl --port 5018
```

From an uninstalled PAGI-Server checkout, add `-I /path/to/PAGI-Server/lib`:

```bash
perl -I /path/to/PAGI-Server/lib /path/to/PAGI-Server/bin/pagi-server \
  --app examples/18-bidirectional-websocket/app.pl --port 5018
```

Connect with a **WebSocket-aware** client — not `curl` or `socat`, which can't
speak WebSocket (it needs the HTTP `Upgrade` handshake and client-side frame
masking that raw TCP tools don't do). With
[`websocat`](https://github.com/vi/websocat):

```bash
websocat ws://localhost:5018/
# server tick #1            <- arrives on its own every second
hello                       <- you type this
you said: HELLO             <- echoed back, uppercased
# server tick #2
# server tick #3
```

Or straight from a browser console, nothing to install:

```js
let ws = new WebSocket('ws://localhost:5018/');
ws.onmessage = e => console.log(e.data);   // server ticks + your echoes
ws.onopen    = () => ws.send('hello');
```

Send `bye` to end the session locally.

## Raw ASGI

**Same.** Both apps keep the pending read across ticks, give input
priority and await each send. If a send fails, both cancel the outstanding
server read and propagate the write failure.

The Perl selector remembers the pending wait. The Python loop passes
both tasks to `asyncio.wait` each time.

```python
ready, _ = await asyncio.wait({incoming, tick},
                              return_when=asyncio.FIRST_COMPLETED)
if incoming in ready:
    frame = incoming.result()
    if frame["type"] == "websocket.disconnect":
        return
    text = frame.get("text")
    if text == "bye":
        await send({"type": "websocket.close", "code": 1000})
        return
```

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/18-bidirectional-websocket app:app --port 5018 --lifespan off
```

## Wrapped receives

Suppose middleware has read `bye` and is writing an audit record before
returning the message. A tick send fails. Cancelling the pending receive
in either basic example can interrupt that write.

[wrapped-receive.pl](wrapped-receive.pl) shows how to let the audit
finish. Run it in place of `app.pl` with the same server command. The
handler borrows the receive, the timer and one end observer for the session.

```perl
@ready = await select_ready($input, $tick, $end) unless @ready;
last unless $conn->is_connected;
```

If the client leaves during an audit, the end observer wakes the loop.
The handler stops the timer and awaits the receive, including the audit.
If output fails while the scope is still live, it calls `abort` to wake
a server read before awaiting the receive.

If the client left during a send and the audit also failed, the audit
failure reaches the caller. For two independent errors the handler
reports the read error and propagates the original error.

[wrapped_receive.py](wrapped_receive.py) puts that responsibility in
the middleware. Run it with the same WebSocket client.

```sh
python -m uvicorn --app-dir examples/18-bidirectional-websocket wrapped_receive:app --port 5018 --lifespan off
```

The echo loop can still cancel an idle server read. Once a message
arrives, the middleware starts the audit in its own task. Cancelling
`asyncio.wait` leaves that task running. The middleware
keeps the task and awaits it before returning, even on a failed write.
This example treats an `OSError` from the echo loop as a closed socket,
so an audit failure takes precedence. For two independent errors the
middleware logs the audit failure and propagates the original error.

ASGI has no separate end notification. While the audit holds a message,
the echo loop can discover a disconnect on a failed tick or the next read.
Each wrapper that starts required work must arrange to finish it.

## Spec References

- WebSocket scope and events – `PAGI::Spec::Www`
- Keeping input across ticks – `PAGI::EventLoops`
