import json


def describe(tls):
    if tls is None:
        return "TLS details unavailable"

    version = tls.get("spec_version", "0.2")
    info = {"extension": version}
    if version == "0.2":
        for key in ("tls_version", "cipher_suite"):
            value = tls.get(key)
            info[key] = f"0x{value:04x}" if value is not None else None
        info["client_cert"] = tls.get("client_cert_name")
    else:
        # Count the certificates without sending them back to the browser.
        info["certificates"] = len(list(tls.get("client_cert_chain") or []))
    return "TLS info:\n" + json.dumps(info, indent=2)


async def app(scope, receive, send):
    if scope["type"] != "http":
        raise ValueError(scope["type"])
    tls = scope.get("extensions", {}).get("tls")
    await send({"type": "http.response.start", "status": 200,
                "headers": [(b"content-type", b"text/plain")]})
    await send({"type": "http.response.body", "body": describe(tls).encode()})
