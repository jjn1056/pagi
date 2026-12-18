# 18 – Bidirectional WebSocket (send and receive at once)

A client message gets an uppercase echo. Type `bye` to stop the timer and send one local Close. A peer Close needs no application reply.

The raw Future example uses one selector for input, the timer and scope end. Incoming traffic
leaves the timer running. Ticks leave the receive running, even if middleware
has taken a message off the wire and is still processing it. Each result
is consumed once before that source is registered again.

Each turn handles one event. If input and a tick are both ready, input
goes first. The tick waits for the next turn, so `bye` or a peer Close
can stop it. The loop checks the connection before starting new waits
and when the selector wakes.

On exit the loop releases its timer and end observer. The handler awaits
any receive still in middleware. If output fails while a server read is
waiting, the handler aborts a still-live scope to wake the read. If the
client left during a send and the input audit also failed, the audit
failure reaches the caller. For two independent failures the handler
reports the read error and propagates the original error.

Requires Perl 5.40 or newer and `Future::Selector`. See the local [cpanfile](cpanfile).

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

## Spec References

- WebSocket scope and events – `PAGI::Spec::Www`
- Keeping input across ticks – `PAGI::EventLoops`
