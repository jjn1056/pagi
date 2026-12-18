# 08 – TLS Extension Introspection

Reads `scope->{extensions}{tls}` when present and reports certificate/version/cipher data back to the client. Falls back gracefully for non-TLS requests.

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
# => Connection is not using TLS
```

**Note:** Use `-k` flag with curl to accept self-signed certificates.

## Spec References

- TLS extension – `PAGI::Spec::Tls`
- HTTP response events – `PAGI::Spec::Www`
