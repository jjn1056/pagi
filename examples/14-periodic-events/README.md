# 14 – Periodic Events

The worker publishes a tick every two seconds and counts a heartbeat every
five seconds. Open two requests to `/next` and close one. The other request
still gets its tick. Both timers keep running even when nobody is listening.

The lifespan handler owns both loops. Each call to `every` returns a Future
that stays pending across ticks. The example expects the two standard
lifespan events, startup followed by shutdown.

```perl
await Future->wait_any(
    every(2, sub { $hub->publish }),
    every(5, sub { $hub->beat }),
    $receive->(),  # lifespan.shutdown
);
```

`wait_any` cancels the remaining work when one Future finishes. That fits
here because the worker can stop both timers on shutdown. If either loop
fails, the other stops and the error reaches the lifespan handler. Each
loop uses `Future::IO->sleep` so the server can choose the event loop.

## Routes

- `GET /` – returns the current `count` (ticks) and `beats` (the second source)
  immediately.
- `GET /next` waits for the next tick, replies once and returns.
- `GET /stream` sends ticks as NDJSON lines (`{"tick":N}`). It subscribes again
  after each send finishes. A slow viewer misses ticks during that send.

Both routes wait for the same tick. Each viewer gets its own end observer.

```perl
my $tick = await Future->wait_any(
    also => $hub->next_tick,
    $conn->end_future,
);
last unless $conn->is_connected;
```

`also =>` protects the Future that follows it. If one viewer leaves,
the worker can still deliver the tick to everyone else. If the tick
arrives first, `wait_any` cancels that viewer's end observer. Create a
fresh observer on the next iteration. Await each send separately so
any middleware can finish or report an error.

## Sharing state with the background source

Each request gets a shallow copy of the lifespan `state`. The worker
stores a single `TickHub` there, so every copy points to the same hub.
The first viewer to ask for a tick creates a Future. Other viewers
share it. The hub removes it **before** calling `done`, so a viewer
that resumes inside `done` can immediately ask for the next tick.

A pending tick can retain a callback record for each departed viewer
until it fires. Here that normally takes at most two seconds. For a
source that can stay quiet indefinitely, use a subscription you can
remove on disconnect.

Compare [example 17](../17-event-middleware/README.md) when middleware
needs to deliver ticks through `$receive`.

Requires Perl 5.40 or newer and [Future 0.51 or newer](https://metacpan.org/pod/Future#CONVERGENT-FUTURES).
See the local [cpanfile](cpanfile).

## Quick Start

**1. Start the server:**

```bash
pagi-server --app examples/14-periodic-events/app.pl --port 5014
```

From an uninstalled PAGI-Server checkout, add `-I /path/to/PAGI-Server/lib`:

```bash
perl -I /path/to/PAGI-Server/lib /path/to/PAGI-Server/bin/pagi-server \
  --app examples/14-periodic-events/app.pl --port 5014
```

**2. Demo with curl:**

```bash
curl -s localhost:5014/ ; echo
# => {"count":1,"beats":0,"hint":"GET /next to wait for the next tick"}

time curl -s localhost:5014/next ; echo
# => {"tick":2}   (blocks up to ~2s, then wakes on the next tick)

curl -s localhost:5014/ ; echo
# => {"count":2,"beats":1,...}   (both sources advanced while you waited)

# Watch the live stream -- one line per tick, until you Ctrl-C:
curl -N localhost:5014/stream
# => {"tick":3}
# => {"tick":4}
# => {"tick":5}      (a new line every ~2s, driven by the background source)
```

## Scope: one node, one process

For teaching, this example deliberately runs as a **single process on a single
node** — that is exactly what makes the in-memory `TickHub` a valid place for the
source and the requests to rendezvous.

The moment there is more than one process, an in-memory hub stops being shared:

- **Multiple workers** (`--workers N`): each worker is a separate process running
  its own lifespan, so each has its own `TickHub` and ticker. A streaming
  connection is pinned to one worker and stays internally consistent, but the
  `count` differs between workers and two clients can land on different ones.
- **Multiple nodes** (e.g. scaling pods on Kubernetes): the same thing across
  hosts — nothing in `$scope->{state}` crosses a process or a machine boundary.

To share one feed across workers or hosts, use a source they can all
reach, such as a message broker.

## Raw ASGI

**Same.** Viewers waiting for the same tick share a Future. Close one of two
requests to `/next` and the other still gets the tick.

```python
tick = hub.next_tick
# wait leaves the worker's Future alone when this viewer exits.
await asyncio.wait({tick, gone}, return_when=asyncio.FIRST_COMPLETED)
if gone.done():
    return gone.result()
data = {"tick": tick.result()}
```

[asyncio.wait](https://docs.python.org/3/library/asyncio-task.html#asyncio.wait)
leaves both inputs alone and removes its callbacks when the wait ends.
Python keeps a task reading for `http.disconnect` across ticks. Perl
protects the shared tick with `also =>` and asks the connection for a
fresh end observer on each wait.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/14-periodic-events app:app --port 5014 --lifespan on
```

## Spec References

- Writing your own event source – `PAGI::EventLoops` (the chain/tree-of-futures section)
- Lifespan scope and shared state – `PAGI::Spec::Lifespan`
- Defining your own events – `PAGI::Spec::Extensions` ("Defining your own events")
