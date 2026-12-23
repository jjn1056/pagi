from html import escape
from urllib.parse import parse_qs, quote


def field(raw):
    return parse_qs(raw.decode(), keep_blank_values=True).get("text", [None])[0]


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])

    path = scope["path"]
    text, source = field(scope["query_string"]), "query string"
    if path.startswith("/echo/") and path[6:]:
        text, source = path[6:], "path"
    elif text is None and scope["method"] == "POST":
        body = bytearray()
        while True:
            event = await receive()
            if event["type"] == "http.disconnect":
                return
            body.extend(event.get("body", b""))
            if not event.get("more_body"):
                break
        text, source = field(body), "POST body"

    echo = ""
    if text:
        points = " ".join(f"U+{ord(c):04X}" for c in text)
        echo = f"""<h2>Echo (from {source})</h2><pre>{escape(text)}</pre>
        <p>Characters: {len(text)} | UTF-8 bytes: {len(text.encode())}</p>
        <p>Codepoints: {points}</p>"""

    links = " | ".join(f'<a href="/echo/{quote(s)}">{s}</a>'
                       for s in ("λ", "🔥", "中文", "♥", "café"))
    page = f"""<!doctype html><meta charset="utf-8"><title>ASGI UTF-8</title>
    <h1>UTF-8 round trip</h1>{echo}<p>{links}</p>
    <form action="/"><input name="text" value="λ 🔥 中文"><button>GET</button></form>
    <form action="/" method="post"><textarea name="text">λ 🔥 中文 ♥ café</textarea>
    <button>POST</button></form>""".encode()
    await send({"type": "http.response.start", "status": 200, "headers": [
        (b"content-type", b"text/html; charset=utf-8"),
        (b"content-length", str(len(page)).encode())]})
    await send({"type": "http.response.body", "body": page})
