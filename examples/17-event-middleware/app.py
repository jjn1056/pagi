import asyncio
import json


def with_ticks(inner):
    async def middleware(scope, receive, send):
        if scope["type"] == "lifespan":
            await receive()
            hub = scope["state"]["hub"] = {"tick": asyncio.get_running_loop().create_future()}

            async def publish():
                count = 0
                while True:
                    await asyncio.sleep(2)
                    count += 1
                    hub["tick"].set_result({"type": "tick", "count": count})
                    hub["tick"] = asyncio.get_running_loop().create_future()

            async with asyncio.TaskGroup() as group:
                worker = group.create_task(publish())
                await send({"type": "lifespan.startup.complete"})
                await receive()
                worker.cancel()
            await send({"type": "lifespan.shutdown.complete"})
            return

        if scope["type"] != "http":
            raise ValueError(scope["type"])
        hub = scope["state"]["hub"]
        incoming = tick = None
        ready = set()

        async def next_event():
            nonlocal incoming, tick, ready
            if not ready:
                if incoming is None:
                    incoming = asyncio.create_task(receive())
                if tick is None:
                    tick = hub["tick"]
                ready, _ = await asyncio.wait({incoming, tick},
                                              return_when=asyncio.FIRST_COMPLETED)
            # Prefer input on a tie. Keep the other result for the next read.
            if incoming in ready:
                ready.remove(incoming)
                event = incoming.result()
                incoming = None
                return event
            ready.remove(tick)
            event = tick.result()
            tick = None
            return event.copy()  # A reader may annotate its own tick.

        try:
            await inner(scope, next_event, send)
        finally:
            # Outermost middleware owns the raw read. The worker owns the tick.
            if incoming is not None:
                incoming.cancel()
                await asyncio.gather(incoming, return_exceptions=True)

    return middleware


@with_ticks
async def app(scope, receive, send):
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"application/x-ndjson")]})
    while True:
        event = await receive()
        if event["type"] == "http.disconnect":
            return
        if event["type"] == "tick":
            body = (json.dumps({"tick": event["count"]}) + "\n").encode()
            await send({"type": "http.response.body", "body": body, "more_body": True})
