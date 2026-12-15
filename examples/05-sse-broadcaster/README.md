# 05 – SSE Broadcaster

Streams `text/event-stream` data by emitting:
- `sse.start` (replaces `http.response.start` for SSE).
- Multiple `sse.send` events with UTF-8 text payloads.
- `sse.close` only when every event went: a stream cut short does not claim
  to be complete.

## What if the client leaves?

The handler lets the one-second pause finish, then checks `is_connected`
before sending. If the client has gone, the handler returns without
sending another event or closing the stream. Other clients can keep
running during the pause.

If the next tick could be minutes away, see [SSE endings](../21-sse-endings/README.md)
for how to interrupt the timer on disconnect.

## Quick Start

Run the [handler](app.pl) from the PAGI root.

**1. Start the server:**

```bash
pagi-server --app examples/05-sse-broadcaster/app.pl --port 5000
```

**2. Demo with curl:**

```bash
# Subscribe to SSE stream (events arrive periodically)
curl -N -v -H "Accept: text/event-stream" http://localhost:5000/   
# => event: tick
# => data: 1
# =>
# => event: tick
# => data: 2
# =>
# => event: done
# => data: finished

# Press Ctrl+C to disconnect
```

**3. Or use JavaScript in browser console:**

```javascript
const es = new EventSource('http://localhost:5000/');
es.addEventListener('tick', (e) => console.log('tick:', e.data));
es.addEventListener('done', (e) => { console.log('done:', e.data); es.close(); });
es.onerror = () => console.log('Connection lost');
```

## Spec References

- SSE scope/events – `PAGI::Spec::Www`
