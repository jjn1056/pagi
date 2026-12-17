# 20 – Streaming Echo (an HTTP body in and out at once)

Upload one number per line. The server replies with the running total and sends progress ticks. The final request event stops the timer. A tick already in flight finishes before the summary.

A client that drops the connection halfway through a line causes a failed
receive. Only a final `http.request` lets the handler send a total.

The raw Future example uses one selector for input, the timer and scope end. Incoming traffic
leaves the timer running. Ticks leave the receive running, even if middleware
has taken a message off the wire and is still processing it. Each result
is consumed once before that source is registered again.

Each turn handles one event. If input and a tick are both ready, input
goes first. EOF stops the loop before it sends the queued tick. One
upload chunk can hold several lines, so the handler checks the connection
after each echo before sending another line or the final total.

On exit the loop releases its timer and end observer. The handler awaits
any receive still in middleware. If output fails while a server read is
waiting, the handler aborts a still-live scope to wake the read. If the
client left during a send and the input audit also failed, the audit
failure reaches the caller. For two independent failures the handler
reports the read error and propagates the original error.

Requires Perl 5.40 or newer and `Future::Selector`. See the local [cpanfile](cpanfile).

## Quick Start

Run the [handler](app.pl) from the PAGI root.

```bash
pagi-server --app examples/20-streaming-echo/app.pl --port 5020
```

From an uninstalled PAGI-Server checkout, add `-I /path/to/PAGI-Server/lib`:

```bash
perl -I /path/to/PAGI-Server/lib /path/to/PAGI-Server/bin/pagi-server \
  --app examples/20-streaming-echo/app.pl --port 5020
```

To watch both directions live, use the included client, which reads while it
writes:

```bash
perl examples/20-streaming-echo/client.pl 5020
#   0.2s  -> 5
#   0.2s  <- got 5, total 5
#   1.0s  <- tick 1: 1 numbers so far     <- on its own, between uploads
#   1.7s  -> 10
#   1.7s  <- got 10, total 15
#   2.0s  <- tick 2: 2 numbers so far
#   3.0s  <- tick 3: 2 numbers so far
#   3.4s  -> -3
#   3.4s  <- got -3, total 12
#   4.0s  -> (end of upload)
#   4.0s  <- done: 3 numbers, total 12
# (the timings vary a little: a fourth tick can land just as the upload ends)

perl examples/20-streaming-echo/client.pl 5020 leave   # hangs up after "10"
```

`curl` works too, but over HTTP/1.1 it prints the replies in bursts, each time
it sends more of its upload, so the order shows but not the timing:

```bash
(echo 5; sleep 1.5; echo 10; sleep 1.5; echo -3) | curl -sN -T - http://localhost:5020/
```

## Spec References

- Keeping input across ticks – `PAGI::EventLoops`
- Sends Are Sequential – `PAGI::Spec::Www`
