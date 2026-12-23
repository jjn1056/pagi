import asyncio

import uvicorn
import uvloop


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])
    await asyncio.sleep(1)
    loop = type(asyncio.get_running_loop()).__module__
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})
    await send({"type": "http.response.body", "body": f"Ticked on {loop}\n".encode()})


if __name__ == "__main__":
    server = uvicorn.Server(uvicorn.Config(app, port=5016, lifespan="off"))
    uvloop.run(server.serve())
