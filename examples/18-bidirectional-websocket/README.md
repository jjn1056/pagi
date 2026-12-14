# 18 – Bidirectional WebSocket (send and receive at once)

A client message gets an uppercase echo. Type `bye` to stop the timer and send one local Close. A peer Close needs no application reply.

One `Future::Selector` watches one receive and one timer. Incoming traffic
leaves the timer running. Ticks leave the receive running, even if middleware
has taken a message off the wire and is still processing it. Each result
is consumed once before that source is registered again.

When both are ready the loop handles input first. A local `bye` or a peer
Close stops further ticks. One loop awaits every
send and releases pending waits on exit. Errors reach the caller.

Requires Perl 5.26 or newer and `Future::Selector` 0.05. See the local [cpanfile](cpanfile).

## Quick Start

Run from the PAGI root with a WWW 0.7 server. [Handler](app.pl)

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
