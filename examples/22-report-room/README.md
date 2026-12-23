# Report room

One POST starts a SQLite batch. Two server-sent event streams watch it.
Try closing a tab between the first insert and the second.

## Run it

Use a system with `fork`, Perl 5.40 or later and the sibling PAGI-Server
checkout supporting WWW 0.8. Run from the repository root.

```sh
cpanm --installdeps examples/22-report-room
perl -Ilib -I../PAGI-Server/lib ../PAGI-Server/bin/pagi-server \
  --host 127.0.0.1 --port 5022 --workers 1 --app examples/22-report-room/app.pl
```

Open [the room](http://127.0.0.1:5022/). Choose **All sales** and click
**Run batch**. The waiting count comes from the server. Viewer A gives up
after two seconds. Viewer B gets the two receipts after six seconds.
Click **Rejoin** on A to get the same result.

| Try this | What to look for |
| --- | --- |
| Run **Sales of $20 or more** | Both sales commit. B receives an empty report. A stopped waiting. |
| Disconnect B and let A time out | The count falls to zero. The job completes. Either viewer can rejoin. |
| Run **Duplicate ticket** and close the page | Check the server log, then reopen the page. The transaction rolled back and the child counted zero remaining rows. |
| Open a second tab during a run | Each tab adds its own two viewers. Closing one tab leaves the other alone. |

## Follow the work

In the [handler](app.pl), `start_batch` creates one completion signal with
`Future->wait_all($job->{work})`. It wakes viewers whether the batch
committed or failed. The original Future still has the rows or the error.

Each viewer waits for that signal, its own disconnect, and optionally a
two-second deadline. In `watch`, `also =>` protects the shared signal when
a viewer leaves. The other waits belong to that viewer and can be cancelled.
The viewer checks the batch outcome before sending, so zero rows still
produce a successful `[]` result. Each send runs outside the wait.

A departed viewer can leave a callback record on the completion signal
until the batch finishes. This demo runs a short batch. For an open-ended
feed, use a removable subscription.

[Batch.pm](Batch.pm) uses `Future::IO::Function` to run the whole
transaction in one child. While the child sleeps between inserts,
the server can accept another viewer or answer `GET /state`.

Each batch gets a fresh child. `call_once` collects it before delivering
the rows or the error. The server logs the outcome even if every viewer
has left. Graceful shutdown waits for the batch within the server's
shutdown deadline.

One worker keeps the latest batch in memory. A second POST while busy
returns 409 with the current batch. The page polls `GET /state` to show
progress independently of the SSE connections. Each child uses a fresh
in-memory database. Restarting the worker loses the result. For durable
jobs or several workers, use a shared job store.

To watch from a terminal, use the `id` from the POST in place of `1`.
Press Ctrl-C during the wait, then query the state.

```sh
curl -X POST http://127.0.0.1:5022/run/sales
curl -N -H 'Accept: text/event-stream' http://127.0.0.1:5022/watch/1
curl http://127.0.0.1:5022/state
```

## Raw ASGI

**Same.** A viewer in either version can stop waiting without cancelling the shared job.
Python uses [asyncio.wait](https://docs.python.org/3/library/asyncio-task.html#asyncio.wait)
and a private disconnect reader. Perl marks the batch completion signal
as shared with `also =>` and gets a private `end_future` from the connection.

```python
# A timeout or a departing viewer leaves the batch running.
ready, _ = await asyncio.wait({job.work, gone}, timeout=2 if short else None,
                              return_when=asyncio.FIRST_COMPLETED)
if gone in ready:
    return None
if job.work not in ready:
    return "withdrawn", "Stopped waiting after 2 seconds."
```

Python's `finally` block releases the reader and checks for failures
during cleanup. When a viewer rejoins a finished batch, both handlers
read the stored outcome directly. The waiting count stays at zero and
neither handler starts a timer or watches for a disconnect.

Both versions use the same [page](index.html). Run one worker. Python
puts the entire SQLite transaction in one worker thread. Perl uses a
child process. Try the duplicate ticket case and disconnect both viewers.
The owner still checks that rollback left zero rows. A committed report
with no matches is a separate result, `[]`.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/22-report-room app:app --port 5022 --lifespan on
```
