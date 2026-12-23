# 08 – TLS Extension Introspection

Reads `scope->{extensions}{tls}` when present and reports certificate/version/cipher data back to the client. A missing extension means TLS details are unavailable. The connection may still use TLS. A missing version or cipher is JSON `null`.

## Quick Start

**1. Start the server with TLS:**

```bash
# Generate self-signed cert for testing (if needed)
openssl req -x509 -newkey rsa:4096 -keyout key.pem -out cert.pem -days 365 -nodes -subj "/CN=localhost"

# Start with TLS enabled
pagi-server --app examples/08-tls-introspection/app.pl --port 5000 \
  --tls-cert cert.pem --tls-key key.pem
```

**2. Demo with curl:**

```bash
# HTTPS request - shows TLS info
curl -k https://localhost:5000/
# => TLS info:
# => JSON with tls_version, cipher_suite and client_cert

# To try without TLS, start a second server on a different port.
pagi-server --app examples/08-tls-introspection/app.pl --port 5001
# In another terminal
curl http://localhost:5001/
# => TLS details unavailable
```

**Note:** Use `-k` flag with curl to accept self-signed certificates.

## Raw ASGI

**PAGI advantage.** The question here is which TLS version and cipher were negotiated.
PAGI defines fields for both when its TLS extension is available.
The [ASGI TLS extension](https://asgi.readthedocs.io/en/latest/specs/tls.html)
had those fields in 0.2. Version 0.3 reports the extension version
and the client certificate chain instead.

```python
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
```

For HTTPS, add `--ssl-certfile cert.pem --ssl-keyfile key.pem` to the
Python command. A server can terminate TLS without exposing the extension.
An absent `tls` entry alone cannot establish that the connection used plain HTTP.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/08-tls-introspection app:app --port 5000 --lifespan off
```

## Spec References

- TLS extension – `PAGI::Spec::Tls`
- HTTP response events – `PAGI::Spec::Www`
