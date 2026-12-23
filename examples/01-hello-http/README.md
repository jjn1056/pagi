# 01 – Hello HTTP

Demonstrates the minimum PAGI HTTP app: accept only `scope->{type} eq 'http'`, send `http.response.start`, then a single `http.response.body` event.

## Quick Start

**1. Start the server:**

```bash
pagi-server --app examples/01-hello-http/app.pl --port 5000
```

**2. Demo with curl:**

```bash
curl http://localhost:5000/
# => Hello from PAGI
```

## Raw ASGI

**Same.** Both applications send a status and headers, then one body. Python uses
bytes for the header pairs and payload. Omitting `more_body` ends the
response just as `more => 0` does in Perl.

```python
async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])

    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})
    await send({"type": "http.response.body", "body": b"Hello from ASGI"})
```

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/01-hello-http app:app --port 5000 --lifespan off
```

## Spec References

- Core scope & application contract – `PAGI::Spec`
- HTTP response events – `PAGI::Spec::Www`
