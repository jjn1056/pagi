async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])

    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})
    await send({"type": "http.response.body", "body": b"Hello from ASGI"})
