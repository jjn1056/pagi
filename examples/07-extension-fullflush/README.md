# 07 – Extension-Aware Streaming with FullFlush

The app sends three lines. When the server advertises
`$scope->{extensions}{fullflush}` it asks the server to flush after each
of the first two. The last line ends the response with `more => 0`.
Without the extension the same three lines go out in the same order.

## Quick Start

**1. Start the server:**

```bash
pagi-server --app examples/07-extension-fullflush/app.pl --port 5000
```

**2. Demo with curl:**

```bash
curl -N http://localhost:5000/
# => Line 1
# => Line 2
# => Line 3
```

A flush asks the server to write buffered output. A client or proxy can
still display several lines together.

## Spec References

- Extension mechanism – `PAGI::Spec::Extensions`
- Fullflush example – `PAGI::Spec::Extensions` (the `fullflush` section)
