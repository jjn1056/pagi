# 21 – SSE Endings (every way a stream can end)

Only the wait for a tick goes inside `cancel_on_end`. On a source
failure the application sends a friendly `error` event and closes if
still connected. A failure sending a tick, the error event or the close
propagates to the caller. There is no recovery send for a transport or
middleware error. The handler disarms its deadline on every exit.

## Quick Start

Run from the PAGI root with a WWW 0.7 server. [Handler](app.pl)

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
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?n=5&fail=2'   # feed failed ...; an error event
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?every=3'      # ... idle_timeout
curl -N -H 'Accept: text/event-stream' 'http://localhost:5021/?deadline=2'   # ... app_abort (gave up after 2s)
```

Stop the server while a stream is open to see `server_shutdown`. A client
that stops reading (`?size=65536&every=0` from a client that never reads)
ends with `write_timeout`, or `idle_timeout` if that limit fires first: with
nothing moving, whichever timer is shorter wins.

## Spec References

- `cancel_on_end`, `is_connected`, Standard Disconnect Reasons – `PAGI::Spec::Www`
- SSE scope and events – `PAGI::Spec::Www`
