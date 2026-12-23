# 02 – Streaming Response with Disconnect Handling

Shows how to:
- Start streaming immediately without reading the request body.
- Use `$more` to pause between chunks and mark the final chunk with `more => 0`.
- Emit `http.response.trailers` when `trailers => 1` was advertised.
- Log early departures with `on_disconnect`, even during a pause.

If the client leaves during a pause, the handler can afford to wait
out that second. The next `await $send->(...)` fails with
`pagi.disconnected` and the handler never reaches the trailers.
For a wait that could last minutes, see [SSE endings](../21-sse-endings/README.md).

## Quick Start

Run the [handler](app.pl) from the PAGI root.

**1. Start the server:**

```bash
pagi-server --app examples/02-streaming-response/app.pl --port 5000
```

**2. Demo with curl:**

```bash
# Watch chunks stream in (one per second)
curl -N http://localhost:5000/
# => Chunk 1
# => Chunk 2
# => Chunk 3

# Press Ctrl+C after the first chunk, during the one-second pause.
curl -N http://localhost:5000/
# The app logs "Client left early: client_closed", lets the pause finish
# and stops at the next send.
```

## Raw ASGI

**PAGI advantage.** The chunk loop is the same. The difference shows up if you press Ctrl-C
during the pause. PAGI can log the reason immediately without touching
the request body. Keeping `receive` untouched in ASGI means waiting for
a write error, which some servers never raise.

```python
chunks = 3
for n in range(1, chunks + 1):
    more = n < chunks
    await send({"type": "http.response.body",
                "body": f"Chunk {n}\n".encode(), "more_body": more})
    if more:
        await asyncio.sleep(1)
```

The Python app checks for the [trailers extension](https://asgi.readthedocs.io/en/latest/extensions.html#http-trailers)
before promising trailers. Try `curl --http1.1 -iN -H 'TE: trailers' localhost:5000/`.
A server without the extension sends just the three chunks.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/02-streaming-response app:app --port 5000 --lifespan off
```

## Spec References

- HTTP events, trailers, disconnect – `PAGI::Spec::Www`
- Cancellation semantics – `PAGI::Spec`
