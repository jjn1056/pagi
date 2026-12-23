import asyncio
import itertools


async def app(scope, receive, send):
    if scope["type"] == "lifespan":
        await receive()
        stats = scope["state"]["sessions"] = {"ids": itertools.count(1), "saved": 0}
        await send({"type": "lifespan.startup.complete"})
        await receive()
        print(f"Shutdown, {stats['saved']} sessions saved")
        await send({"type": "lifespan.shutdown.complete"})
        return

    if scope["type"] != "websocket":
        raise ValueError(scope["type"])
    if (await receive())["type"] != "websocket.connect":
        return
    await send({"type": "websocket.accept"})
    stats = scope["state"]["sessions"]
    session = next(stats["ids"])
    messages = []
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
