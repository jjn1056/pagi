import asyncio
import time

import uvicorn


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})
    await send({"type": "http.response.body", "body": b"Hello from embedded Uvicorn\n"})


async def host():
    while True:
        await asyncio.sleep(2)
        print("[host app] tick at", time.time())


async def main():
    server = uvicorn.Server(uvicorn.Config(app, port=5015, lifespan="off"))
    async with asyncio.TaskGroup() as group:
        ticker = group.create_task(host())
        try:
            await server.serve()
        finally:
            ticker.cancel()


if __name__ == "__main__":
    asyncio.run(main())
