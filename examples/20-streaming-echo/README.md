# 20 – Streaming Echo (a running total during an upload)

Upload one integer per line. The [handler](app.pl) echoes each number
and the running total as soon as it has a complete line. You can see the
reply to `5` before the client sends `10`.

## Quick Start

Use Perl 5.40 or newer and the dependencies in the local [cpanfile](cpanfile).
From the PAGI root, start the server in one terminal.

```bash
pagi-server --app examples/20-streaming-echo/app.pl --port 5020
```

From an uninstalled PAGI-Server checkout, add `-I /path/to/PAGI-Server/lib`:

```bash
perl -I /path/to/PAGI-Server/lib /path/to/PAGI-Server/bin/pagi-server \
  --app examples/20-streaming-echo/app.pl --port 5020
```

In a second terminal, run the [client](client.pl). It pauses between
numbers. Watch for each reply (`<-`) before the next upload (`->`).
The server sends the final total only after the client finishes uploading.

```bash
perl examples/20-streaming-echo/client.pl 5020
#   0.2s  -> 5
#   0.2s  <- got 5, total 5
#   1.7s  -> 10
#   1.7s  <- got 10, total 15
#   3.4s  -> -3
#   3.4s  <- got -3, total 12
#   4.0s  -> (end of upload)
#   4.0s  <- done: 3 numbers, total 12
```

Now have the client hang up immediately after sending `10`.

```bash
perl examples/20-streaming-echo/client.pl 5020 leave
```

The client exits without waiting for the second reply. Under WWW 0.8,
the interrupted read or write fails with `pagi.disconnected`. That ends
the handler before it can send the summary.

## How the handler reads lines

A chunk can contain several lines or end halfway through a number.
If one chunk ends with `5\n1` and the next starts with `0\n`, the handler
echoes `5` right away and saves the `1` until it can read the rest of
`10`. It awaits each write before reading more.

The final request event completes the last line even without a trailing
newline. Each number is a string of decimal digits with an optional
minus sign. Both handlers ignore surrounding ASCII whitespace and skip
blank lines. A malformed line stops the stream, so the client can see
earlier echoes but no final total.

You can also try this with `curl`. Over HTTP/1.1 it may print the
replies in bursts. Here the last number has no trailing newline.

```bash
printf '5\n10\n-3' | curl -sN -T - http://localhost:5020/
```

## Raw ASGI

**Same.** Both servers can send the first total before the upload finishes.
Both apps have to keep a partial line across reads. Splitting `-3`
between `-` and `3` is a useful test of either parser.

Try `99999999999999999999` followed by `-001`. The second echo keeps
the leading zeroes and reports the exact total `99999999999999999998`.
Perl uses the core `Math::BigInt` module for the total. Python uses
its built-in `int`. For very long lines, Python's decimal conversion
limit can reject an input or a total that Perl accepts. Neither example
limits how much of an unfinished line it buffers.

```python
while True:
    event = await receive()
    if event["type"] == "http.disconnect":
        return
    lines = (partial + event.get("body", b"")).split(b"\n")
    if event.get("more_body"):
        partial = lines.pop()
```

Run the same [Perl client](client.pl) against the Python server.
The reply to `5` should appear before the client sends `10`. In
`leave` mode ASGI can report the departure as an event, while PAGI
WWW 0.8 fails the interrupted read. Neither should emit a final total
for an incomplete upload.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/20-streaming-echo app:app --port 5020 --lifespan off
```

## Spec References

- Complete request bodies and interrupted I/O in `PAGI::Spec::Www`
- Send Completion Contract in `PAGI::Spec`

For an example that also sends updates while the client is quiet, see
[18 – Bidirectional WebSocket](../18-bidirectional-websocket/README.md).
