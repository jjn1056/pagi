async def app(scope, receive, send):
    if scope["type"] != "websocket":
        raise ValueError(scope["type"])
    if (await receive())["type"] != "websocket.connect":
        return
    await send({"type": "websocket.accept"})

    while True:
        frame = await receive()
        if frame["type"] == "websocket.disconnect":
            print("Client closed", frame["code"], frame.get("reason", ""))
            return
        if frame.get("text") == "bye":
            await send({"type": "websocket.close", "code": 1000})
            print("We said goodbye")
            return
        key = "text" if frame.get("text") is not None else "bytes"
        await send({"type": "websocket.send", key: frame[key]})
