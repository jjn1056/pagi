import asyncio
import logging

from app import app as echo


def with_audit(inner, record):
    async def middleware(scope, receive, send):
        pending = None

        async def audited_receive():
            nonlocal pending
            frame = await receive()
            if frame["type"] == "websocket.receive":
                # The echo loop can cancel the read. We own the accepted message.
                pending = asyncio.create_task(record(frame))
                await asyncio.wait({pending})
                # Keep a failure visible even if a tick write is still in progress.
                pending.result()
                pending = None
            return frame

        error = None
        try:
            await inner(scope, audited_receive, send)
        except BaseException as exc:
            error = exc
            raise
        finally:
            if pending is not None:
                try:
                    await pending
                except Exception as audit_error:
                    if error is None or isinstance(error, OSError):
                        raise
                    if audit_error is not error:
                        logging.exception("Audit also failed")

    return middleware


async def record(frame):
    await asyncio.sleep(0.2)  # Stand in for writing an audit record.
    print("Recorded", "text" if frame.get("text") is not None else "binary", "message")


app = with_audit(echo, record)
