import asyncio
import json
import logging
import re
import sqlite3
import time
from contextlib import closing
from pathlib import Path


PAGE = Path(__file__).with_name("index.html").read_bytes()


def ledger(mode):
    # One worker thread owns both the connection and the transaction.
    with closing(sqlite3.connect(":memory:")) as db:
        db.execute("CREATE TABLE sales (ticket INTEGER PRIMARY KEY, cents INTEGER)")
        try:
            with db:
                db.execute("BEGIN")
                db.execute("INSERT INTO sales VALUES (101, 1200)")
                time.sleep(6)
                ticket = 101 if mode == "fail" else 102
                db.execute("INSERT INTO sales VALUES (?, 1850)", (ticket,))
        except sqlite3.IntegrityError:
            if mode != "fail" or db.execute("SELECT COUNT(*) FROM sales").fetchone()[0]:
                raise
            return None  # Verified rollback. An empty successful report returns [].

        minimum = 2000 if mode == "empty" else 0
        rows = db.execute("SELECT ticket, cents FROM sales WHERE cents >= ? ORDER BY ticket",
                          (minimum,))
        return [{"ticket": ticket, "cents": cents} for ticket, cents in rows]


class Batch:
    def __init__(self, number, mode):
        self.state = dict(id=number, mode=mode, status="running", waiting=0)
        self.work = asyncio.create_task(self.run())

    async def run(self):
        try:
            rows = await asyncio.to_thread(ledger, self.state["mode"])
        except Exception:
            self.state["status"] = "failed"
            logging.exception("Batch %s failed", self.state["id"])
            return None
        if rows is None:
            self.state["status"] = "rolled_back"
            logging.warning("Duplicate ticket, verified zero sales remain")
        else:
            self.state.update(status="committed", matches=len(rows))
            print(f"Batch {self.state['id']} committed with {len(rows)} matches")
        return rows


async def disconnected(receive):
    while (await receive())["type"] != "http.disconnect":
        pass


async def watch(job, receive, short):
    if not job.work.done():
        gone = asyncio.create_task(disconnected(receive))
        job.state["waiting"] += 1
        try:
            # A timeout or a departing viewer leaves the batch running.
            ready, _ = await asyncio.wait({job.work, gone}, timeout=2 if short else None,
                                          return_when=asyncio.FIRST_COMPLETED)
            if gone in ready:
                return None
            if job.work not in ready:
                return "withdrawn", "Stopped waiting after 2 seconds."
        finally:
            job.state["waiting"] -= 1
            gone.cancel()
            await asyncio.wait({gone})
            if not gone.cancelled():
                gone.result()  # Propagate a reader or cleanup failure.

    rows = job.work.result()
    if rows is None:
        return "failed", job.state["status"]
    return "result", json.dumps(rows)


async def stream(job, match, receive, send):
    await send({"type": "http.response.start", "status": 200, "headers": [
        (b"content-type", b"text/event-stream"), (b"cache-control", b"no-store")]})
    if job and int(match[1]) == job.state["id"]:
        await send({"type": "http.response.body", "more_body": True,
                    "body": f"event: joined\ndata: {match[1]}\n\n".encode()})
        outcome = await watch(job, receive, match[2])
        if outcome is None:
            return
        event, data = outcome
    else:
        event, data = "stale", "This batch is no longer available."
    await send({"type": "http.response.body",
                "body": f"event: {event}\ndata: {data}\n\n".encode()})


async def app(scope, receive, send):
    if scope["type"] == "lifespan":
        await receive()
        room = scope["state"]["room"] = {"job": None, "serial": 0}
        await send({"type": "lifespan.startup.complete"})
        await receive()
        if room["job"]:
            await room["job"].work
        await send({"type": "lifespan.shutdown.complete"})
        return

    if scope["type"] != "http":
        raise ValueError(scope["type"])
    room = scope["state"]["room"]
    job = room["job"]
    method, path = scope["method"], scope["path"]
    if method == "GET" and (match := re.fullmatch(r"/watch/([0-9]+)(/short)?", path)):
        return await stream(job, match, receive, send)

    status, mime, body = 404, b"text/plain", b"Not found"
    if method == "GET" and path == "/":
        status, mime, body = 200, b"text/html; charset=utf-8", PAGE
    elif method == "GET" and path == "/state":
        data = job.state if job else {"status": "idle"}
        status, mime, body = 200, b"application/json", json.dumps(data).encode()
    elif method == "POST" and (match := re.fullmatch(r"/run/(sales|empty|fail)", path)):
        busy = job and not job.work.done()
        if not busy:
            room["serial"] += 1
            job = room["job"] = Batch(room["serial"], match[1])
        status = 409 if busy else 202
        mime, body = b"application/json", json.dumps(job.state).encode()

    await send({"type": "http.response.start", "status": status,
                "headers": [(b"content-type", mime), (b"cache-control", b"no-store")]})
    await send({"type": "http.response.body", "body": body})
