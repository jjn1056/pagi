# 17 – Event Middleware (delivering your own events through `$receive`)

The middleware adds `tick` events to the HTTP input stream. The
application dispatches on `type`. A clean end delivers `http.disconnect`.
An interruption fails the pending read or write with `pagi.disconnected`.
The middleware logs the departure with `on_disconnect`, so it can
observe the interruption without consuming input or catching the failure.

When just the handler needs the source, [example 14](../14-periodic-events/README.md)
shows a direct subscription.

## How it fits together

`with_ticks` starts a ticker at lifespan startup and stops it on shutdown.
For each request, one selector watches a protocol receive and a subscription
to the next tick. If a tick arrives while another layer is processing input,
that receive stays alive. Replacing it could lose the message.

Place this wrapper directly over the server receive. It cancels its
unused server read on exit. If another layer has already accepted input
and started work, await that layer as in [example 20](../20-streaming-echo/README.md).

This example assumes a single reader. Finish or cancel one call to
`$receive` before starting another. If the reader cancels, the middleware
keeps the pending selection. A disconnect that arrives before the retry
is still waiting for the reader.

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

## Spec References

- Keeping input across ticks – `PAGI::EventLoops`
- Application-owned subscription – `examples/14-periodic-events`
- Lifespan scope and shared state – `PAGI::Spec::Lifespan`
