# 04 – WebSocket Echo

Handles the WebSocket protocol:
1. Waits for `websocket.connect`.
2. Sends `websocket.accept` to complete the handshake.
3. Echoes each message back via `websocket.send`: text as text, binary as binary.
4. Stops when `websocket.disconnect` arrives (the client closed or left), or
   when the client sends `bye`.

The receive already reports peer Close. No timer or cancellation helper
is needed. A live `bye` requests one local Close with code 1000.
If the transport breaks during an echo, the send can fail with
`pagi.disconnected` before the next receive.

## Quick Start

Run the [handler](app.pl) from the PAGI root.

**1. Start the server:**

```bash
pagi-server --app examples/04-websocket-echo/app.pl --port 5000
```

**2. Demo with websocat:**

```bash
# Install websocat if needed
brew install websocat        # macOS
# or: cargo install websocat  # with Rust

# Connect and send messages
websocat ws://localhost:5000/
# Type: Hello
# => Hello
# Type: PAGI WebSocket!
# => PAGI WebSocket!
# Type: bye
# (the server closes the connection with code 1000)
```

**3. Or use JavaScript in browser console:**

```javascript
const ws = new WebSocket('ws://localhost:5000/');
ws.onmessage = (e) => console.log('Received:', e.data);
ws.onopen = () => ws.send('Hello from browser!');
```

## Spec References

- WebSocket scope & events – `PAGI::Spec::Www`
- `websocket.disconnect`, `pagi.disconnected` – `PAGI::Spec::Www`, "Connection Object Interface"
