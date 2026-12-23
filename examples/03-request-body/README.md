# 03 – Request Body Echo

Reads all `http.request` events, concatenates the body, and echoes it back. Demonstrates:
- Looping over `http.request` events with `more` handling.
- Including the bytes on the last event, even when it omits `more`.
- Letting an interrupted read fail before the app can echo a partial body.
- Building a response that reflects information from the request.

A clean `http.disconnect` can mean that another layer finished the
response early. The handler needs a complete upload, so it treats
that event as incomplete input. A lost connection fails the receive
itself with `pagi.disconnected`.

## Quick Start

**1. Start the server:**

```bash
pagi-server --app examples/03-request-body/app.pl --port 5000
```

**2. Demo with curl:**

```bash
# POST data and see it echoed back
curl -X POST http://localhost:5000/ -d "Hello, PAGI!"
# => You sent: Hello, PAGI!

# POST JSON data
curl -X POST http://localhost:5000/ \
  -H "Content-Type: application/json" \
  -d '{"message":"test"}'
# => You sent: {"message":"test"}

# POST from a file
echo "File contents here" | curl -X POST http://localhost:5000/ -d @-
# => You sent: File contents here
```

## Raw ASGI

**PAGI advantage.** On a complete upload the loops do the same work. On a broken upload
ASGI delivers an [HTTP disconnect event](https://asgi.readthedocs.io/en/latest/specs/www.html#disconnect-receive-event).
The explicit return below discards the bytes collected so far. A `break`
there would let the handler echo a partial body.

```python
body = bytearray()
while True:
    event = await receive()
    if event["type"] == "http.disconnect":
        return  # Discard the partial upload.
    body.extend(event.get("body", b""))
    if not event.get("more_body"):
        break
```

With PAGI WWW 0.8 an abnormal disconnect fails the pending read. The
Perl handler still checks the event type because middleware can complete
a response before the upload finishes. Neither app limits the body size.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/03-request-body app:app --port 5000 --lifespan off
```

## Spec References

- HTTP request/response events – `PAGI::Spec::Www`
