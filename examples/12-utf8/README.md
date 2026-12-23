# UTF-8 Round-Trip Test

Demonstrates UTF-8 handling across all PAGI input vectors.

## Run

From the repository root, install the example's dependencies and start the server.

```bash
cpanm --installdeps examples/12-utf8
pagi-server --app examples/12-utf8/app.pl --port 5000
```

Visit http://localhost:5000/

## Tests

1. **Path Test** - `/echo/{utf8_string}`: `$scope->{path}` is decoded, `$scope->{raw_path}` is bytes
2. **Query String Test** - `?text={utf8_string}`: Percent-encoded bytes
3. **POST Body Test** - Form submission: Application decodes percent-encoded body
4. **Response Test** - UTF-8 literals encoded for wire, Content-Length in bytes

## Key Points

- `$scope->{path}` is already UTF-8 decoded
- For query strings and form bodies, `parse_urlencoded` returns bytes. The app calls `decode_utf8` on the first `text` value.
- The app counts the original text, uses `escape_html` to display it literally, and uses `uri_escape_utf8` for the sample links.
- The app reads the POST body only when the path and query supply no text.
- Response bodies must be `encode_utf8()` before sending
- `Content-Length` must be byte length, not character count

## Raw ASGI

**Same.** Both protocols give the app a decoded path, a byte query string and
body bytes. Both handlers count the original text, escape it for HTML,
then measure the encoded page for `Content-Length`.

```python
def field(raw):
    return parse_qs(raw.decode(), keep_blank_values=True).get("text", [None])[0]
```

Open `/echo/%F0%9F%94%A5` or submit 🔥 through either form. Each should
report one code point and four UTF-8 bytes. Python uses `parse_qs`,
`escape` and `quote` from its standard library. Perl uses CPAN modules
for the same three jobs.

[Python](app.py) · [Perl](app.pl) · [Setup and comparison](../README.md#raw-asgi)

```sh
python -m uvicorn --app-dir examples/12-utf8 app:app --port 5000 --lifespan off
```
