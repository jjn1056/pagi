# 06 – Lifespan & Shared State

Single PAGI app that handles both `lifespan` and `http` scopes:
- Stores a greeting in `scope->{state}` during `lifespan.startup`.
- Reuses that state when handling HTTP requests.
- Responds to `lifespan.shutdown` cleanly.

## Quick Start

**1. Start the server:**

```bash
pagi-server --app examples/06-lifespan-state/app.pl --port 5000
```

You should see startup message in the server logs indicating lifespan initialization.

**2. Demo with curl:**

```bash
# Request uses state initialized during lifespan.startup
curl http://localhost:5000/
# => Hello from lifespan via shared state

# Make multiple requests - all use the same shared state
curl http://localhost:5000/
curl http://localhost:5000/
```

**3. Test shutdown:**

Press Ctrl+C to stop the server and observe the clean shutdown sequence in the logs.

## Raw ASGI

**Same.** Both apps expect startup followed by shutdown. Startup writes
the greeting once. Requests read it from their own copy
of the state. Both protocols use a shallow copy, so a nested pool or hub
would still be shared within the worker.

```python
if scope["type"] == "lifespan":
    await receive()  # lifespan.startup
    if "state" in scope:
        scope["state"]["greeting"] = "Hello from lifespan"
    await send({"type": "lifespan.startup.complete"})

    await receive()  # lifespan.shutdown
    await send({"type": "lifespan.shutdown.complete"})
    return
```

ASGI [lifespan state](https://asgi.readthedocs.io/en/latest/specs/lifespan.html#lifespan-state)
is optional. The Python app falls back to `Hello` if the server omits it.
Changing one request's greeting leaves the next request's greeting alone.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/06-lifespan-state app:app --port 5000 --lifespan on
```

## Spec References

- Lifespan events – `PAGI::Spec::Lifespan`
- HTTP events – `PAGI::Spec::Www`
