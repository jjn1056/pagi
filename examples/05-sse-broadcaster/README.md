# 05 – SSE Broadcaster

Streams `text/event-stream` data by emitting:
- `sse.start` (replaces `http.response.start` for SSE).
- Multiple `sse.send` events with UTF-8 text payloads.
- `sse.close` only when every event went: a stream cut short does not claim
  to be complete.

## Why wrap the sleep in `cancel_on_end`?

The one-second timer stands in for expensive work, such as fetching
this subscriber’s next update from a remote service. If the subscriber
leaves, `cancel_on_end` cancels the pending Future and wakes the handler.
The `is_connected` check alone would prevent the send, but the handler
would still have to wait for the lookup to finish.

Only wrap work you can safely abandon. Other subscribers may still need
a shared lookup. The handler awaits each send separately because
middleware may still need to finish work or report an error.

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
