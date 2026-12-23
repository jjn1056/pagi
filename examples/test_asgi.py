"""Exercise the ASGI examples at the message boundary, without a server."""
import asyncio
import itertools
import runpy
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import AsyncMock, patch


def example(number):
    return runpy.run_path(str(next(Path(__file__).parent.glob(f"{number}-*/app.py"))))


class Comparisons(unittest.IsolatedAsyncioTestCase):
    async def test_trailers_only_when_advertised(self):
        app = example("02")["app"]
        for extensions in ({}, {"http.response.trailers": {}}):
            receive, send = AsyncMock(), AsyncMock()
            with patch("asyncio.sleep", new_callable=AsyncMock):
                await app(dict(type="http", extensions=extensions), receive, send)
            receive.assert_not_awaited()
            events = [call.args[0] for call in send.await_args_list]
            self.assertEqual(events[0]["trailers"], bool(extensions))
            self.assertFalse(events[3]["more_body"])
            self.assertEqual([e["type"] for e in events[4:]], list(extensions))

    async def test_partial_upload(self):
        for number in ("03", "20"):
            receive = AsyncMock(side_effect=[
                dict(type="http.request", body=b"12\n-", more_body=True),
                dict(type="http.disconnect"),
            ])
            send = AsyncMock()
            await example(number)["app"](dict(type="http"), receive, send)
            if number == "03":
                send.assert_not_awaited()
            else:
                self.assertEqual(send.await_count, 2)
                self.assertEqual(send.await_args.args[0]["body"], b"got 12, total 12\n")
                self.assertTrue(send.await_args.args[0]["more_body"])

    async def test_lifespan_greeting_with_and_without_shared_state(self):
        app = example("06")["app"]
        for shared in (True, False):
            with self.subTest(shared=shared):
                scope = {"type": "lifespan"}
                if shared:
                    scope["state"] = {}
                incoming, replies = asyncio.Queue(), asyncio.Queue()
                async with asyncio.timeout(2), asyncio.TaskGroup() as group:
                    worker = group.create_task(app(scope, incoming.get, replies.put))
                    await incoming.put({"type": "lifespan.startup"})
                    self.assertEqual(await replies.get(), {"type": "lifespan.startup.complete"})
                    self.assertFalse(worker.done())

                    request = {"type": "http"}
                    if shared:
                        request["state"] = scope["state"].copy()
                    send = AsyncMock()
                    await app(request, AsyncMock(), send)
                    expected = b"Hello from lifespan" if shared else b"Hello"
                    self.assertEqual(send.await_args.args[0]["body"], expected + b" via shared state")

                    await incoming.put({"type": "lifespan.shutdown"})
                    self.assertEqual(await replies.get(), {"type": "lifespan.shutdown.complete"})

    async def test_tls_extension_versions(self):
        describe = example("08")["describe"]
        self.assertIn("0x0304", describe(dict(tls_version=0x0304)))
        self.assertIn('"certificates": 1', describe(dict(spec_version="0.3",
                                                        client_cert_chain=["cert"])))

    async def test_flow_control_pauses_sampling_during_send(self):
        sending = asyncio.Event()
        release = asyncio.Event()
        incoming = asyncio.Queue()
        pause = asyncio.sleep

        async def send(event):
            if event["type"] == "http.response.body":
                self.assertTrue(event["body"].startswith(b"event: reading\ndata: "))
                sending.set()
                await release.wait()

        async def tick(seconds):
            await pause(0)

        async with asyncio.timeout(2), asyncio.TaskGroup() as group:
            with patch("asyncio.sleep", side_effect=tick) as sample:
                task = group.create_task(example("13")["app"](dict(type="http"), incoming.get, send))
                await sending.wait()
                await pause(0)
                sample.assert_awaited_once_with(0.02)
                incoming.put_nowait(dict(type="http.disconnect"))
                await pause(0)
                self.assertFalse(task.done())
                release.set()
                await task
                sample.assert_awaited_once_with(0.02)

    async def test_two_tick_viewers(self):
        module = example("14")
        hub = module["Hub"]()
        scope = dict(type="http", path="/next", state={"ticks": hub})
        first, second = asyncio.Queue(), asyncio.Queue()
        send_a, send_b = AsyncMock(), AsyncMock()
        async with asyncio.timeout(2), asyncio.TaskGroup() as group:
            a = group.create_task(module["app"](scope, first.get, send_a))
            group.create_task(module["app"](scope, second.get, send_b))
            first.put_nowait(dict(type="http.disconnect"))
            await a
            send_a.assert_not_awaited()
            self.assertFalse(hub.next_tick.done())
            hub.next_tick.set_result(7)
        self.assertEqual(send_b.await_args.args[0]["body"], b'{"tick": 7}')

    async def test_middleware_keeps_both_results(self):
        tick = asyncio.get_running_loop().create_future()
        scope = dict(type="http", state={"hub": {"tick": tick}})
        events = []

        async def receive():
            tick.set_result(dict(type="tick", count=1))
            return dict(type="http.request", body=b"hello")

        async def inner(scope, read, send):
            events.append(await read())
            events.append(await read())

        middleware = example("17")["with_ticks"](inner)
        async with asyncio.timeout(2):
            await middleware(scope, receive, AsyncMock())
        self.assertEqual(events, [dict(type="http.request", body=b"hello"),
                                  dict(type="tick", count=1)])

    async def test_tick_keeps_websocket_input(self):
        incoming = asyncio.Queue()
        incoming.put_nowait(dict(type="websocket.connect"))
        tick = asyncio.Event()
        sent = []

        async def send(event):
            sent.append(event)
            if event.get("text") == "server tick #1":
                incoming.put_nowait(dict(type="websocket.receive", text="hello"))
                incoming.put_nowait(dict(type="websocket.receive", text="bye"))

        async def sleep(seconds):
            await tick.wait()
            tick.clear()

        tick.set()
        with patch("asyncio.sleep", sleep):
            async with asyncio.timeout(2):
                await example("18")["app"](dict(type="websocket"), incoming.get, send)
        self.assertEqual(sent, [dict(type="websocket.accept"),
                                dict(type="websocket.send", text="server tick #1"),
                                dict(type="websocket.send", text="you said: HELLO"),
                                dict(type="websocket.close", code=1000)])

    async def test_websocket_input_wins_a_tie_with_a_tick(self):
        receive = AsyncMock(side_effect=[
            dict(type="websocket.connect"),
            dict(type="websocket.receive", text="one"),
            dict(type="websocket.receive", text="two"),
            dict(type="websocket.receive", text="bye"),
        ])
        send = AsyncMock()
        with patch("asyncio.sleep", AsyncMock(return_value=None)):
            async with asyncio.timeout(2):
                await example("18")["app"](dict(type="websocket"), receive, send)
        events = [call.args[0] for call in send.await_args_list]
        self.assertEqual([e.get("text", e["type"]) for e in events],
                         ["websocket.accept", "you said: ONE", "server tick #1",
                          "you said: TWO", "server tick #2", "websocket.close"])
        self.assertEqual(events[-1]["code"], 1000)

    async def test_failed_websocket_tick_releases_the_server_read(self):
        read = asyncio.get_running_loop().create_future()
        sent = []

        async def receive():
            if not sent:
                return dict(type="websocket.connect")
            return await read

        async def send(event):
            sent.append(event["type"])
            if event["type"] == "websocket.send":
                self.assertFalse(read.done())
                raise OSError("write failed")

        with patch("asyncio.sleep", AsyncMock(return_value=None)):
            async with asyncio.timeout(2):
                with self.assertRaisesRegex(OSError, "write failed"):
                    await example("18")["app"](dict(type="websocket"), receive, send)
        self.assertEqual(sent, ["websocket.accept", "websocket.send"])
        self.assertTrue(read.cancelled())

    async def test_save_on_failed_acknowledgement(self):
        stats = dict(ids=itertools.count(1), saved=0)
        scope = dict(type="websocket", state={"sessions": stats})
        receive = AsyncMock(side_effect=[dict(type="websocket.connect"),
                                         dict(type="websocket.receive", text="hello")])
        send = AsyncMock(side_effect=[None, OSError("peer left")])
        with self.assertRaisesRegex(OSError, "peer left"):
            await example("19")["app"](scope, receive, send)
        self.assertEqual(stats["saved"], 1)

    async def test_streaming_totals_across_chunks(self):
        app = example("20")["app"]
        receive = AsyncMock(side_effect=[
            dict(type="http.request", body=b"\t9999999999", more_body=True),
            dict(type="http.request", body=b"9999999999\r\n-", more_body=True),
            dict(type="http.request", body=b"001"),
        ])
        send = AsyncMock()
        await app(dict(type="http"), receive, send)
        bodies = [call.args[0] for call in send.await_args_list[1:]]
        self.assertEqual([event["body"] for event in bodies], [
            b"got 99999999999999999999, total 99999999999999999999\n",
            b"got -001, total 99999999999999999998\n",
            b"done: 2 numbers, total 99999999999999999998\n",
        ])
        self.assertEqual([event.get("more_body", False) for event in bodies], [True, True, False])

        for invalid in (b"\xa05\n", b"5\x85\n"):
            receive = AsyncMock(return_value=dict(type="http.request", body=b"1\n" + invalid))
            send = AsyncMock()
            with self.assertRaisesRegex(ValueError, "Expected an integer"):
                await app(dict(type="http"), receive, send)
            self.assertEqual(send.await_count, 2)
            self.assertEqual(send.await_args.args[0]["body"], b"got 1, total 1\n")

    async def test_quiet_disconnect(self):
        receive = AsyncMock(side_effect=[dict(type="http.request"),
                                         dict(type="http.disconnect")])
        send = AsyncMock()
        async with asyncio.timeout(2):
            await example("21")["app"](dict(type="http", query_string=b"every=300"),
                                       receive, send)
        self.assertEqual(send.await_count, 1)
        self.assertEqual(send.await_args.args[0]["type"], "http.response.start")

    async def test_disconnect_during_send(self):
        incoming = asyncio.Queue()
        sending = asyncio.Event()
        left = asyncio.Event()

        async def receive():
            event = await incoming.get()
            left.set()
            return event

        async def send(event):
            if event["type"] == "http.response.body":
                sending.set()
                await left.wait()
                raise RuntimeError("audit failed")

        async with asyncio.timeout(2):
            scope = dict(type="http", query_string=b"every=0")
            call = asyncio.create_task(example("21")["app"](scope, receive, send))
            await sending.wait()
            incoming.put_nowait(dict(type="http.disconnect"))
            with self.assertRaisesRegex(RuntimeError, "audit failed"):
                await call

    async def test_disconnect_during_the_last_feed_event(self):
        app = example("21")["app"]
        for query, event in ((b"n=1", b"tick"), (b"fail=1", b"error")):
            with self.subTest(query=query):
                sending, left = asyncio.Event(), asyncio.Event()
                sent = []

                async def receive():
                    await sending.wait()
                    left.set()
                    return dict(type="http.disconnect")

                async def send(message):
                    sent.append(message)
                    if message.get("more_body"):
                        sending.set()
                        await left.wait()

                async with asyncio.timeout(2):
                    await app(dict(type="http", query_string=query + b"&every=0"), receive, send)
                self.assertEqual(len(sent), 2, "no final write after the reader saw disconnect")
                self.assertTrue(sent[1]["body"].startswith(b"event: " + event + b"\n"))

    async def test_reader_cleanup_failure_stays_visible(self):
        for number in ("21", "22"):
            with self.subTest(number=number):
                work = asyncio.get_running_loop().create_future()

                async def receive():
                    work.set_result([])
                    try:
                        await asyncio.Event().wait()
                    except asyncio.CancelledError:
                        raise RuntimeError("reader cleanup failed") from None

                module = example(number)
                async with asyncio.timeout(2):
                    with self.assertRaisesRegex(RuntimeError, "reader cleanup failed"):
                        if number == "21":
                            scope = dict(type="http", query_string=b"n=1&every=0")
                            await module["app"](scope, receive, AsyncMock())
                        else:
                            job = SimpleNamespace(state={"waiting": 0}, work=work)
                            await module["watch"](job, receive, False)

    async def test_report_survives_departure_and_accepts_rejoin(self):
        watch = example("22")["watch"]
        job = SimpleNamespace(state={"waiting": 0}, work=asyncio.get_running_loop().create_future())
        first, second = asyncio.Queue(), asyncio.Queue()
        async with asyncio.timeout(2), asyncio.TaskGroup() as group:
            a = group.create_task(watch(job, first.get, False))
            b = group.create_task(watch(job, second.get, False))
            first.put_nowait(dict(type="http.disconnect"))
            self.assertIsNone(await a)
            self.assertEqual(job.state["waiting"], 1)
            self.assertFalse(job.work.done())
            job.work.set_result([])
        self.assertEqual(b.result(), ("result", "[]"))
        receive = AsyncMock(side_effect=AssertionError("rejoining needs no pending read"))
        self.assertEqual(await watch(job, receive, False), b.result())
        receive.assert_not_awaited()
        self.assertEqual(job.state["waiting"], 0)


if __name__ == "__main__":
    unittest.main()
