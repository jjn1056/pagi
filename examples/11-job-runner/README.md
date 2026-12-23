# Async Job Runner - PAGI Demo

A real-time job queue dashboard demonstrating PAGI's async capabilities with HTTP, SSE, and WebSocket protocols working together.

Three workers wait on a shared `Future::Queue`. The app submits new job
IDs together on the next loop turn so the POST response still says
`pending`. A worker skips IDs cancelled or cleared before it gets to them.
Shutdown wakes idle workers with `finish` and waits for active jobs within
the server’s shutdown deadline. Queued jobs live only in this process.

A WebSocket asks the server to send a ping every 25 seconds with
`websocket.keepalive`. The browser handles the pong.

Each SSE viewer has a separate `Future::Queue` of updates. Closing the
progress view finishes that queue and leaves the job running.

Each dashboard has one WebSocket writer. While a send is pending, up to
128 updates can wait for that browser. The next update replaces the backlog
with a fresh `queue_state` snapshot. A faster browser still receives each
update. Command replies go straight to the writer so a refresh can't drop
an acknowledgement.

The [WebSocket loop](lib/JobRunner/WebSocket.pm) uses `Future::Selector`
to wait for input or an update. It owns the raw server read and cancels it
on exit. For middleware that needs to finish work inside a read, see
[example 18](../18-bidirectional-websocket/README.md#wrapped-receives).

## Running

From the PAGI root directory, using `pagi-server` from the `PAGI-Server`
distribution. This example keeps its modules under its own `lib/`, so put that
on the module search path:

```bash
PERL5LIB=examples/11-job-runner/lib pagi-server \
    --app examples/11-job-runner/app.pl --port 5001
```

Then open http://localhost:5001 in your browser. The Perl app loads the
HTML, CSS and JavaScript once at startup. Restart it after editing those files.

## Features

- **Real-time job queue** - Create countdown jobs and watch them execute
- **Live progress streaming** - SSE updates show second-by-second progress
- **WebSocket dashboard** - Queue-wide updates pushed to all connected clients
- **Concurrent execution** - Worker processes up to 3 jobs simultaneously

## Architecture

```
┌─────────────────────────────────────────────────────────────┐
│                      Browser (app.js)                       │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────────┐  │
│  │  WebSocket   │  │     SSE      │  │   HTTP (REST)    │  │
│  │ Queue Events │  │ Job Progress │  │   Static Files   │  │
│  └──────┬───────┘  └──────┬───────┘  └────────┬─────────┘  │
└─────────┼─────────────────┼───────────────────┼────────────┘
          │                 │                   │
          ▼                 ▼                   ▼
┌─────────────────────────────────────────────────────────────┐
│                     PAGI Server                             │
│  ┌──────────────┐  ┌──────────────┐  ┌──────────────────┐  │
│  │ WebSocket.pm │  │   SSE.pm     │  │     HTTP.pm      │  │
│  └──────┬───────┘  └──────┬───────┘  └────────┬─────────┘  │
│         │                 │                   │            │
│         └────────────┬────┴───────────────────┘            │
│                      ▼                                     │
│              ┌───────────────┐                             │
│              │   Queue.pm    │ ◄── Job State Management    │
│              └───────┬───────┘                             │
│                      │                                     │
│              ┌───────▼───────┐                             │
│              │  Worker.pm    │ ◄── Async Job Execution     │
│              └───────┬───────┘                             │
│                      │                                     │
│              ┌───────▼───────┐                             │
│              │   Jobs.pm     │ ◄── Job Type Definitions    │
│              └───────────────┘                             │
└─────────────────────────────────────────────────────────────┘
```

## API Endpoints

| Method | Endpoint | Description |
|--------|----------|-------------|
| GET | `/api/stats` | Queue and worker statistics |
| GET | `/api/job-types` | Available job types |
| GET | `/api/jobs` | List all jobs |
| POST | `/api/jobs` | Create a new job |
| GET | `/api/jobs/:id` | Get job details |
| DELETE | `/api/jobs/:id` | Cancel a job |
| GET | `/api/jobs/:id/progress` | SSE progress stream |

## WebSocket Protocol

Connect to `/ws/queue` for real-time updates.

**Server -> Client:**
- `queue_state` - Full state on connect
- `job_created` - New job added
- `job_started` - Job began executing
- `job_progress` - Progress update
- `job_completed` - Job finished successfully
- `job_failed` - Job failed with error
- `job_cancelled` - Job was cancelled

**Client -> Server:**
- `create_job` - Create new job `{ job_type, params }`
- `cancel_job` - Cancel job `{ job_id }`
- `clear_completed` - Remove finished jobs
- `get_state` - Request full state

## Job Types

- **countdown** - Counts down from N seconds with progress updates
- **prime** - Finds all prime numbers up to N (with progress)
- **fibonacci** - Calculates Fibonacci sequence up to N terms
- **echo** - Echoes a message back after a configurable delay

## Testing with curl

```bash
# Create a 5-second countdown job
curl -X POST http://localhost:5001/api/jobs \
    -H "Content-Type: application/json" \
    -d '{"job_type":"countdown","params":{"seconds":5}}'

# Watch job progress (SSE)
curl -N http://localhost:5001/api/jobs/1/progress \
    -H "Accept: text/event-stream"

# Get queue stats
curl http://localhost:5001/api/stats
```

## Raw ASGI

**Mixed.** Open the dashboard and start a countdown. Close the progress view and
watch the same job finish on the WebSocket. Both apps keep the job in
the worker. ASGI uses an HTTP reader to wake the idle progress stream.
PAGI's `on_end` wakes the subscriber without a second input path.

The progress view shows current status and the final result. Python
subscribes before sending the initial status. Perl subscribes afterwards,
so a slow initial send can skip intermediate progress. If the job finishes
during that send, Perl sends the final result as soon as the send completes.

```python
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
```

The Python [worker](jobs.py) uses three tasks in a lifespan task group.
Its `await self.pending.get()` corresponds to the [Perl worker](lib/JobRunner/Worker.pm)
waiting on `await $queue->shift`. Both keep cancellation on the job record.
Both dashboards use a single writer and replace queued updates with a
snapshot on overflow. A requested snapshot also supersedes older updates.
Progress that arrives while the snapshot is being sent follows it.
Python waits on a receive task and a queue reader.
Perl keeps one receive pending and wakes the writer when an update arrives.
ASGI leaves protocol pings to the server.

Both versions use the same [browser client](public/js/app.js). Run one
worker and open [the dashboard](http://127.0.0.1:5001/).

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/11-job-runner app:app --port 5001 --lifespan on
```
