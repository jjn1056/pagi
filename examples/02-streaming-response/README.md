# 02 – Streaming Response with Disconnect Handling

Shows how to:
- Start streaming immediately without reading the request body.
- Use `$more` to pause between chunks and mark the final chunk with `more => 0`.
- Emit `http.response.trailers` when `trailers => 1` was advertised.
- Check the connection before and after each chunk and log early departures
  with `on_disconnect`.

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
# and skips the remaining chunks and trailers.
```

## Spec References

- HTTP events, trailers, disconnect – `PAGI::Spec::Www`
- Cancellation semantics – `PAGI::Spec`
