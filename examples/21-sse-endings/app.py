import asyncio
from urllib.parse import parse_qsl


class FeedUnavailable(Exception):
    pass


async def read_tick(number, fail_at):
    if number == fail_at:
        raise FeedUnavailable(f"feed source failed at tick {number}")
    return number


async def disconnected(receive):
    # This GET leaves the request body to this one reader.
    while (await receive())["type"] != "http.disconnect":
        pass


async def emit(send, event, data):
    body = f"event: {event}\ndata: {data}\n\n".encode()
    await send({"type": "http.response.body", "body": body, "more_body": True})


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])
    q = dict(parse_qsl(scope["query_string"].decode()))
    interval = float(q.get("every", 0.5))
    limit = int(q.get("n", 0))
    fail_at = int(q.get("fail", 0))
    size = int(q.get("size", 0))
    deadline = float(q.get("deadline", 0))
    loop = asyncio.get_running_loop()

    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/event-stream")]})
    end = loop.time() + deadline if deadline else None
    gone = asyncio.create_task(disconnected(receive))
    ticks = 0
    outcome = "completed"
    try:
        while not limit or ticks < limit:
            # A timeout leaves the single reader alive for the next tick.
            pause = interval if end is None else min(interval, end - loop.time())
            await asyncio.wait({gone}, timeout=max(0, pause))
            if gone.done():
                break
            if end is not None and loop.time() >= end:
                outcome = "reached deadline"
                break

            try:
                ticks = await read_tick(ticks + 1, fail_at)
            except FeedUnavailable as error:
                outcome = f"failed ({error})"
                await emit(send, "error", "feed unavailable")
                break
            await emit(send, "tick", "x" * size if size else str(ticks))

        # The reader can also finish during the last tick or error send.
        if gone.done():
            outcome = "disconnected"
        else:
            await send({"type": "http.response.body", "body": b""})
    finally:
        gone.cancel()
        await asyncio.wait({gone})
        if not gone.cancelled():
            gone.result()  # Propagate a reader or cleanup failure.
    print(f"Feed {outcome} after {ticks} ticks")
