async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])

    body = bytearray()
    while True:
        event = await receive()
        if event["type"] == "http.disconnect":
            return  # Discard the partial upload.
        body.extend(event.get("body", b""))
        if not event.get("more_body"):
            break

    message = b"You sent: " + bytes(body) if body else b"No body provided"
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})
    await send({"type": "http.response.body", "body": message})
