# 05 – SSE Broadcaster

Streams `text/event-stream` data by emitting:
- `sse.start` (replaces `http.response.start` for SSE).
- Multiple `sse.send` events with UTF-8 text payloads.
- `sse.close` after the last successful send.

## What if the client leaves?

The handler lets the one-second pause finish. If the client left, the
next send fails with `pagi.disconnected`. The handler stops there,
so it never sends `sse.close` for a stream cut short.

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

## Raw ASGI

**PAGI advantage.** Three fixed messages make manual SSE framing look easy. Try putting a
newline in a reading. The Python app would have to prefix each data line
and finish the event with a blank line. PAGI accepts the event and data
separately and gives the server that job.

```python
# These are fixed, single-line values.
for event, data in [("tick", "1"), ("tick", "2"), ("done", "finished")]:
    await asyncio.sleep(1)
    body = f"event: {event}\ndata: {data}\n\n".encode()
    await send({"type": "http.response.body", "body": body, "more_body": True})
await send({"type": "http.response.body", "body": b""})
```

Both versions let the short sleep finish. On an ASGI server that silently
discards late writes this finite feed may run to completion after the tab
closes. [Example 21](../21-sse-endings/README.md#raw-asgi) watches for a
disconnect during the pause.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/05-sse-broadcaster app:app --port 5000 --lifespan off
```

## Spec References

- SSE scope/events – `PAGI::Spec::Www`
