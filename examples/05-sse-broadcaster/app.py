import asyncio


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])

    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/event-stream")]})
    # These are fixed, single-line values.
    for event, data in [("tick", "1"), ("tick", "2"), ("done", "finished")]:
        await asyncio.sleep(1)
        body = f"event: {event}\ndata: {data}\n\n".encode()
        await send({"type": "http.response.body", "body": body, "more_body": True})
    await send({"type": "http.response.body", "body": b""})
