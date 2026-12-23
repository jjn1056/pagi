async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])

    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})
    for n in range(1, 4):
        await send({"type": "http.response.body",
                    "body": f"Line {n}\n".encode(), "more_body": n < 3})
