# 07 – Extension-Aware Streaming with FullFlush

The app sends three lines. When the server advertises
`$scope->{extensions}{fullflush}` it asks the server to flush after each
of the first two. The last line ends the response with `more => 0`.
Without the extension the same three lines go out in the same order.

## Quick Start

**1. Start the server:**

```bash
pagi-server --app examples/07-extension-fullflush/app.pl --port 5000
```

**2. Demo with curl:**

```bash
curl -N http://localhost:5000/
# => Line 1
# => Line 2
# => Line 3
```

A flush asks the server to write buffered output. A client or proxy can
still display several lines together.

## Raw ASGI

**Different.** ASGI requires each [body send](https://asgi.readthedocs.io/en/latest/specs/www.html#response-body-send-event)
to put its data in the server's send buffer before returning. There is
no standard ASGI event for requesting an extra flush. This is the
three-line fallback.

```python
await send({"type": "http.response.start", "status": 200,
            "headers": [(b"content-type", b"text/plain")]})
for n in range(1, 4):
    await send({"type": "http.response.body",
                "body": f"Line {n}\n".encode(), "more_body": n < 3})
```

PAGI lets the app ask for the extra step when the server advertises
`fullflush`. Neither contract tells you when a browser displayed a line.
See [example 02](../02-streaming-response/README.md#raw-asgi) for a
negotiated ASGI extension.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/07-extension-fullflush app:app --port 5000 --lifespan off
```

## Spec References

- Extension mechanism – `PAGI::Spec::Extensions`
- Fullflush example – `PAGI::Spec::Extensions` (the `fullflush` section)
