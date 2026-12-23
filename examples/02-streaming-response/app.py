import asyncio


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])

    trailers = "http.response.trailers" in scope.get("extensions", {})
    headers = [(b"content-type", b"text/plain")]
    if trailers:
        headers.append((b"trailer", b"x-stream-complete"))

    # Leave receive untouched. We can log a failed write, even though
    # we can't observe the moment the client leaves during a pause.
    try:
        await send({"type": "http.response.start", "status": 200,
                    "headers": headers, "trailers": trailers})
        chunks = 3
        for n in range(1, chunks + 1):
            more = n < chunks
            await send({"type": "http.response.body",
                        "body": f"Chunk {n}\n".encode(), "more_body": more})
            if more:
                await asyncio.sleep(1)

        if trailers:
            await send({"type": "http.response.trailers",
                        "headers": [(b"x-stream-complete", b"1")]})
    except OSError as error:
        print(f"Stream write failed: {error}")
        raise
