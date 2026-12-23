import re


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})

    count = total = 0
    partial = b""
    while True:
        event = await receive()
        if event["type"] == "http.disconnect":
            return
        lines = (partial + event.get("body", b"")).split(b"\n")
        if event.get("more_body"):
            partial = lines.pop()

        for line in lines:
            number = line.strip()
            if not number:
                continue
            if not re.fullmatch(rb"-?[0-9]+", number):
                raise ValueError("Expected an integer")
            count += 1
            total += int(number)
            await send({"type": "http.response.body", "more_body": True,
                        "body": b"got " + number + f", total {total}\n".encode()})
        if not event.get("more_body"):
            break

    unit = "number" if count == 1 else "numbers"
    await send({"type": "http.response.body",
                "body": f"done: {count} {unit}, total {total}\n".encode()})
