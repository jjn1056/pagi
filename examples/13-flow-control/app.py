import asyncio
import time


async def current_reading():
    await asyncio.sleep(0.02)
    return time.ctime() + " " + "." * 2000


async def disconnected(receive):
    # This GET has no other reader. Uvicorn can return from send()
    # silently after a disconnect, so listen for the event as well.
    while (await receive())["type"] != "http.disconnect":
        pass


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/event-stream")]})

    sent = 0
    async with asyncio.TaskGroup() as group:
        gone = group.create_task(disconnected(receive))
        while not gone.done():
            reading = await current_reading()
            if gone.done():
                break

            # The Perl example can check $transport->buffered_amount here
            # and skip this reading. Standard ASGI exposes no byte count.
            # Both apps wait for send to finish before sampling again.
            # A separate sampler and queue would keep sampling during a slow send.
            body = f"event: reading\ndata: {reading}\n\n".encode()
            await send({"type": "http.response.body", "body": body, "more_body": True})
            sent += 1
            if sent % 50 == 0:
                print(f"sent={sent}")
