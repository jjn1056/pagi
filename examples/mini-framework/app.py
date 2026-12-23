import asyncio
import inspect
import re


class Nano:
    def __init__(self):
        self.routes = []

    def route(self, method, path):
        parts = [f"(?P<{s[1:]}>[^/]+)" if s.startswith(":") else re.escape(s)
                 for s in path.split("/")]
        pattern = re.compile("/".join(parts))

        def register(handler):
            self.routes.append((method, pattern, handler))
            return handler

        return register

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            raise ValueError(scope["type"])
        status, reply = 404, "Not Found\n"
        for method, pattern, handler in self.routes:
            match = pattern.fullmatch(scope["path"])
            if method == scope["method"] and match:
                status = 200
                reply = handler(scope, receive, **match.groupdict())
                if inspect.isawaitable(reply):
                    reply = await reply
                if reply is None:  # The slow route observed a disconnect.
                    return
                break

        body = reply.encode()
        await send({"type": "http.response.start", "status": status, "headers": [
            (b"content-type", b"text/plain; charset=utf-8"),
            (b"content-length", str(len(body)).encode())]})
        await send({"type": "http.response.body", "body": body})


app = Nano()


@app.route("GET", "/")
def home(scope, receive):
    return "Hello from a web framework built on ASGI!\n"


@app.route("GET", "/hello/:name")
def hello(scope, receive, name):
    return f"Hello, {name}!\n"


@app.route("GET", "/slow/:secs")
async def slow(scope, receive, secs):
    # This route owns the raw input. It needs no request body.
    seconds = int(secs)
    try:
        async with asyncio.timeout(seconds):
            while (await receive())["type"] != "http.disconnect":
                pass
    except TimeoutError:
        return f"Waited {seconds}s without blocking another request.\n"
    return None
