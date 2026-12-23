# 17 – Event Middleware (delivering your own events through `$receive`)

The middleware adds `tick` events to the HTTP input stream. The
application dispatches on `type`. If another layer finishes the response,
`$receive` returns `http.disconnect`. The handler checks for it before
skipping events other than ticks. Otherwise the loop could keep reading
the same end event without pausing.

If the client leaves, the pending read or write fails with `pagi.disconnected`.
The middleware logs the departure with `on_disconnect`, so it can
observe the interruption without consuming input or catching the failure.

When just the handler needs the source, [example 14](../14-periodic-events/README.md)
shows a direct subscription.

## How it fits together

`with_ticks` starts a ticker at lifespan startup and stops it on shutdown.
Each request uses one selector to watch a protocol receive and the shared
tick. When a tick wins, the selector keeps the same pending receive.
Starting a fresh race against that receive on every tick would either
cancel it or add a callback to it on each pass.

Why use `Future->wait_any(also => $hub->next_tick)` with just one
Future? It gives the request a private wait it can cancel on exit.
The worker still delivers the tick to the other readers. The same
pattern lets a caller cancel a single read while the middleware keeps
the pending selection for the next call.

Place this wrapper directly over the server receive. It cancels its
unused server read on exit. If another layer has already accepted input
and started work, await that layer as in [example 18](../18-bidirectional-websocket/README.md#wrapped-receives).

This example assumes a single reader. Finish or cancel one call to
`$receive` before starting another. A disconnect that arrives between
cancellation and retry is still waiting for the reader.

A selection can return both results. The wrapper hands back one event
per call and saves the other for the next call. It replaces only consumed
waits, propagates failures and releases outstanding waits when the inner
application finishes.

Requires Perl 5.40 or newer and `Future::Selector`. See the local [cpanfile](cpanfile).

## Routes

- `GET /` – a long-running NDJSON stream. Each background tick arrives through
  `$receive` as a `{type=>'tick'}` event and is emitted as one line
  (`{"tick":N}`), until the client disconnects.

## Quick Start

```bash
pagi-server --app examples/17-event-middleware/app.pl --port 5017
```

From an uninstalled PAGI-Server checkout, add `-I /path/to/PAGI-Server/lib`:

```bash
perl -I /path/to/PAGI-Server/lib /path/to/PAGI-Server/bin/pagi-server \
  --app examples/17-event-middleware/app.pl --port 5017
```

Watch the stream (one line per tick, ~every 2s, until you Ctrl-C):

```bash
curl -N localhost:5017/
# => {"tick":1}
# => {"tick":2}
# => {"tick":3}
```

## Scope: one node, one process

Like `14-periodic-events`, the ticker is in-memory and **per process**: in
multi-worker (`--workers N`) or multi-node deployments each process has its own.
Use a shared external source if the same tick must reach multiple workers.

## Raw ASGI

**Same.** Both wrappers must remember the pending receive when a tick wins.
They must also save a simultaneous tick when they deliver input first.
The Python wrapper uses the set returned by `asyncio.wait`. The Perl
wrapper uses a batch from `Future::Selector`. Readers share the wait for a
tick. Each gets its own event so middleware can add a field without
changing another request's tick.

```python
async def next_event():
    nonlocal incoming, tick, ready
    if not ready:
        if incoming is None:
            incoming = asyncio.create_task(receive())
        if tick is None:
            tick = hub["tick"]
        ready, _ = await asyncio.wait({incoming, tick},
                                      return_when=asyncio.FIRST_COMPLETED)
```

Both versions sit directly over a raw server receive. PAGI can also
log a departure through an independent callback. In ASGI, this layer
finds out when it reads `http.disconnect` or a write fails.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/17-event-middleware app:app --port 5017 --lifespan on
```

## Spec References

- Keeping input across ticks – `PAGI::EventLoops`
- Application-owned subscription – `examples/14-periodic-events`
- Lifespan scope and shared state – `PAGI::Spec::Lifespan`
