# 19 – Cleaning Up When the Server Shuts Down

A WebSocket app that keeps a little state per connection (the messages it
received) and saves it when the connection ends:
- Tells a server shutdown (code `1012`, reason `server_shutdown`) from a client
  leaving.
- Saves each session asynchronously (a 0.2 s sleep stands in for a database or
  remote service).
- Prints a summary in `lifespan.shutdown`. The server waits for the
  connection handlers to return up to its shutdown deadline.

## Quick Start

**1. Start the server:**

```bash
pagi-server --app examples/19-shutdown-cleanup/app.pl --port 5000
```

**2. Connect two clients and type a few lines in each:**

```bash
websocat ws://127.0.0.1:5000/
```

Each line is answered with `noted: N`.

**3. Stop the server** with Ctrl+C. The log shows each session ending with
`server shutdown, code 1012`, then `saved N message(s)` for each, and only then
`shutdown: 2 session(s) saved`.

Close a client yourself instead and its session ends with `client left`.

The client can also leave while the app is sending `noted: 1`. If the
send fails, the handler keeps the message, waits for `save_session`
and then propagates the send failure. If the store also fails, the app
logs the first error and propagates the save failure. The shutdown
count includes only successful saves.

## With PAGI::Tools

The optional [with-cleanup.pl](with-cleanup.pl) uses the same protocol
events. It hands the message loop and the save to `with_cleanup` from
`PAGI::Utils`. With a version of PAGI::Tools that exports the helper, run

```sh
pagi-server --app examples/19-shutdown-cleanup/with-cleanup.pl --port 5000
```

To try a local Tools checkout, add `-I ../PAGI-Tools-rebuild/lib`
before `--app`.

Both versions await the save even if the last acknowledgement fails.
If the client left and the save fails, the caller sees the save error.
The difference shows up when two independent operations fail. If receive
middleware loses an audit write and the save also fails, `with_cleanup`
propagates the audit error and warns about the save. The raw example
propagates the save error and logs the audit error.

## Raw ASGI

**Mixed.** PAGI lets the app distinguish `server_shutdown` from a peer that supplied
the same Close code. ASGI reports the code and optional reason text.
Those fields alone cannot tell you who initiated shutdown.

```python
try:
    while True:
        event = await receive()
        if event["type"] == "websocket.disconnect":
            print(f"Session {session} closed with code {event['code']}")
            return
        messages.append(event.get("text") or "")
        await send({"type": "websocket.send", "text": f"noted: {len(messages)}"})
finally:
    await asyncio.sleep(0.2)  # Stand in for saving the session.
    stats["saved"] += 1
    print(f"Session {session} saved {len(messages)} messages")
```

The [ASGI lifespan shutdown event](https://asgi.readthedocs.io/en/latest/specs/lifespan.html)
follows connection closure. Check how long your server gives handlers
to finish. Both apps await the save on a disconnect or a failed read or
write after acceptance. Python puts the save in `finally`. Perl catches
the exception, awaits the save outside the loop and rethrows it.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/19-shutdown-cleanup app:app --port 5000 --lifespan on
```

## Spec References

- Shutdown order – `PAGI::Spec::Lifespan` ("Shutdown - receive event")
- WebSocket close on shutdown – `PAGI::Spec::Www` ("Disconnect - receive event")
