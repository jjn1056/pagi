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

The raw [handler](app.pl) keeps a separate Future for each request.
Read `start_batch` and `watch` together. Finishing the batch wakes every
remaining waiter with true. Either the viewer's deadline or its removable
`on_end` callback wakes only that viewer with false. Removing the hash
entry first makes it safe for `done` to resume the handler immediately.
Each send runs outside that wait.

[Batch.pm](Batch.pm) uses `Future::IO::Function` to run the whole
transaction in one child. While the child sleeps between inserts,
the server can accept another viewer or answer `GET /state`.

Each batch gets a fresh child. After submitting the call, `run_ledger`
awaits `stop` to finish the job and collect the child. It then awaits
the call's Future for the rows or the error. The server logs the outcome
even if every viewer has left. Graceful shutdown waits for the batch
within the server's shutdown deadline.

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
