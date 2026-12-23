async def app(scope, receive, send):
    if scope["type"] == "lifespan":
        await receive()  # lifespan.startup
        if "state" in scope:
            scope["state"]["greeting"] = "Hello from lifespan"
        await send({"type": "lifespan.startup.complete"})

        await receive()  # lifespan.shutdown
        await send({"type": "lifespan.shutdown.complete"})
        return

    if scope["type"] != "http":
        raise ValueError(scope["type"])
    greeting = scope.get("state", {}).get("greeting", "Hello")
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})
    await send({"type": "http.response.body",
                "body": f"{greeting} via shared state".encode()})
