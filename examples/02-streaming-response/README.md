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

## Spec References

- HTTP events, trailers, disconnect – `PAGI::Spec::Www`
- Cancellation semantics – `PAGI::Spec`
