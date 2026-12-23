import asyncio
import json
import re
from pathlib import Path

from jobs import FINAL, TYPES, Runner


PUBLIC = Path(__file__).with_name("public")
FILES = {
    "/": ("index.html", b"text/html; charset=utf-8"),
    "/js/app.js": ("js/app.js", b"application/javascript"),
    "/css/style.css": ("css/style.css", b"text/css"),
}


async def lifespan(scope, receive, send):
    await receive()
    runner = scope["state"]["runner"] = Runner()
    async with asyncio.TaskGroup() as group:
        for _ in range(runner.capacity):
            group.create_task(runner.worker())
        await send({"type": "lifespan.startup.complete"})
        await receive()
        runner.stop()  # Wake idle workers. Active jobs finish in the group.
    await send({"type": "lifespan.shutdown.complete"})


async def reply(send, status, data, mime=b"application/json"):
    body = data if isinstance(data, bytes) else json.dumps(data).encode()
    await send({"type": "http.response.start", "status": status,
                "headers": [(b"content-type", mime)]})
    await send({"type": "http.response.body", "body": body})


def command(runner, message):
    kind = message.get("type")
    if kind == "get_state":
        return runner.snapshot()
    if kind == "get_job_types":
        return dict(type="job_types", job_types=TYPES)
    if kind == "create_job":
        job = runner.create(message)
        return dict(type="job_created_ack", job_id=job["id"])
    if kind == "cancel_job":
        number = int(message.get("job_id", 0))
        runner.cancel(number)
        return dict(type="job_cancelled_ack", job_id=number, success=True)
    if kind == "clear_completed":
        return dict(type="jobs_cleared_ack", cleared=runner.clear())
    if kind == "ping":
        return dict(type="pong", ts=message.get("ts"))
    raise ValueError("Unknown command")


async def dashboard(runner, receive, send):
    if (await receive())["type"] != "websocket.connect":
        return
    await send({"type": "websocket.accept"})

    async def write(data):
        await send({"type": "websocket.send", "text": json.dumps(data)})

    updates = asyncio.Queue(maxsize=128)
    runner.dashboards.add(updates)
    incoming = asyncio.create_task(receive())
    update = asyncio.create_task(updates.get())
    try:
        await write(runner.snapshot())
        while True:
            ready, _ = await asyncio.wait({incoming, update},
                                          return_when=asyncio.FIRST_COMPLETED)
            if incoming in ready:
                event = incoming.result()
                if event["type"] == "websocket.disconnect":
                    return
                try:
                    message = json.loads(event.get("text") or "")
                    if not isinstance(message, dict):
                        raise ValueError("Expected a JSON object")
                    response = command(runner, message)
                except (ValueError, TypeError) as error:
                    response = dict(type="error", message=str(error))
                if response["type"] == "queue_state":
                    # The snapshot includes queued updates and any one already read.
                    while not updates.empty():
                        updates.get_nowait()
                    if update.done():
                        update = asyncio.create_task(updates.get())
                await write(response)
                incoming = asyncio.create_task(receive())
            if update in ready:
                await write(update.result())
                update = asyncio.create_task(updates.get())
    finally:
        runner.dashboards.remove(updates)
        incoming.cancel()
        update.cancel()
        await asyncio.gather(incoming, update, return_exceptions=True)


async def disconnected(receive):
    while (await receive())["type"] != "http.disconnect":
        pass


async def progress(runner, job, receive, send):
    # Subscribe before the first await so a completion cannot slip past us.
    number = job["id"]
    queue = asyncio.Queue()
    queue.put_nowait(("status", job.copy()))
    if job["status"] in FINAL:
        name = "complete" if job["status"] == "completed" else job["status"]
        queue.put_nowait((name, job))
    viewers = runner.viewers.setdefault(number, set())
    viewers.add(queue)
    gone = asyncio.create_task(disconnected(receive))
    pending = asyncio.create_task(queue.get())
    try:
        await send({"type": "http.response.start", "status": 200, "headers": [
            (b"content-type", b"text/event-stream"), (b"cache-control", b"no-cache")]})
        while True:
            await asyncio.wait({gone, pending}, return_when=asyncio.FIRST_COMPLETED)
            if gone.done():
                return gone.result()
            event, data = pending.result()
            body = f"event: {event}\ndata: {json.dumps(data)}\n\n".encode()
            more = event in ("status", "progress")
            await send({"type": "http.response.body", "body": body, "more_body": more})
            if not more:
                return
            pending = asyncio.create_task(queue.get())
    finally:
        viewers.remove(queue)
        if not viewers:
            del runner.viewers[number]
        gone.cancel()
        pending.cancel()
        await asyncio.gather(gone, pending, return_exceptions=True)


async def create(runner, receive, send):
    body = bytearray()
    while True:
        event = await receive()
        if event["type"] == "http.disconnect":
            return
        body.extend(event.get("body", b""))
        if not event.get("more_body"):
            break
    try:
        message = json.loads(body)
        if not isinstance(message, dict):
            raise ValueError("Expected a JSON object")
        job = runner.create(message)
    except ValueError as error:
        return await reply(send, 400, {"error": str(error)})
    await reply(send, 201, job)


async def app(scope, receive, send):
    if scope["type"] == "lifespan":
        return await lifespan(scope, receive, send)
    runner = scope["state"]["runner"]
    path = scope["path"]
    if scope["type"] == "websocket":
        if path == "/ws/queue":
            return await dashboard(runner, receive, send)
        await receive()
        return await send({"type": "websocket.close"})

    method = scope["method"]
    if method == "GET" and path in FILES:
        name, mime = FILES[path]
        return await reply(send, 200, await asyncio.to_thread((PUBLIC / name).read_bytes), mime)
    if method == "GET" and path == "/api/stats":
        return await reply(send, 200, dict(queue=runner.stats(), worker=runner.worker_stats()))
    if method == "GET" and path == "/api/job-types":
        return await reply(send, 200, TYPES)
    if method == "GET" and path == "/api/jobs":
        return await reply(send, 200, list(runner.jobs.values()))
    if method == "POST" and path == "/api/jobs":
        return await create(runner, receive, send)
    if method == "POST" and path == "/api/jobs/clear-completed":
        return await reply(send, 200, {"cleared": runner.clear()})

    match = re.fullmatch(r"/api/jobs/([0-9]+)(/progress)?", path)
    if match and (job := runner.jobs.get(int(match[1]))):
        if method == "GET" and match[2]:
            return await progress(runner, job, receive, send)
        if method == "GET":
            return await reply(send, 200, job)
        if method == "DELETE" and not match[2]:
            try:
                runner.cancel(job["id"])
            except ValueError as error:
                return await reply(send, 400, {"error": str(error)})
            return await reply(send, 200, dict(success=True, job_id=job["id"]))
    await reply(send, 404, {"error": "Not found"})
