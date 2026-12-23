"""The dashboard's four jobs and its in-memory queue, one per event loop."""
import asyncio
import itertools
import math
import time
from collections import Counter


def integer(name, default, low, high):
    return dict(name=name, type="integer", default=default, min=low, max=high)


TYPES = [
    dict(name="countdown", description="Count down from N seconds",
         params=[integer("seconds", 10, 1, 60)]),
    dict(name="prime", description="Find primes up to N",
         params=[integer("limit", 1000, 10, 100000)]),
    dict(name="fibonacci", description="Calculate Fibonacci numbers",
         params=[integer("count", 20, 5, 50)]),
    dict(name="echo", description="Echo a message after a delay",
         params=[dict(name="message", type="string", default="Hello, World!", max_length=200),
                 integer("delay", 3, 1, 30)]),
]
FINAL = {"completed", "failed", "cancelled"}


def parameters(kind, raw):
    spec = next((item for item in TYPES if item["name"] == kind), None)
    if spec is None or not isinstance(raw, dict):
        raise ValueError("Unknown job or invalid parameters")
    values = {}
    for field in spec["params"]:
        key = field["name"]
        value = raw.get(key, field["default"])
        if field["type"] == "integer":
            if type(value) is not int or not field["min"] <= value <= field["max"]:
                raise ValueError(f"Invalid {key}")
        elif not isinstance(value, str) or not 0 < len(value) <= field["max_length"]:
            raise ValueError(f"Invalid {key}")
        values[key] = value
    return values


async def execute(job, progress):
    params = job["params"]
    kind = job["type"]
    if kind == "prime":
        limit = params["limit"]
        primes = []
        for n in range(2, limit + 1):
            if all(n % d for d in range(2, math.isqrt(n) + 1)):
                primes.append(n)
            if n % max(1, limit // 20) == 0:
                progress(100 * n // limit, f"Found {len(primes)} primes")
                await asyncio.sleep(0.01)
        return dict(message=f"Found {len(primes)} primes up to {limit}",
                    prime_count=len(primes), largest=primes[-1], sample=primes[:10])

    if kind == "fibonacci":
        count = params["count"]
        series = [0, 1]
        for i in range(2, count):
            series.append(series[-1] + series[-2])
            progress(100 * i // (count - 1), f"F({i}) = {series[-1]}")
            await asyncio.sleep(0.1)
        return dict(message=f"Calculated {count} numbers", count=count,
                    sequence=series, last=series[-1])

    delay = params["delay"] if kind == "echo" else params["seconds"]
    for i in range(delay):
        progress(100 * i // delay, f"{delay - i}s remaining")
        await asyncio.sleep(1)
    if kind == "echo":
        return dict(message=params["message"], echoed=params["message"], delay=delay)
    return dict(message="Countdown complete!", duration=delay)


class Runner:
    capacity = 3

    def __init__(self):
        self.ids = itertools.count(1)
        self.jobs = {}
        self.pending = asyncio.Queue()
        self.dashboards = set()
        self.viewers = {}
        self.processed = self.active = 0
        self.stopping = False

    def stats(self):
        counts = Counter(job["status"] for job in self.jobs.values())
        return dict(total=len(self.jobs), **{k: counts[k] for k in FINAL | {"pending", "running"}})

    def worker_stats(self):
        return dict(active=self.active, capacity=self.capacity, processed=self.processed,
                    is_running=not self.stopping)

    def snapshot(self):
        jobs = [job.copy() for job in self.jobs.values()]
        return dict(type="queue_state", jobs=jobs, stats=self.stats(),
                    worker=self.worker_stats(), job_types=TYPES)

    def broadcast(self, event, data):
        for queue in self.dashboards:
            # A slow dashboard can recover from a fresh snapshot.
            if queue.full():
                while not queue.empty():
                    queue.get_nowait()
                queue.put_nowait(self.snapshot())
            else:
                queue.put_nowait(dict(type=event, data=data))

    def notify(self, job, name, data):
        self.broadcast("job_" + name, dict(job_id=job["id"], **data))
        event = "complete" if name == "completed" else name
        for queue in self.viewers.get(job["id"], ()):
            queue.put_nowait((event, data))

    def create(self, message):
        kind = message.get("job_type")
        params = parameters(kind, message.get("params", {}))
        job = dict(id=next(self.ids), type=kind, params=params, status="pending",
                   created_at=time.time(), started_at=None, completed_at=None,
                   progress=dict(percent=0, message="Queued"), result=None, error=None)
        self.jobs[job["id"]] = job
        self.pending.put_nowait(job)
        self.broadcast("job_created", job.copy())
        return job

    def cancel(self, number):
        job = self.jobs.get(number)
        if not job or job["status"] in FINAL:
            raise ValueError("Job missing or already finished")
        job.update(status="cancelled", completed_at=time.time())
        self.notify(job, "cancelled", {"status": "cancelled"})

    def clear(self):
        finished = [i for i, job in self.jobs.items() if job["status"] in FINAL]
        for number in finished:
            del self.jobs[number]
        self.broadcast("jobs_cleared", {"count": len(finished)})
        return len(finished)

    async def worker(self):
        while not self.stopping:
            job = await self.pending.get()
            if self.stopping or job is None:
                return
            if job["status"] != "cancelled":
                await self.run(job)
            self.pending.task_done()

    def stop(self):
        self.stopping = True
        for _ in range(self.capacity):
            self.pending.put_nowait(None)

    async def run(self, job):
        self.active += 1
        job.update(status="running", started_at=time.time())
        self.broadcast("job_started", dict(job_id=job["id"], started_at=job["started_at"]))
        self.broadcast("worker_stats", self.worker_stats())

        def progress(percent, message):
            if job["status"] == "cancelled":
                raise JobCancelled
            job["progress"] = dict(percent=percent, message=message)
            self.notify(job, "progress", job["progress"])

        try:
            result = await execute(job, progress)
            progress(100, "Complete")
        except JobCancelled:
            return
        except Exception as error:
            job.update(status="failed", completed_at=time.time(), error=str(error))
            self.notify(job, "failed", dict(status="failed", error=str(error)))
        else:
            job.update(status="completed", completed_at=time.time(), result=result)
            self.notify(job, "completed", dict(status="completed", result=result,
                                               duration=job["completed_at"] - job["started_at"]))
        finally:
            self.active -= 1
            self.processed += 1
            self.broadcast("worker_stats", self.worker_stats())


class JobCancelled(Exception):
    pass
