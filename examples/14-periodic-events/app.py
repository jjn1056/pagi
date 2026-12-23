import asyncio
import json


class Hub:
    def __init__(self):
        self.count = self.beats = 0
        self.next_tick = asyncio.get_running_loop().create_future()

    async def publish(self):
        while True:
            await asyncio.sleep(2)
            self.count += 1
            self.next_tick.set_result(self.count)
            self.next_tick = asyncio.get_running_loop().create_future()

    async def heartbeat(self):
        while True:
            await asyncio.sleep(5)
            self.beats += 1


async def lifespan(scope, receive, send):
    await receive()  # lifespan.startup
    hub = scope["state"]["ticks"] = Hub()
    async with asyncio.TaskGroup() as group:
        ticker = group.create_task(hub.publish())
        beat = group.create_task(hub.heartbeat())
        await send({"type": "lifespan.startup.complete"})
        await receive()  # lifespan.shutdown
        ticker.cancel()
        beat.cancel()
    await send({"type": "lifespan.shutdown.complete"})


async def disconnected(receive):
    while (await receive())["type"] != "http.disconnect":
        pass


async def app(scope, receive, send):
    if scope["type"] == "lifespan":
        return await lifespan(scope, receive, send)
    if scope["type"] != "http":
        raise ValueError(scope["type"])

    hub = scope["state"]["ticks"]
    path = scope["path"]
    stream = path == "/stream"
    data = {"count": hub.count, "beats": hub.beats,
            "hint": "GET /next to wait for the next tick"}
    if stream:
        await send({"type": "http.response.start", "status": 200,
                    "headers": [(b"content-type", b"application/x-ndjson")]})

    if stream or path == "/next":
        gone = asyncio.create_task(disconnected(receive))
        try:
            while True:
                tick = hub.next_tick
                # wait leaves the worker's Future alone when this viewer exits.
                await asyncio.wait({tick, gone}, return_when=asyncio.FIRST_COMPLETED)
                if gone.done():
                    return gone.result()
                data = {"tick": tick.result()}
                if not stream:
                    break
                await send({"type": "http.response.body", "more_body": True,
                            "body": (json.dumps(data) + "\n").encode()})
        finally:
            gone.cancel()
            await asyncio.gather(gone, return_exceptions=True)

    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"application/json")]})
    await send({"type": "http.response.body", "body": json.dumps(data).encode()})
