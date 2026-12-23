# 13 – Flow Control (conflation under backpressure)

This SSE feed uses `$scope->{'pagi.transport'}` to see how many bytes the
server has queued for a client. When the backlog grows, the app skips new
readings to give the buffer time to drain. The app can't retract older
readings already queued for delivery.

This is the conflation recipe from `PAGI::Cookbook` ("Flow Control"), shown over
SSE so you can try it with `curl`. The cookbook's version uses WebSocket; the
pattern is identical.

## Quick Start

**1. Start the server:**

```bash
pagi-server --app examples/13-flow-control/app.pl --port 5000
```

**2. Fast client — the feed stays healthy (nothing skipped):**

```bash
curl -N -H "Accept: text/event-stream" http://localhost:5000/
```

The server log shows `[healthy] sent=… skipped=0`.

**3. Slow client — watch it conflate.** Limit the reader to about 2 KB/s.
When the server's output buffer crosses the threshold, look for
`CONFLATING` and a rising `skipped` count.

```bash
curl -N --limit-rate 2000 -H "Accept: text/event-stream" http://localhost:5000/
```

```
[CONFLATING] sent=… skipped=… buffered=…
```

## How it works

Each simulated reading takes 20 ms. The handler checks the connection
after each reading. If it sends the reading, it waits for that send to
finish before taking the next sample.

`buffered_amount` reports the bytes queued for the client but not yet on the
wire. The app skips a send whenever that exceeds half of `high_water_mark`.
If the server supplies only `buffered_amount`, the app uses 32 KiB. Without
`pagi.transport`, it relies on awaiting each send. See the cookbook for
sources that can pause and resume using `on_high_water` and `on_drain`.

## Raw ASGI

**PAGI advantage.** Both apps take one reading at a time and await each
send. With `pagi.transport`, Perl can skip a reading before the server
starts delaying writes. Standard ASGI has no buffered byte count, so
Python sends each reading and lets the server slow down the loop.

```python
while not gone.done():
    reading = await current_reading()
    if gone.done():
        break
    body = f"event: reading\ndata: {reading}\n\n".encode()
    await send({"type": "http.response.body", "body": body, "more_body": True})
```

Throttle the client as above. When the write buffer fills,
[Uvicorn delays the return from `send`](https://uvicorn.dev/server-behavior/#write-flow-control).
Watch the time between Python's log lines grow. Each line represents
50 completed sends. The only background task listens for `http.disconnect`.

A sensor that keeps producing readings during a slow send would need a
different design in either language. For example, a separate sampler
could keep just the newest unsent reading in a one-slot queue.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/13-flow-control app:app --port 5000 --lifespan off
```

## Spec References

- Transport flow control – `PAGI::Spec::Www` ("Transport Flow Control")
- Flow Control recipes – `PAGI::Cookbook`
- SSE scope/events – `PAGI::Spec::Www`
