# 21 – SSE Endings (every way a stream can end)

The [SSE broadcaster](../05-sse-broadcaster/README.md) can afford to wait
out a one-second pause. With `?every=300`, the next tick here could be five
minutes away. To release the handler promptly, register one `on_end`
callback for the stream. It cancels only this handler's pending timer.
The handler still awaits any send already in progress, including middleware.

This example shows the extra bookkeeping with raw Futures. If a source
can wait forever for a message, arrange for the subscription to wake its
reader on disconnect. Otherwise the handler may never reach cleanup.

Try `?n=5&fail=2` to see one tick followed by an `error` event. The simulated
feed fails its second read with the category `feed.unavailable`. The
`->catch` on that read handles just this category and awaits the error
event before closing the stream. If the timer, middleware or any send
fails, the failure reaches the caller. The handler disarms its deadline
on every exit.

## Quick Start

Run the [handler](app.pl) from the PAGI root.

Start the server with short limits, so the timeouts happen in seconds:

```bash
pagi-server --app examples/21-sse-endings/app.pl --port 5021 \
  --sse-idle-timeout 2 --write-timeout 2
```

From an uninstalled PAGI-Server checkout, add `-I /path/to/PAGI-Server/lib`.
Each case is a query string; the app logs how each stream ended:

```bash
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?n=3'          # feed completed: 3 ticks
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/'              # Ctrl-C: ... client_closed
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?every=300'    # ... idle_timeout after 2s, well before the tick
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?n=5&fail=2'   # feed failed ...; an error event
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?every=3'      # ... idle_timeout
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?deadline=2'   # ... app_abort (gave up after 2s)
```

Stop the server while a stream is open to see `server_shutdown`. A client
that stops reading (`?size=65536&every=0` from a client that never reads)
ends with `write_timeout`, or `idle_timeout` if that limit fires first: with
nothing moving, whichever timer is shorter wins.

## Spec References

- `on_end`, `is_connected`, Standard Disconnect Reasons – `PAGI::Spec::Www`
- SSE scope and events – `PAGI::Spec::Www`
