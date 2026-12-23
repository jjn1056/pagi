import asyncio


async def app(scope, receive, send):
    if scope["type"] != "websocket":
        raise ValueError(scope["type"])
    if (await receive())["type"] != "websocket.connect":
        return
    await send({"type": "websocket.accept"})

    count = 0
    incoming = asyncio.create_task(receive())
    tick = asyncio.create_task(asyncio.sleep(1))
    try:
        while True:
            ready, _ = await asyncio.wait({incoming, tick},
                                          return_when=asyncio.FIRST_COMPLETED)
            if incoming in ready:
                frame = incoming.result()
                if frame["type"] == "websocket.disconnect":
                    return
                text = frame.get("text")
                if text == "bye":
                    await send({"type": "websocket.close", "code": 1000})
                    return
                if text is not None:
                    await send({"type": "websocket.send", "text": "you said: " + text.upper()})
                incoming = asyncio.create_task(receive())

            if tick in ready:
                tick.result()
                count += 1
                await send({"type": "websocket.send", "text": f"server tick #{count}"})
                tick = asyncio.create_task(asyncio.sleep(1))
    finally:
        # This example owns a raw server read. A receive wrapper doing
        # required work needs a different shutdown agreement.
        tick.cancel()
        incoming.cancel()
        await asyncio.gather(tick, incoming, return_exceptions=True)
