# 21 – SSE Endings (every way a stream can end)

The [SSE broadcaster](../05-sse-broadcaster/README.md) can afford to wait
out a one-second pause. With `?every=300`, the next tick here could be five
minutes away. The handler can stop waiting as soon as the tab closes.

```perl
await Future->wait_any(Future::IO->sleep($interval), $conn->end_future);
last unless $conn->is_connected;
```

Both waits belong to this iteration. Disconnect cancels the timer.
If the timer fires first, `wait_any` cancels the end observer. The next
iteration gets a fresh one. The handler awaits each send separately,
including any middleware. See [example 14](../14-periodic-events/README.md)
when a wait includes work shared by several clients.

Try `?n=5&fail=2` to see one tick followed by an `error` event. The simulated
feed fails its second read with the category `feed.unavailable`. The
`->catch` on that read handles just this category and awaits the error
event before closing the stream. If the tick timer, middleware or any
send fails, the failure reaches the caller.

With `?every=300&deadline=1`, the handler gives up after one second.
`$conn->abort` wakes the feed if it's waiting for the next tick. If a
send or close is already in progress, the handler still awaits it so
any middleware can finish and report errors. When the feed ends first,
the handler cancels the deadline timer.

## Quick Start

The [handler](app.pl) uses `WWW::Form::UrlEncoded` to read the query
parameters. Install the example's dependencies from the PAGI root.

```bash
cpanm --installdeps ./examples/21-sse-endings
```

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
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?deadline=1'   # ... app_abort (gave up after 1s)
```

Stop the server while a stream is open to see `server_shutdown`. A client
that stops reading (`?size=65536&every=0` from a client that never reads)
ends with `write_timeout`, or `idle_timeout` if that limit fires first: with
nothing moving, whichever timer is shorter wins.

## Raw ASGI

**Mixed.** For the quiet feed, Python can put a timeout on the wait itself. A
single task named `gone` reads until `http.disconnect`. Each timeout
leaves that reader running. Perl can observe the connection directly
without reading from the request's input channel.

```python
# A timeout leaves the single reader alive for the next tick.
pause = interval if end is None else min(interval, end - loop.time())
await asyncio.wait({gone}, timeout=max(0, pause))
if gone.done():
    break
if end is not None and loop.time() >= end:
    outcome = "reached deadline"
    break
```

The client can also leave during the last tick or error event. Both
apps await that send and check for a disconnect before closing. Python
then cancels its private reader if still pending and checks for errors
during cleanup.

Try `curl -N -H 'Accept: text/event-stream' 'localhost:5021/?every=300&deadline=1'`.
The one-second deadline beats the two-second idle timeout above.
PAGI's `abort` ends the scope with
`app_abort`. The ASGI app ends the response normally. Its deadline
cannot interrupt a blocked write and it has no standard idle or write
timeout reason.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/21-sse-endings app:app --port 5021 --lifespan off
```

## Spec References

- `end_future`, `is_connected`, Standard Disconnect Reasons – `PAGI::Spec::Www`
- SSE scope and events – `PAGI::Spec::Www`
