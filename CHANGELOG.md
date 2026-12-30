# Changelog

Tina4 keeps ONE version across all four frameworks (Python, PHP, Ruby, Node.js), so a version
number means the same thing everywhere.

**The authoritative release notes for every shipped version live in the documentation:**
https://tina4.com/ruby/36-releases

## Unreleased

### Security

- **The built-in GraphQL route answers a POST with no bearer token, and takes only `application/json`.** `register_route` passed `auth: false`, which drops the bearer handler but leaves a write route's own `auth_required` set, so `POST /graphql` answered 401 to any caller without a token while Python, PHP and Node.js answer it. The route is now public (`.no_auth`), as in the other three; a resolver that needs a user checks the request in its context. It accepts a request only when its media type, the part of `Content-Type` before any `;`, trimmed and compared case-insensitively, is exactly `application/json`, and answers 415 to anything else: a JSON body sent as a form or plain text, or a header that only mentions `application/json`, never reaches a resolver. The route does not opt out of CSRF, so with `TINA4_CSRF` on a browser POST still needs a form token and an API client its bearer token. The comment above `Tina4.post` that said `auth: false` makes a write route public is corrected: a public write route needs `.no_auth` as well.
- **A GraphQL query returns only the fields it selects, whatever the resolver returns.** A resolver that returned `db.fetch(...)` or an ORM record (`Model.find_by_id`, `Model.create`) had its value sent whole, so every column of the row went out, including columns the GraphQL type does not declare. A `SELECT *` resolver over a table with a password hash sent the hash. The selection set now applies to these as it does to an array of hashes, as it already did in Python, PHP and Node.js.
- **A GraphQL query gets only the fields its type declares.** The selection set kept unselected columns out, but nothing checked a selected field against its type, so `{ items { hidden_hash } }` over a `SELECT *` resolver still sent any column a client named, a password hash the type leaves out included. A field the type does not declare is now refused with `Cannot query field "x" on type "T".`, and an object-typed field asked for with no selection set is refused with `Field "x" of type "T" must have a selection of subfields.` Both are the GraphQL spec's rules (5.3.1 and 5.3.3), both run before any resolver, and the wording is graphql-js's, the same in all four frameworks. **This is a deliberate break:** a query that named an undeclared field, or asked for an object with no selection set, now gets an error and `"data": null` instead of data. Declare the field on the type. A type the schema does not declare is not checked, an unknown root field still resolves to `null`, and a field with a type resolver registered (`Tina4::GraphQL.resolve("Type", "field")`) counts as declared.

### Fixed

- **A modifier chained on `Tina4.any` works, and reaches every method.** `Tina4.any("/x") { ... }.role("admin")` raised `undefined method 'role' for an instance of Array`, because the call returned the list of method names. It raised after the five routes were registered, so where a broken route file is skipped (`TINA4_DEBUG=true`, or `TINA4_STRICT_DISCOVER=false`) they were served without the guard: anyone could GET, and any valid token could write. Elsewhere the app did not start. It now returns a `Tina4::RouteSet` instead of that Array (its `routes` lists the five), and `.secure`, `.no_auth`, `.no_csrf`, `.role`, `.can`, `.cache`, `.max_body_size` and `.middleware` apply to GET, POST, PUT, PATCH and DELETE. `Tina4::Router.any` and a group's `any` already did.
- **A memcached ttl over 30 days lasts exactly that long, whatever the server's clock says.** Past 30 days memcached reads the expiry as a moment on its own clock, and Tina4 worked that moment out from the app's clock. memcached's clock drifts from the wall clock (3s behind on a CI runner, about 1s every 20s in a Docker Desktop VM), so every long cache entry and session lived longer or shorter by the drift: a server a day behind kept a 60-day entry for 61 days. The cache backend and the session handler now read the server's own time (`stats`) and stamp the expiry from that. A ttl of 30 days or less is unchanged and costs nothing; a longer one costs one `stats` round trip per write. A proxy that answers `stats` without a time falls back to the app's clock.
- **A forked process no longer breaks its parent's Firebird connection, and holds no SQL Server socket.** The `fb` gem and tiny_tds do not expose their socket, so the ADR-0074 fork guard could not silence them. A forked child (a Puma or Unicorn worker, Tina4's forking server modes, `fork` in your own code) that ran its garbage collector freed the statements the parent's failed `execute` calls had leaked, and on exit detached the attachment, over the parent's socket while the parent used it. Measured on Firebird 5.0.2 with the 4.0.6 client, 200 rounds: the parent's attachment was dropped and silently reopened 600 times, or the parent aborted. Both drivers now record the socket their connect opened, and a forked child points it at `/dev/null`, as the PostgreSQL and MySQL drivers already do. The Firebird driver also drops the cursor of a failed `execute` straight away instead of leaving it to the garbage collector. tiny_tds did no measured harm, but its child now holds no socket to the server either.
- **MySQL without TLS works on Windows, and a login there never fetches the server's key in plaintext.** RubyInstaller's `mysql2` links MariaDB Connector/C 3.4, which demands TLS and ignores `ssl_mode`, so a server without TLS (a default MariaDB, for one) refused every connection. Tina4 now tries TLS first and, only when the server says it has none, connects in plaintext with the login plugins that send no password or key in the clear. A `caching_sha2_password` account on such a server is refused rather than fetching the server's RSA key unencrypted, the same as the Python, PHP and Node adapters. Linux and macOS (libmysqlclient) are unchanged.
- **`Tina4::Container.singleton` builds its service once, however many threads ask for it first.** The container had no lock, so threads that called `get` before the first build finished each ran the factory and each got a different object: two database pools, two clients. `get` now holds a re-entrant lock while it builds, so a factory can still call `get` for its own dependencies, and a circular dependency still raises `SystemStackError`, as in Python, PHP and Node.
- **GraphQL accepts a field, argument or variable called `on`.** The parser treated `on`, `query`, `mutation` and `fragment` as reserved words everywhere, so `{ switch { on } }` failed with `Expected name '' ... got keyword 'on'`. GraphQL has no reserved words: those four mean something only where the grammar asks for them (`... on User`, `fragment F on User`, the first word of an operation). They are ordinary names everywhere else now, as in Python, PHP and Node.
- **A `boolean_field` reads back as `true` or `false` on every engine.** SQLite, MySQL and Firebird store a boolean as an integer, and every ORM read (`find`, `where`, `all`, `select`, `load`, `to_h`, `to_json`) handed back `1` and `0`, so `if lamp.lit` was true for a lamp that was off. A NULL still reads as `nil`, and an `integer_field` is untouched. Python has always read these as booleans.
- The Firebird driver binds `true` and `false` as `1` and `0`, as the SQLite and MSSQL drivers already did. A raw boolean parameter used to raise in the `fb` gem, so a model read from Firebird could not be saved back.
- **`GraphQLSchema#from_orm` types the primary key as `ID`**, as Python, PHP and Node do. An integer key came out as `Int` and a string key as `String`, so the same model gave a different schema in Ruby. Values are unchanged: an integer key still comes back as the number.
- `GraphQL#schema_sdl` prints a type added with `add_type(name, fields)`. That form stores a plain Hash of field types, and the printer raised `NoMethodError` on it.
- **A client closing an event stream is no longer logged as an error.** Every closed tab put `ERROR SSE/stream source error: Tina4::HttpServer::ClientGone` in the log on the built-in server, and `ERROR ... Puma::ConnectionError: Socket timeout writing data` under Puma. A client leaving is the normal end of a stream: it is logged at DEBUG as `SSE/stream client disconnected`, as tina4-python logs it, whichever server wrote the chunk.
- A source that raises mid-stream is still an ERROR `SSE/stream source error`. The line between the two is who failed: a chunk the server could not write is the client leaving, anything the source raises is the source failing. A source that raised `IOError`, `Errno::EPIPE` or `Errno::ECONNRESET` itself was logged as a disconnect before; it is a source error now.
- A GraphQL resolver that returns `Model.all` or `Model.where(...)` gets its fields. Each record's selected fields came back as `null`.
- A `false` field in a GraphQL result stays `false`. It came back as `null`.
- The dev dashboard's GraphQL schema (`GET /__dev/api/graphql/schema`) works. It answered 400 whenever the app had an ORM model, and its SDL is now valid: `input` for input types, argument types by name, no scalar types listed.
- `Tina4::ServiceRunner.register("worker", daemon: true) { |ctx| ... }` runs the block. The keywords were taken as the handler and the block was dropped, so the service crashed on start with `undefined method 'call' for an instance of Hash`, though the docstring shows that exact form. A callable with keywords (`register("worker", handler, daemon: true)`) and an options Hash in the handler slot work too. A handler and a block together, or a handler that does not respond to `call`, raise `ArgumentError` when you register.
- A class-based `Tina4::Service` started by `ServiceRunner` runs. `register_service` handed the context to a `run` that takes none, so every start crashed with `wrong number of arguments (given 1, expected 0)`. `Tina4::Service#call` drops the context and runs `run`, as Python's `Service.__call__` does, so an instance can also go straight to `register("name", service, daemon: true)`.
- `tina4ruby generate queue send-email` prints `tina4ruby queue work send-email`. It printed the file slug (`send_email`), and a worker on that name watches an empty queue.
- **A pattern has to match the whole value.** `Validator#regex` and an ORM field's `pattern:` used `match?`, which finds a match anywhere: `"[0-9]{4}"` took `"x1234abc"` and `"a|b"` took `"ab"`. Ruby's `^` and `$` mark the start and end of a LINE, so `/^[0-9]+$/` also took `"123\nanything"`. Now the whole value must match, from the first character to the last, and the pattern keeps its options (`i`, `m`, `x`). Python matched from the start only; all four answer the same now.
- The consumer `generate queue` writes stops when its service stops. It wrapped `Queue#consume`, which polls forever, so `ServiceRunner.stop` waited five seconds and left the thread running. It now takes one job at a time and returns between jobs once `context.running` is false. An unfilled `handle_` stub nacks the job instead of crashing the worker. Existing consumer files are not rewritten: generate a new one or copy the loop across.

### Docs

- The `tina4-graphql` Claude command showed a hand-written POST route and calls that do not exist (`Tina4::Schema`, `GQL.resolver`, `execute_json`, `noauth: true`, `request.raw_body`). It now builds the schema on `Tina4::GraphQL#schema` and uses the built-in `register_route`.
- CLAUDE.md said `Container.register` with a block builds once and memoises. It builds a new object on every `get`; `Container.singleton` is the one that memoises.

### Upgrading

- A pattern that relied on matching a part of the value now refuses the rest. To keep the old answer, say so in the pattern: `"abc.*"` for "starts with", `".*abc.*"` for "contains". A value of several lines needs the `m` option for `.*` to cross a line break: `/.*abc.*/m`.
- Code that compared a boolean field to `1` or `0` (`lamp.lit == 1`) now gets `false` every time. Compare to `true` and `false`, or just test the value.
- A query that declares a variable for the key with the old type, `query ($id: Int!) { user(id: $id) { ... } }`, no longer matches the schema: declare it as `ID!`, which is what the argument has always been. A client that reads the schema, or generates code from it, sees `id: ID` where it saw `id: Int` or `String`: regenerate those types.

## 3.13.173 - 2026-12-21

### Security

- **What a block prints is text, never template code.** In a template with `{% extends %}` the output of every block was rendered a second time, so a visitor's text holding `{{ ... }}` ran as a template and could read everything the page was given. A block is rendered once now, and its output goes into the page as it is. If you update for one thing, update for this.
- **GraphQL checks the arguments of the queries `from_orm` builds, and `Database#fetch` takes only whole numbers for `limit` and `offset`.** Both values were written into the SQL text unchecked, so a GraphQL list query could carry SQL in `offset` without signing in. A value that is not a whole number is refused before any SQL is built.
- **Mail refuses a line break in an address, a header name or value, the reply-to, the subject, the from name or an attachment name.** These values were written into the message and the SMTP conversation as given, so one taken from a contact form could add headers or recipients, or send a message of its own. The send returns a failure naming the field, before it connects. A header value may still be folded: a line break, then a space or tab, then more text.
- **A logout can no longer be undone.** A request that was saving the session when another one logged out wrote the deleted session back, so a copied cookie stayed signed in. A save now writes a stored session only while the store still holds it, on every store.
- **Login guards you copied from our docs need one more check.** The guards in the documentation accepted any valid token, and the form token a public page carries is one, so a visitor could pass them. The docs and the skills now check `Tina4::Auth.identity_payload?(payload)`. The built-in guards always refused it.

### Fixed

- `{% raw %}` text stays raw when an extending template comes from the cache and when a live region refreshes. A block inside a `{% live %}` region refreshes with fresh data; it used to stay as it was first shown.

### Upgrading

- A page that printed template code from its data through a block, on purpose, prints it as text now. Render such text with `render_string` yourself, and only when you wrote it.
- A `{% block %}` written inside a `{{ }}` or `{% %}` tag is an error.
- Log out with `destroy`. Our examples used `clear`, which empties the session and leaves it alive.
- A session handler of your own works as before. Give it `update(id, data, ttl)`, which writes only a session that is still stored and answers whether it did, and a logout holds there too.
- `limit:` and `offset:` raise `ArgumentError` for a fraction, an empty string, `true` or a symbol. A string of digits still works.
- Arguments declared as a hash (`{ type: "Int!" }`) are now checked for type and for being required, as the string form always was.
- If you wrote your own login guard with `valid_token`, add the identity check above.

## 3.13.172 - 2026-12-18

### Breaking: a middleware class without a hook stops the boot (ADR-0123)

- A middleware class with no `before_*` or `after_*` hook was accepted and never ran, so a guard with a misnamed hook let every request through: `before` alone is not a hook name. The app now refuses to start with `MiddlewareConfigError`, naming the class, the route it is on and the methods it has. A class attached after the boot refuses its requests with a logged 500 instead of letting them through.
- **Upgrading:** if the boot stops, give the class a hook such as `before_check`, or remove it. If it was meant to guard a route, that route has been open: check what was reachable.

### Fixed

- An `after_*` hook that returns the `[request, response]` pair keeps the response again, as it did up to 3.13.170, and logs a warning once per hook. 3.13.171 answered 500, which took down every page of an app with one such global hook. `nil`, or a Response to replace it, is still the form to write. A pair carrying a different response stays a logged 500.

## 3.13.171 - 2026-12-17

### Breaking: middleware hooks answer from one table (ADR-0045)

- **An `after_*` hook that returns the `[request, response]` pair now answers 500.** It returns `nil` to keep the response, or a `Tina4::Response` to replace it. Anything else, the pair and `false` included, is logged as `middleware protocol error` and the request gets a 500. When the hook is global that is every routed page, health checks you route yourself included. Up to 3.13.170 the pair was accepted, and 3.13.172 accepts it again.
- **Upgrading:** in every `after_*` hook, change `[request, response]` as the last line of the hook to `nil`. Changes the hook made to the response are kept.
- `before_*` hooks still accept the pair. Returning something outside their table (`true`, a string, a pair carrying a different response) is now a logged 500 as well, instead of carrying on. `ResponseCache#after_cache` returns `nil`.

### A swallowed cache error is logged (ADR-0024)

- A Redis/Valkey cache operation that hits a backend error still fails open (a miss, a no-op, `false`, a size of 0) and now logs a warning naming it: `Cache get failed; serving fail-open (backend error swallowed)`, for get, set, delete, clear and stats, on both the `redis` gem and the raw transport. At most one line per operation a minute; the next one says how many were held back. Building a backend that cannot be reached logs only the "falling back to 'file'" line. The raw transport no longer drops an error reply: a rejected `SELECT` makes the backend unavailable (it used to run on database 0), and an error reply to `SCAN` is logged instead of reading as an empty cache. Started by Schalk (SAB13711) in #255.

### `.cache` really caches

- X-Cache: MISS and X-Cache-TTL are sent only when the response is stored, with the lifetime it was cached for; a HIT reports the seconds left.
- `Router.get(...).cache` set a flag nothing read, so the route was never cached unless `ResponseCache` was also listed as middleware. Now `.cache` puts the route behind the response cache with no middleware listed. `.cache(ttl)` takes an optional TTL, and with none the TTL is `TINA4_CACHE_TTL` (default 60). It is the same `ResponseCache` with the same rules (no-store, RFC 9111 freshness, per-credential entries, never a page with a cookie-bound form token). A route that already lists `ResponseCache` keeps it, and a given TTL replaces it. The dev-admin route list now reports the declaration (it asked for a `cached?` method that did not exist, so every route read as uncached).
- Upgrading: a route marked `.cache` that relied on the declaration doing nothing will now serve cached responses for its TTL. Remove `.cache` from any route whose GET response must be fresh on every request.

### Breaking: rate limiting settled (ADR-0049)

The limiter stays off by default, as it was in Ruby; once on, it is one token bucket in the dispatcher, and what it accepts changed.

- **The dispatcher counts every request itself once `TINA4_RATE_LIMIT` turns limiting on.** `Tina4::DefaultRateLimiter` is no longer registered as global middleware: the rate-limit stage runs before CORS preflight, route matching and the auth gate. Health and readiness probes (exact paths only) and a valid CORS preflight (an `Origin` and an `Access-Control-Request-Method`) are never counted; a bare `OPTIONS`, `HEAD`, a 404, a static file and a failed sign-in are. `Tina4::DefaultRateLimiter.attach_from_env` still reads the policy and returns whether limiting is on, but registers nothing. Migrate: drop any `Tina4::Middleware.use(Tina4::DefaultRateLimiter)` of your own; it no longer adds anything.
- **A token bucket replaces the sliding window.** The limit is the burst and tokens come back at limit/window a second, so a client that used its quota gets one request back every window/limit seconds instead of all of them at the end of the window. A refused request takes no token. The clock is monotonic.
- **The limit, once on, defaults to 240, not 100.** `TINA4_RATE_LIMIT=true` (or `on`, `yes`) turns it on at 240 per 60 seconds; a positive whole number is still the limit. `TINA4_RATE_WINDOW` accepts decimals (`0.5`) and is checked even while the limiter is off. `Tina4::RateLimiter.new` with no numbers now follows the global policy (240 when `TINA4_RATE_LIMIT` is unset). Migrate: set `TINA4_RATE_LIMIT=100` to keep the old number.
- **`X-RateLimit-Reset` is the Unix time the bucket is full again** on every response (it was now + window when allowed and the oldest request + window when refused). `RateLimiterMiddleware.check(ip)` reported `reset` as a number of seconds; it is now that Unix time too. Migrate: a client that slept for `X-RateLimit-Reset` seconds sleeps for `X-RateLimit-Reset - now`, or uses `Retry-After`.
- **The 429 body is `{"error":"Too Many Requests","status":429,"retry_after":N}`** (it had no `status`) with `Retry-After: N`, `Cache-Control: no-store`, `Content-Type: application/json`, the rate fields, CORS for an allowed origin and the security headers; `HEAD` gets no body.
- **The rate fields are framework-owned.** While limiting is on, `X-RateLimit-Limit`, `-Remaining` and `-Reset` are written last; a route that sets them does not change what goes on the wire.
- **`RateLimiterMiddleware` uses the global buckets and never counts one request twice.** Attached to a route it used to keep its own count after the auth gate. `RateLimiterMiddleware.check(ip)` and `RateLimiter.new.check(ip)` take a token from the global bucket. Migrate: for a route's own numbers use `Tina4::RateLimiter.new(limit: 10, window: 60)` (`check(ip)`, `apply(ip, response)`, `before_rate_limit`), which keeps its own buckets with the same algorithm. `Tina4::RateLimiter.hit` and `.sweep` (the sliding-window internals) are gone.
- **`TINA4_TRUSTED_PROXIES` is validated at boot.** A malformed entry (an empty member, a port, brackets, a zone id, a hostname, a zero-padded octet, a bad prefix, or a value mixing the comma and JSON forms) stopped being skipped with a log line: the boot now stops with a `Tina4::RateLimitConfigError` naming it, whether or not limiting is on. Changed after boot, an invalid value trusts no proxy and is logged once. Migrate: fix the entry. A JSON array (`["10.0.0.0/8", "fd00::/8"]`) is accepted too, and `10.0.0.5/8` still means `10.0.0.0/8`.
- **`request.ip` ignores a malformed `X-Forwarded-For` from a trusted proxy as a whole** and uses the proxy's own address; when every hop is a trusted proxy the leftmost one is the client, a single valid `X-Real-IP` is used only when there is no `X-Forwarded-For`, and every address is canonical (IPv6 compressed lower case, IPv4-mapped unmapped). Before, the malformed text itself could become the client address. A request with no socket peer has `request.ip == ""` (it was `"127.0.0.1"`), and is limited as `ip:unknown`.
- **New `TINA4_RATE_LIMIT_URL`**: `memory://` (default) or `redis://` / `valkey://` (`[[user]:password@]host[:port][/db][?prefix=name]`) to share one quota between workers through one atomic Lua script, over the framework's own RESP client (no gem). With limiting on, `memory://` and `WEB_CONCURRENCY` above 1 stops the boot, and so does a Redis that does not answer. An outage after boot lets requests through with no rate fields, logs one error a minute and sets `Tina4::RateLimiter.degraded?` until Redis answers again; it never falls back to process memory. Errors never show the URL's password.

### A public form page stores no session (ADR-0119)

- `{{ form_token() }}` rendered for a visitor without a session binds the token to a signed `tina4_csrf` cookie (HttpOnly, SameSite=Lax, Path=/, Secure on HTTPS, browser-session lifetime) instead of storing a session. A visitor with a session keeps the session binding. The CSRF middleware refuses a cookie-bound token without its cookie, with a cookie whose signature does not verify, or with another visitor's cookie (403 `CSRF_INVALID`).
- A response carrying a cookie-bound token is sent `Cache-Control: no-store`, replacing any `Cache-Control` the route set, and `ResponseCache` never stores it.
- Upgrading: forms rendered before the upgrade keep working (their session was stored and lives until it expires). During a rolling upgrade, an anonymous form rendered by 3.13.171 and posted to an older instance is refused with 403.

### Response types (ADR-0050): one buffered response, strict JSON, explicit types

A handler now builds one response object; nothing reaches the socket until the after-middleware has run. These change what your routes send, so read the migration lines.

- **A returned String is plain text.** The framework no longer looks for a `<` and calls it HTML. `return "<h1>Hi</h1>"` is now `text/plain; charset=utf-8`. Migration: `response.html("<h1>Hi</h1>")`, or `response.render("page.twig", data)`. `response.call(string)` and `response.send(string)` behave the same way.
- **Returning nothing keeps the response as you left it.** A handler that sets a status, a header or a body and returns `nil` sends exactly that; only a response nobody touched becomes 204. It used to be an empty 200.
- **Strict JSON.** `response.json`, `response.call(hash)` and a returned Hash or Array raise `Tina4::ResponseSerializationError` for NaN, Infinity, an Integer outside +/-(2^53-1), a Set, a non-string key, a cycle, or an object with no `to_h`/`to_response_data`/`to_dict`. In production that is the generic 500; the log names the type and a bounded path such as `$.users[2].balance`, never the value. Values JSON has no type for are written the way the ORM writes them: `Time`/`DateTime` as ISO 8601 with a `T` (`Z` for UTC, the offset when one was given, no offset for a local-clock `Time`; a fraction only when it is not zero, trailing zeros trimmed), `Date` as `YYYY-MM-DD`, a binary (ASCII-8BIT) String as base64, `BigDecimal` as its exact decimal string, a Symbol as its name. `ORM#to_json` and `DatabaseResult#to_json` follow the same rules. Migration: turn a Set into an Array, send large integers as strings, and `.force_encoding("UTF-8")` a binary String you mean as text (`request.body_raw` is binary, so `response.json({ body: request.body_raw })` now sends base64).
- **JSON is `application/json`** with no `charset` parameter (JSON is always UTF-8).
- **`html`, `text` and `xml` take a String** and raise `TypeError` for anything else; `call(data, status, content_type)` with a non-JSON content type does too. Migration: `response.json(data)` for structures.
- **An omitted status keeps the current one**, so `response.status(201)` followed by `response.json(data)` sends 201 (json used to reset it to 200). A status must be an Integer from 200 to 599, or `ArgumentError`.
- **`redirect(url, status = 302)`** accepts 301, 302, 303, 307 and 308 only, refuses a URL with control characters or surrounding whitespace, percent-encodes non-ASCII, and sends no body and no Content-Type.
- **`add_header` appends**: a second value for a list header is joined with `, `, a second `Set-Cookie` is its own field, and a singleton (Content-Type, Location, ETag, ...) is replaced. `header(name, value)` still replaces.
- **`file(path, status: 200, content_type: nil, download: false, filename: nil, root: nil)`** streams the file in 64 KiB pieces instead of reading it into memory (a 64 MiB file served to a slow client stays under 16 MiB of growth on both the built-in server and Puma). A directory, FIFO or missing file is 404; a `..` segment is still 403; with `root:` the resolved file, symlinks followed, must stay inside it. `download: true` sends `Content-Disposition: attachment` with an ASCII `filename` and a UTF-8 `filename*` when the name is not ASCII; `filename:` must be one basename. The content type comes from a fixed extension table, else `application/octet-stream`. Migration: `status:` and `filename:` are new keywords; the old call still works.
- **204, 205 and 304 carry no body, Content-Type or Content-Length** on the built-in server and on Puma (Puma wrote `Content-Length: 0` for 205 and 304).
- **`response.send` with no arguments returns the response** instead of a Rack triple.
- **Removed `response.csv(...)`**. Migration: `response.header("Content-Disposition", 'attachment; filename="export.csv"')` then `response.call(csv_string, 200, "text/csv; charset=utf-8")`, or write the file and `response.file(path, download: true)`.
- **Removed `response.add_cors_headers(...)`**. CORS is the CORS middleware's job: set `TINA4_CORS_ORIGINS` (and `TINA4_CORS_METHODS`, `TINA4_CORS_HEADERS`, `TINA4_CORS_CREDENTIALS`) in `.env`.
- The framework's own routes that relied on the old guess now say what they send: the live-block fragment route uses `response.html` and `response.text`.
- Fixed: an anonymous `Class.new(Tina4::ORM)` with `table_name "x"` raised `NoMethodError` when the table name was read.
- `request.headers`, `request.cookies`, `request.remote_ip` and `request.ip` are UTF-8 text on both servers (the parsers hand them over as bytes), so `response.json({ agent: request.headers["user-agent"] })` sends the text, not base64. `request.env` stays exactly as the server gave it.
- `response.call(bytes)` after `response.header("Content-Type", "image/png")` keeps the declared type (ADR-0072); it fell back to `application/octet-stream`.
- Static files keep their own content types (Feature 41); the ADR-0050 table applies to `response.file`.
- Fixed: a model inside a structure handed to `JSON.generate` (or `[model].to_json`) raised `ArgumentError`, because `ORM#to_json` did not take the `JSON::State` Ruby passes.
- The customer feedback relay (`POST /__feedback/api/turn`) forwards the agent's reply as it came: its status, its Content-Type and its exact bytes. It used to parse the reply and write it again, which changed spacing, key order and integers past 2^53, and under strict JSON would have turned some replies into a 500. A reply with a status outside 200-599 or an unusable Content-Type is a 502.

### Health and readiness (ADR-0046): a system-route tier, readiness, Docker HEALTHCHECK

- **Health and readiness are system routes.** `/__health` (`TINA4_HEALTH_PATH`) and `/health`, and the new `/__ready` (`TINA4_READINESS_PATH`) and `/ready`, are answered first, before the session, CORS, rate limiting, every middleware (pre-match, global, group, route; before and after), the auth gate and route matching. Only the request id, the security headers and the request log touch them. `Tina4::Health.system_path?(path)` is the one predicate the rest of the framework asks. Migration: probe-specific logging or metrics written as application middleware no longer sees these paths; read the request log instead.
- **An application route on an exact reserved path fails startup**, with any method, naming the path and the word "reserved". A parameterised catch-all (`any("/{slug}")`) is allowed and never shadows them. Migration: move an app route declared on `/health`, `/__health`, `/ready`, `/__ready` (or your configured paths) to another path.
- **Paths are validated, never repaired.** `TINA4_HEALTH_PATH` and `TINA4_READINESS_PATH` must be absolute, start with exactly one `/`, and be segments of `[A-Za-z0-9._~-]` with no `.` or `..`; unset or empty selects the default. `ping` used to become `/ping`; it now stops the boot with a message naming the variable, as does a trailing slash, a parameter, a query or a health/readiness overlap (`TINA4_HEALTH_PATH=/health` and `TINA4_READINESS_PATH=/ready` are allowed). Both are resolved once at server boot, after `.env`. Migration: correct the value in the environment.
- **Readiness is new.** `/__ready` and `/ready` answer `{"status", "uptime", "framework", "checks"}` (plus `version` in debug only): 200 when every check passed or none exist (`"checks": {}`), else 503. Each check is `{"status": "ok"|"error", "latency_ms": n}`, sorted by name; no exception text, host or credential is ever shown. Register checks with `Tina4::Readiness.register(name) { ... }` (a check passes only when it returns exactly `true`; a duplicate or invalid name raises), and remove one with `Tina4::Readiness.unregister(name)`. Every opened `Tina4::Database` registers the framework `database` check (`SELECT 1`; Firebird `SELECT 1 FROM RDB$DATABASE`; MongoDB `ping`); `Tina4::Readiness.unregister("database")` downgrades it for good. All checks start together and share one deadline, `TINA4_READINESS_TIMEOUT` seconds (default 5; a value that is not a number above zero stops the boot). A check still running from an earlier probe is joined, not started again.
- **GET and HEAD send `Cache-Control: no-store` and no `ETag`**, so a cache or a conditional request can never replay an old healthy answer (`If-None-Match: *` is never a 304). Any response that sends `Cache-Control: no-store` no longer gets the automatic ETag. OPTIONS answers 204 with `Allow: GET, HEAD, OPTIONS`; POST, PUT, PATCH and DELETE answer 405 and never reach an application route.
- **Uptime** stays monotonic and now starts when the server boots, once per server.
- **Readiness answers 503 from the moment graceful shutdown starts** (ADR-0047), with `"status": "error"` and `"checks": {}` (the checks are not run); liveness stays 200 and in-flight requests drain. On the built-in server a health or readiness request the server was already reading when the signal landed is answered by the system tier (it used to get the transport's plain 503 "Service shutting down", liveness included); an idle keep-alive connection is still closed at that moment, so most probes see a refused connection, which withdraws traffic the same way. Under Puma, `Tina4.shutting_down?` turns true only after Puma has drained, and Puma refuses new connections from the signal on. Migration: none.
- **A shared rate-limit provider gates readiness.** With `TINA4_RATE_LIMIT` on and `TINA4_RATE_LIMIT_URL` other than `memory://`, the framework `rate_limit` check is registered: an error while the limiter is degraded (the provider is unreachable and requests are let through), ok once it answers again. It reads the flag only, so it adds no network call to a probe. `Tina4::Readiness.unregister("rate_limit")` downgrades it. Migration: an instance whose Redis is down now leaves the load balancer instead of serving unthrottled.
- **Docker images carry a `HEALTHCHECK`** on `/health`, using the image's own Ruby (no curl or wget), in the base image and in the Dockerfile `tina4ruby init` writes. Migration: `docker ps` now shows a health status; plain `docker run` does not restart an unhealthy container (Swarm and Kubernetes act on it, and Kubernetes uses its own probes: `/health` for liveness, `/ready` for readiness).

### Breaking: a bad shutdown timeout stops the boot (ADR-0047)

- **`TINA4_SHUTDOWN_TIMEOUT` must be a positive number of seconds.** `0`, a negative number, or anything that is not a plain decimal (`abc`, `30s`, `1e3`, `1_000`, `Infinity`) now stops the boot with a message naming the variable, on the built-in server and under Puma. It used to log a warning and drain for 30 seconds. Migrate: set a positive number (fractions are fine, `7.5`), or remove the variable for the 30-second default.
- **`TINA4_SHUTDOWN_TIMEOUT=0` no longer means close immediately.** Ruby honoured an explicit `0` as "drop every in-flight request on the first signal"; it is now a boot error like any other non-positive value. Migrate: use a small positive budget such as `0.5` if you want a near-immediate stop.
- **The timeout is the whole shutdown budget, split in two.** In-flight requests drain for `timeout - reserve`; the hooks, the database close and the final log flush then get a guaranteed reserve of `min(5s, timeout / 4)`, so a slow request can no longer eat the cleanup time. With the default 30s, requests drain for 25s. Puma's `force_shutdown_after` is now the drain (it was the whole timeout), and Tina4's cleanup runs inside the reserve after Puma returns.

### Added

- **`Tina4.on_shutdown { ... }`** (or `Tina4.on_shutdown(callable)`) runs a block when the process shuts down gracefully. Hooks run once, newest first, before Tina4 closes its own resources, so the database is still open; one that raises is logged and the next still runs, and one still running when the budget ends is abandoned. It returns a handle whose `remove` takes the registration back, and registering once shutdown has started raises. `Tina4.shutting_down?` says whether it has started. Both work on the built-in server and under Puma.
- Shutdown logs the same events in all four frameworks: `shutdown_started`, `shutdown_timeout` (the drain deadline cut work off), `shutdown_resource_error` and `shutdown_completed outcome=drained|forced`.

### Fixed

- PostgreSQL stores binary bytes with NUL bytes through a bound parameter. An ASCII-8BIT String (or one that is not valid in its encoding) bound through `execute` or an ORM save raised `ArgumentError: string contains null byte`; it now goes to the server as a binary `bytea` parameter, the way the Python master sends `bytes`, and comes back as the same ASCII-8BIT bytes. Text still binds as text.
- MSSQL reads a `VARBINARY(MAX)`, `NVARCHAR(MAX)` or other (MAX) value whole. FreeTDS cut every such value to its first 4096 bytes without an error; the driver now sets `TEXTSIZE` to the maximum on connect, as pymssql does. MSSQL binds an invalid-UTF-8 String as bytes too.
- `ORM#load("filter", params)` works on Firebird and MSSQL. It appended a literal `LIMIT 1`, a syntax error on both.

### Added

- **`TINA4_COEP`, an opt-in Cross-Origin-Embedder-Policy header (ADR-0097).** Unset or blank sends
  no header, as before. `require-corp`, `credentialless` or `unsafe-none` is sent as written on
  every response the security headers reach (routed, static, 404); with `TINA4_COOP=same-origin`
  that makes the page cross-origin isolated, which `SharedArrayBuffer` and WASM threads need.
  Any other value sends no header and logs one warning naming it. Proven by `spec/coep_contract_spec.rb` on a
  real server.
- **`ormcollection_contract.json` (ADR-0064).** The shared fixture ADR-0064 owed now drives
  `spec/ormcollection_contract_spec.rb` against a real SQLite file and real PostgreSQL. No behaviour change: all
  four frameworks already agreed on every call.

### Changed

- A connect failure the database driver itself calls a timeout ("timeout expired", "timed out") is now reported as the Tina4 connect-timeout error naming `TINA4_DATABASE_CONNECT_TIMEOUT`, even when it arrives before the bound (libpq times itself on the wall clock). PHP already did this; the driver's error is kept as the cause.
- A database connect timeout is decided and reported on the monotonic clock only (as in Python, PHP and Node). It took the larger of the monotonic and wall-clock readings, so a wall-clock step turned a fast connect failure into a "timeout" with a wrong elapsed time. `DatabaseAdapter.bound_reached?` now takes `(elapsed_monotonic, seconds)`.
- A route parameter never carries a `..` segment: `/files/..`, `/files/%2e%2e` and `/files/a%2F..` now get 404 instead of reaching a `/files/{name}` route with `..` in the parameter (same in all four frameworks).
- New `Tina4::Auth.needs_rehash(hash)`: after the password check passes, it says whether the stored hash should be replaced with a fresh `Tina4::Auth.hash_password(password)` (it is not in the `pbkdf2_sha256$iterations$salt$hash` form, or uses fewer iterations than new hashes). The generated `/api/auth/login` route now does this.
- The built-in server no longer resolves `.` and `..` segments before routing: `/x/../users` gets 404 (it reached `/users`), and `/../x` gets 404 instead of 400, as in the other three frameworks.
- `Tina4::API` treats only `http://` and `https://` (as written) as an absolute URL, the same check as the other three frameworks.
- **The gallery has moved to [tina4stack/tina4-demos](https://github.com/tina4stack/tina4-demos)** (ADR-0120) (the `ruby/` folder). If you deployed a gallery demo into `src/`, delete it; [`demos/README.md`](demos/README.md) lists the files. The gem no longer ships `lib/tina4/gallery/`, the dev admin no longer serves `/__dev/api/gallery` or `/__dev/api/gallery/deploy`, and the welcome page shows a short Demos section with links to the demos repository instead of the gallery cards, **Deploy & Try** and **View** buttons. The welcome page makes no request of its own.

### Breaking: CORS policy validated at startup (ADR-0048)

- **`TINA4_CORS_ORIGINS=*` with `TINA4_CORS_CREDENTIALS=true` now stops the app at startup** with an error naming both settings (`Tina4::CorsConfigError` from `Tina4.initialize!`). It used to warn and send no credentials header. Migrate: list the exact origins (`TINA4_CORS_ORIGINS=https://app.example.com`), or set `TINA4_CORS_CREDENTIALS=false` if the browser sends no cookies.
- **An invalid `TINA4_CORS_*` value stops startup** naming the setting: an origin with a path, query, userinfo or wildcard host, a scheme other than http(s), `*` beside other origins, an empty list entry (`a,,b`), a method or header name that is not a token, `*` in `TINA4_CORS_EXPOSE_HEADERS`, a credentials value other than true/false/1/0/yes/no/on/off, or a max-age that is not a whole number of seconds. A list may also be a JSON array (`["https://a.example","https://b.example"]`). A configured origin is compared as `scheme://host[:port]` lower-cased, so `https://App.Example:443/` matches the browser's `https://app.example`.
- **The policy is read once, after `.env`**, and every request uses it (it used to be read on the first request, after a handler could already have changed `ENV`); changing the environment while the app runs changes nothing.
- **New: `Access-Control-Expose-Headers: X-Request-ID`** on an allowed cross-origin response (never on a preflight or a refusal), so browser code can read the request id. `TINA4_CORS_EXPOSE_HEADERS` changes the list.

### Added: the logger can name a wrapper's caller

- **`levels_back:` on every `Tina4::Log` event method** (`debug`, `info`, `warning`, `error`, `critical`). A logging helper passes `levels_back: 1` and the `function` field (`TINA4_LOG_FUNC=true`) names the helper's caller instead of the helper. The default of 0 stamps exactly as before, a negative value counts as 0, and a depth past the top of the stack leaves `function` out. A lambda or block counts as a frame, as in the other three frameworks (it used to be skipped, so a lambda wrapper named one frame too high). The value must be an `Integer`: `"1"`, `1.5`, `true` or `nil` raises `Tina4::LogArgumentError` naming `levels_back`, and nothing is written. Started by Schalk in #253.
- **Keywords are context.** `Tina4::Log.warning("msg", error: "x")` logs `{"error": "x"}`, and keywords merge into an explicit context hash (a keyword wins over the same key). Without this, declaring `levels_back:` would have made every existing keyword call raise "unknown keyword". `levels_back:` itself never lands in context; a hash key called `"levels_back"` is ordinary data.
- **The logger finds its own frames by file, not by method name.** An app method called `info` or `error` used to be skipped as if it were the logger: it was never stamped, and a facade that passed `levels_back: 1` named one frame too high. Both are fixed.

### AutoCrud pagination bounds (PAGE-DEC-01)

- The list endpoint now clamps the low end the way it already capped the high end. `?limit=0`, a negative `?limit=` or a zero or negative `?per_page=` gives a one-row page (it used to read the whole table, past the 100-row cap), a negative `?offset=` becomes 0, and an offset past 9007199254740991 (2^53-1), sent directly or worked out from a huge `?page=`, is clamped to it instead of answering 500. A non-numeric `?limit=` (`?limit=abc`) now falls back to the default page of 10, as in Python; `"abc".to_i` made it a one-row page. Thanks to Schalk (SAB13711), who wrote the clamp.
- The reported `page` is capped at 9007199254740991 as well. With the offset at that ceiling and `?limit=1`, the page worked out to 2^53, which the strict JSON encoder refuses, so `?offset=<huge>&limit=1` answered 500; it now answers 200 with `page` 9007199254740991. `DatabaseResult#to_paginate` and `ModelCollection#to_paginate` cap the page the same way for a direct caller.

## 3.13.170 - 2026-12-05

### Hardening and behaviour changes

- **The API key attaches no user.** `Authorization: Bearer <TINA4_API_KEY>` still opens a secured route, but `request.user` is now nil (it was `{"_auth" => "api_key"}`), and the key is accepted from the Bearer header only (it was also accepted as the body `formToken`). `.role()`/`.can()` routes still answer 403. The gate records the key in `env["tina4.auth_api_key"]` (#219).
- **`FreshToken` keeps the expiry it arrived with.** For a body `formToken` the gate returns the same token instead of re-signing it with a new full lifetime (#219).
- `valid_token` returns nil for a signed token whose payload is not a JSON object (the gate used to answer 500), and `validate_api_key` compares bytes (a value with the key's length in characters but not in bytes raised, and the gate answered 500) (#219).
- **Token time claims:** a claim that is not a finite number (such as `1e400`) is a 401, not a 500 (#223).
- **Password hashes:** `check_password` refuses a stored iteration count that is not a plain whole number from 1 to 5,000,000 (`1000x` was read as 1000), or an empty salt or hash, before any hashing; `hash_password` raises `ArgumentError` outside that range. The default stays 260000 (#219, #223).
- A route with `.role()`/`.can()` that is also `.no_auth` keeps its guard in either order (no token is 401, the wrong role is 403); it used to answer anonymous callers when `.no_auth` came after the guard. The route reports `auth_required` as true, and the Swagger document marks it as needing a token (#215).
- With `TINA4_CSRF` on, a Bearer value with whitespace around it no longer exempts a write from the form-token check. The scheme is read in any case through the new `Tina4::Auth.bearer_from_header` (#215, #219).
- **Proxy headers:** the CORS same-origin check honours `X-Forwarded-Host` only from a peer listed in `TINA4_TRUSTED_PROXIES`, as `X-Forwarded-Proto` already was (#218).
- **Sessions:** a failed store read keeps the cookie's id but marks it unconfirmed, so for the rest of that request nothing is written under that id and no cookie is sent (#218).
- **Sign-in:** the skill references now call `request.session.regenerate` at sign-in, so the id the browser had before signing in does not open the signed-in session. Do the same in your own sign-in routes (#222).
- **Rate limiter:** the global limiter runs before route matching and the auth gate, so 404s and failed sign-ins count (#217).
- **SSO:** introspection mode (the default) now checks the ID token's `iss`, `aud`/`azp`, `exp`, `iat`, `sub` and `nonce`, as `TINA4_SSO_VERIFY=jwks` does; its `sub` must match the introspected subject, and a refresh that returns an ID token is checked the same way. `iat` is required in both modes. A wrong `state` gets a 400 without cancelling the sign-in in progress (#216).
- **SSO settings have ceilings:** `TINA4_SSO_CLOCK_SKEW` at most 300 and `TINA4_SSO_JWKS_MAX_AGE` at most 86400, plain ASCII digits only; anything else fails configuration with an error naming the setting (#223).
- **`request.path` is the path the router matches:** percent-escapes decoded once, except `%2F` and `%25`. `request.raw_path` is the path as sent. Path-pattern middleware (`Tina4::Middleware.before(pattern)`) matches the decoded path too (#220).
- **Response cache:** an entry never outlives the response's own `s-maxage`/`max-age`/`Expires`, and a response that is stale on arrival is not stored (#220).

### Fixes

- **Token lifetimes:** a lifetime of 0 now means the default lifetime (`TINA4_TOKEN_EXPIRES_IN`, then `TINA4_TOKEN_LIMIT`, then 60 minutes); it used to give a token that had already expired. A negative lifetime also uses the default, with one warning. `get_token` and `refresh_token` honour both settings (they were a fixed 60), and so do Frond form tokens (`abc` or `0` gave form tokens that had already expired) (#219).
- With `TINA4_CSRF` on, a write authenticated by `TINA4_API_KEY` is not asked for a form token (#215).
- The dev-admin route list and the MCP `route_list` report both auth gates (`Route#requires_auth?`) (#214).
- **Sign-out always works.** `POST /auth/logout` is public and ends the local session even after the provider's token lifetime has passed, or with no session. `post_logout_redirect_uri` defaults to the local path on the origin of `TINA4_SSO_REDIRECT_URI` (#216).
- **Session cookie:** it is re-sent on every response for a stored session and added to the route's own `Set-Cookie` headers instead of replacing them; `destroy()` sends an expired cookie (#218).
- **Concurrent session saves:** the file store writes to a temporary file and renames it into place, so a reader never sees a half-written record; saves of one session in one process take turns. Across processes the later save wins (documented in CLAUDE.md) (#218).
- A status set with `response.status(...)` is kept by `call`, `json`, `html`, `text`, `xml` and `render` called without a status (#220).
- `Tina4::API.new("")` sends its Authorization header, and per-call Authorization/Cookie headers, to the URL each call names. Jar cookies still need a base URL; a redirect to another origin still drops them (#220).
- A DNS or TLS failure while fetching SSO discovery counts as a failed fetch instead of escaping as `SocketError` (#223).
- The rate limiter sweeps idle addresses once a window (#217).

### Windows

- **Port probes bind without listening,** on the server's own host, and on Windows a bind beside another listener (`0.0.0.0` next to `127.0.0.1`) no longer succeeds. This covers the web server, the HTTP server, WebSocket and `Tina4.find_available_port`. A listen port outside 0..65535 raises instead of wrapping (#221).
- **Port takeover:** the netstat lookup matches the exact local port (5123 also matched 51230-51239), and stopping the holder no longer fails on Windows (#221).
- **MQTT keepalive works on Windows:** PINGREQ was never sent, so pings timed out and the broker dropped the connection (#221).
- **WebSocket close no longer hangs on Windows** when the connection's reader is waiting for data, so a dev-admin disconnect is answered (#221).
- **Memgraph:** the Bolt handshake offers versions 4.4, 4.3, 4.1 and 4.0; Memgraph 2.21 refused the 4.4-only offer. This applies on every platform (#221).
- **Dev-admin runs git, the test runner and the dependency installer without a shell,** from argument lists with `chdir:`, so they work on Windows and request values are always passed as data (#221).
- The AI installer finds tools through the `PATHEXT`-aware lookup the CLI uses (#221).
- The full rspec suite runs on Windows against the lab services; in the repo's Gemfile, rdkafka and mysql2 move to optional `:kafka` and `:mysql` groups (no dependency added or removed) (#221).

### Behaviour changes users will notice

- **Setting `TINA4_RATE_LIMIT` switches the limiter on** at `Tina4.initialize!`; before, nothing attached it at boot. A `TINA4_RATE_LIMIT` or `TINA4_RATE_WINDOW` that is not a positive whole number stops the boot with `Tina4::RateLimitConfigError` naming the setting. `false`, `0`, `no` or `off` switches it off (logged once). The policy is read once; health and readiness probes are never counted (#217).
- **SSO starts while the provider is unreachable.** One warning is logged and the app serves; the SSO routes answer `503 SSO_PROVIDER_UNAVAILABLE` and retry discovery at most once every 60 seconds (#223).
- **`TINA4_SESSION_TTL=0` never expires,** and the cookie lasts for the browser session (it went out with `Max-Age=0`); Redis/Valkey store such a record with `SET`. Negative, decimal and text values use 3600 with one warning (text used to fail every request) (#218).
- An invalid `TINA4_SESSION_NAME` (not an HTTP token) is replaced by `tina4_session` with one logged error (#222).
- A MongoDB session store with credentials (in `TINA4_SESSION_MONGO_URI` or the new `TINA4_SESSION_MONGO_USERNAME`/`TINA4_SESSION_MONGO_PASSWORD`) logs in through the `mongo` gem only; without it each operation fails with an error naming it (#222).
- A body `formToken` that fails verification is skipped, so a signed-in user posting a stale form is authenticated by the session (it was a 401) (#219).
- On a request the auth gate refuses, the app-wide after-hooks now run and the route's own do not (#220).

### Upgrade notes

- Tokens: tina4-ruby never minted a token without `exp` (a lifetime of 0 or less gave one that had already expired), so no rotation is needed for tokens it minted. If `TINA4_SECRET` is shared with an app on another Tina4 framework that minted tokens with a lifetime of 0 or less, rotate it.
- Behind a TLS-terminating proxy, list it in `TINA4_TRUSTED_PROXIES` (or set `TINA4_SESSION_SECURE=true`). Only a listed proxy's `X-Forwarded-Proto`/`X-Forwarded-Host` counts for the session cookie's `Secure` flag, HSTS and the CORS same-origin check, and the rate limiter tells clients apart only through a listed proxy.
- A MongoDB session store with credentials needs the official driver: add the `mongo` gem.
- An invalid rate-limit setting now stops startup: check `TINA4_RATE_LIMIT` and `TINA4_RATE_WINDOW` before you deploy.
- Code that read `request.user["_auth"]` to detect the API key should check `env["tina4.auth_api_key"] == true`.

## 3.13.169 - 2026-12-02

### Breaking: behaviour that changed

- **A `src/` file that fails to load stops startup (ADR-0112).** Outside `TINA4_DEBUG`, a route or model file that fails to load (a parse error included) now throws `Tina4\DiscoveryError`. `php index.php` and `tina4php serve` exit 1 before listening and name the file and the cause; under `php -S`, PHP-FPM or Apache every request, `/health` included, answers 500. Before, the file was logged, skipped and the app served without it. Debug boots and re-scans keep skip-and-log. **Upgrade:** fix the file, or set `TINA4_STRICT_DISCOVER=false` to restore the old behaviour (#404).
- **Database URL query options reach the driver (ADR-0113).** The query string of a database URL is now connection options, read once by `Tina4\DatabaseUrl`, handed to the driver and never dropped or folded into the database name. An option the engine or driver cannot honour is refused at connect instead of being ignored. `?sslmode=require` on PostgreSQL now applies (it used to connect in plain text), `?application_name=` reaches the server, MySQL `?charset=` sets the connection charset, and MSSQL `?encrypt=` / `?trustServerCertificate=` map to ext-sqlsrv (pdo_dblib refuses `encrypt=true`, as FreeTDS cannot require TLS per connection). Firebird accepts `charset` and `driver` only; PostgreSQL refuses endpoint keys (`host`, `port`, `dbname`, `user`, `password` and similar) in the query. **Upgrade:** a URL that carries an option your driver cannot honour now fails at connect; remove it or use a driver that supports it (#403).
- **One connection per process.** A forked process never uses a connection it inherited. Under `TINA4_SERVE_FORK` (the default where pcntl exists) and the `TINA4_SERVE_WORKERS` pool, a database opened before the fork was the same server session in every process, so one request's rollback could undo another request's write on PostgreSQL and MySQL. Each child now opens its own connection on first use; the parent's stays untouched. SQLite is unaffected (#399).
- **Docker base image is `php:8.6.0-nts-alpine3.23`.** The image moves from `php:8.4.27-cli-alpine3.23` to the PHP 8.6 non-thread-safe build, with mbstring compiled in (PHP 8.6 images no longer bundle it). The Dockerfile that `tina4php init` writes matches (`php:8.6-nts-alpine3.23`, mbstring built, `TINA4_OVERRIDE_CLIENT=true` so the container starts). Do not use `php:8.6-cli-*`, which is thread-safe from PHP 8.6 (#400).
- **A path parameter no longer replaces the handler's `request` / `response` argument.** A `Request` / `Response` type hint (or, untyped, `request` / `req` and `response` / `res`) now binds the request and response first, so `/items/{request}` no longer handed the segment to `$request` or raised a `TypeError` for a typed handler. The segment stays in `$request->params` (#398).
- **`tina4php generate` takes nested names for `route` only.** `generate route reports/sales` writes `src/routes/reports/sales.php`; every other generator refuses a nested name before writing anything, with a message and a non-zero exit. A failed write now rolls the whole generate back and says `Nothing was written.`; it no longer prints `Created` after a failed write (#402).

### Security

- The standalone `WebSocket` server reads each connection's upgrade request in its select loop, within `WebSocket::HANDSHAKE_TIMEOUT` (10 seconds) and `WebSocket::MAX_REQUEST_HEAD` (16 KiB), the same limits as tina4-python and tina4-ruby. A request that arrives in pieces is served, other clients are answered meanwhile, a connection that sends no complete request in time is closed, and an oversized head is answered 400 (#407).
- `TINA4_WS_MAX_CONNECTIONS` (default 10000; a value that is not a positive whole number uses the default) caps open WebSocket connections on both the built-in and the standalone server. Past the cap the upgrade is answered 503 before the handshake, and a closed connection frees its slot. In a `TINA4_SERVE_WORKERS` pool the cap applies per worker (#405).
- When a handler has already sent its status line and part of its body, an error afterwards is logged and the response ends there: no error page is appended and `http_response_code()` is not called again (#408).
- The value of a secret-valued database URL option (`password`, `pass`, `pwd`, `passwd`, `sslpassword`, or any name containing `password`, `secret` or `token`, in any letter case) is masked as `key=***` wherever a URL is shown: `DatabaseUrl::redact()`, `toSafeString()`, `print_r` / `var_dump` / `json_encode` of a `DatabaseUrl`, `scrubMessage()`, the PostgreSQL connect error and the dev MCP `env_list`. Other options such as `sslmode=require` stay readable (#409).

### Added

- `TINA4_SSO_VERIFY=jwks` verifies the ID token against the provider's JWKS (RS256 and ES256 only; strict `iss`, `aud`, `azp`, `exp`, `nbf` and `nonce`), so providers with no introspection endpoint, such as Microsoft Entra ID, work (ADR-0114). `TINA4_SSO_CLOCK_SKEW` (default 60) and `TINA4_SSO_JWKS_MAX_AGE` (default 3600) tune it; a token with no `kid` is accepted only when exactly one key fits. In both modes UserInfo is merged only when its `sub` matches the ID token's. Needs ext-openssl (#401).
- `Database::addConnectHook()` registers a hook that runs on every open connection and on each new one; the ext-pgsql and pdo_pgsql adapters replay it after a reconnect, before any statement runs. `TINA4_DB_RECONNECT_RETRY=false` surfaces a dropped connection instead of re-running the statement (#404).

### Fixed

- A PostgreSQL connection that drops after a raw-SQL `BEGIN` is no longer retried as a lone statement in autocommit, which committed half the transaction. The retry reads the server's transaction status and refuses it; pdo_pgsql also no longer swallows a drop in `fetch()`'s count probe, and reopens its handle after a `COMMIT` or `ROLLBACK` fails on a dead link. Both adapters log a warning when they reconnect (#404).
- `Migration::detectDialect()` reads the database type every wrapper forwards, so a cached or wrapped adapter gets its engine's migration DDL (#403).
- The standalone `WebSocket` server no longer discards bytes that arrive after the upgrade request head; they are kept as the connection's first frames. On Windows, a request that arrived a moment after the connection opened is served instead of being closed unanswered (#407).
- `.claude/commands/tina4-websocket.md` gave the WebSocket connection default as 1000; it is 10000 (#405).

### Changed

- The dev MCP `env_list` masks secret-valued options in a database URL or keyword DSN instead of returning it as written (#409).
- Tests pin that binary stream chunks reach the wire byte for byte and binary `Api` bodies are returned byte for byte, and that a WebSocket connection is released when the peer closes its side (#398, #406).

## 3.13.167 - 2026-11-30

### Security

- `Tina4::API` refuses a header whose name is not an RFC 9110 token, or whose value contains CR, LF or NUL (GHSA-wjrr-pmm8-x4h8). A CR/LF in a header name injected extra request headers (Net::HTTP checks values only). A refused header returns the normal error result and sends nothing; `stream_*` raise `APIStreamError` (#194).
- `Tina4::API` no longer follows a redirect from https to http, or a 307/308 that would resend a request body to a different origin; the 3xx is returned to the caller (GHSA-9pmj-4fhx-wh27, low). Same-origin 307/308, 301/302/303 (non-GET still becomes GET) and bodiless cross-origin redirects behave as before (#194).
- CSRF form tokens fail closed on session binding. A token carrying a `session_id` is refused when the request's session id cannot be resolved, and a token with no `session_id` is refused on any request that carries a session; both used to pass. The id is read with `get_session_id`. Forms rendered with `form_token()` during a request are unaffected. **Upgrade:** hand-minted `Auth.get_token({"type" => "form"})` tokens must carry the session's id (#196).
- Routes match with `%2F` and `%25` kept encoded, and each parameter (HTTP and WebSocket) is decoded exactly once as UTF-8, whichever server runs the app; the same rule as tina4-php and tina4-python. The built-in server decoded the whole path before routing, so `/f/a%2Fb` could reach a two-segment route and `/caf%C3%A9` answered 500. Static files are looked up by the decoded path, with the traversal and dotfile checks on the decoded form, and the `/__dev_reload` upgrade gate tests the same decoded path (#197).
- The health endpoint (`/health`, `/__health`, `TINA4_HEALTH_PATH`) reports `version` only with `TINA4_DEBUG=true`; in production the body is `{"status", "uptime", "framework"}` (ADR-0078). Read the version from `Tina4::VERSION` instead. `GET /__frond/live/{name}` answers an unknown name with a `text/plain` 404 instead of reflecting the name as HTML (#198).

### Fixed

- `Tina4::API#post`, `#put`, `#patch` and `#send_request` ignored an explicit `content_type:` because the client's default `Content-Type: application/json` header was applied afterwards. An explicit `content_type:` now wins; when omitted, a Content-Type configured in the client's headers applies, else `application/json` (#195).
- A route with a literal non-ASCII or space segment is reachable under Puma (`/caf%C3%A9` reaches `/café`), and a malformed escape in a parameter no longer answers 500 (#197).

### Changed

- Under the built-in server, `request.path` / `PATH_INFO` is the raw path, as it already was under Puma (#197).

## 3.13.166 - 2026-11-24

### Security

- Database URL redaction never prints the password (GHSA-h2mr-m3v3-cq8c, reported by Michael Smit). A password containing `/ ? # @ %` or a space, a URL with one slash or no colon after the scheme, a URL with no host, or a non-numeric port printed the password, or part of it, in startup logs, connection errors and exception messages, and `URI::InvalidURIError` (which quotes the URL) was kept as the raised error's `cause`. One rule now finds the password (userinfo ends at the last `@`), parsers refuse a malformed URL with a generic message and no cause, drivers are handed the userinfo percent-encoded, and a driver message that quotes part of the URL is scrubbed. Graph, the websocket backplanes, MQTT, AMQP, the Mongo session handler and the dev MCP `env_list` are covered. An unencoded `@` in a query is refused (encode it as `%40`); a value without `scheme://`, or a sqlite URL with a user:password, is refused (#192).
- A bare `any()` route keeps writes secure by default (ADR-0019). `Router.any` and group `any` registered one ANY route that was public for every method, so anonymous POST, PUT, PATCH and DELETE reached it where `Router.post` on the same path answers 401. Reads stay public; writes need a token unless the route says `.no_auth`. An app that relied on anonymous writes to a bare `any()` route must add `.no_auth` (#191; same in tina4-python#333).
- sqlite3 2.10.2 (CVE-2026-128084: sqlite3-ruby 2.10.1 and earlier truncated a SQL string or bound value of 4 GiB or more). The lockfile moves to 2.10.2, and `tina4ruby init` writes `gem "sqlite3", ">= 2.10.2"` (#189).

### Fixed

- PostgreSQL: a password containing `/`, `@`, `%` or a space can connect. `URI#password=` refused it, so such a password never worked, even percent-encoded in the URL (#192).
- A failing seed file fails loud (ADR-0108). `seed_dir` logged a failing file, carried on and returned `nil`; it now stops at it and raises `Tina4::SeedError` naming the file, the files that ran before it and the cause, and returns the executed list. `tina4ruby seed` never ran a seed file at all (it died with `NoMethodError`); it now runs through `seed_dir` and exits 1 on a failure. Dev-admin's run-seeds uses the same runner (#186, #188).
- Windows: `Auth.setup` can write the RSA key pair, the generated development `TINA4_SECRET` reaches `.env.local`, and dev-admin can edit `.env` and show a project file. Ruby on Windows rejects `File::NONBLOCK`, which every one of those opens passed (#190).
- Windows: `tina4ruby doctor`, `setup` and `deploy` pass their arguments intact to a `tina4.cmd` client (#187).

## 3.13.165 - 2026-11-22

### Fixed

- Windows: the broken-import marker name drops the drive letter's colon. It kept `C:` in the filename, so NTFS wrote an alternate data stream and no `data/.broken/*.broken` listing found the marker (#183; same rule in tina4-python#328, tina4-php#372, tina4-nodejs#211).
- `SessionHandlers::DatabaseHandler#close` is new. It releases a connection the handler opened itself, which nothing could release before. An injected connection is never closed; `close` is idempotent and the next use reopens lazily (#183; same rule as tina4-php and tina4-nodejs).
- After `tina4ruby generate migration`, the next steps name `tina4ruby migrate:status` and `tina4ruby migrate:rollback`. They said `migrate status` and `migrate rollback`, which ran a plain `migrate` and exited 0, so nothing was reported and nothing was rolled back (#184).

### Changed

- AI skills: tina4-developer-ruby carries `updated_for_version: 3.13.165`. Its content changed in 3.13.164 while the field still said 3.13.147, so an older install reported itself current; it now reports itself out of date.
- Test-only: `spec/import_helper_spec.rb` restores the file it stashes byte for byte; on Windows every full run rewrote `lib/tina4/import_helper.rb` with CRLF line endings (#183).

## 3.13.164 - 2026-11-17

### Fixed

- Template globals registered with `Tina4.template_global` / `Tina4::Template.add_global` now reach `response.render` (they rendered empty), and so does the auto-wired `t()`, which also accepts a params hash: `{{ t("welcome", {"name": n}) }}` (it raised `ArgumentError`). Class-level filters and tests reach every render whenever they are registered. A function called in a template before it was registered no longer stays a plain (empty) variable after it is registered (#179, #181; ADR-0106, ADR-0107; parity with tina4-python, tina4-php, tina4-nodejs).
- Boot no longer logs "Database connected" after a failed connect. `Database.new` logs and degrades on a failed connect, and `setup_database` logged success regardless; it now logs the success line only when the database reports a connection, otherwise a warning "Database not connected: <url>" (#172, from a contributor).
- Pooled mode (`TINA4_DB_POOL>0`) no longer claims "Database connected" before anything connects; it says the pool is configured and connects on first use. A successful connect logs one line, with the URL minus credentials, instead of two (#174).
- `tina4ruby` serve no longer prints "Port N is in use; takeover is disabled outside dev mode" for a port nothing holds (#173, parity with tina4-php#362, tina4-python#318, tina4-nodejs#198).
- `/__dev/api/system` sends `memory_mb` (the process's current RSS), so the dashboard no longer always shows "Memory: ?" (#175).

### Changed

- AI skills: the shared tina4-maintainer and tina4-js skills are synced with tina4-python; tina4-developer-ruby's contradictions are fixed against the code (frond.js API, no `{% query %}` tag, `TINA4_SWAGGER_*`, `TINA4_OVERRIDE_CLIENT` in Docker, `request.query` for query strings, realtime auth by default); the skill forbids patching the framework (#177, #180).
- AI tool files point at `CLAUDE.md` for the full API (#178).
- `llms.txt` follows the llmstxt.org specification, with link lists to the markdown docs and a CI check (#176).
- Test-only: the raw-TCP contract tests take their own free port instead of the HTTP port + 1 (#171).

## 3.13.163 - 2026-11-13

### Fixed

- A Kafka tombstone (a null-value record, such as a Debezium delete marker) no longer stops a consumer short. 3.13.162 stopped the crash but answered a tombstone with `nil`, so a single-pass drain (`consume(poll_interval: 0)`) read it as an empty queue: the records behind it were never reached, and a fresh process stopped at the same offset on every run. The poll loop now skips tombstones and keeps polling, still bounded by `dequeue`'s deadline (1 s steady state, the assign timeout on first subscribe). Nothing is committed on the tombstone path: acknowledging the next record commits past the skipped tombstones, so a restart gets past them. Acknowledge, retry and dead-letter are unchanged. Verified against a live broker producing real tombstones (#169, parity with tina4-python#309, tina4-php#357, tina4-nodejs#194).

## 3.13.162 - 2026-11-10

### Fixed

- Kafka tombstone (null-value) records no longer crash the consumer (tina4-python#303 twin). A tombstone — a record whose value is `null` (Debezium deletes, log-compacted delete markers) — reached `Tina4.parse_json(msg.payload)` on the rdkafka path, and `JSON.parse(nil)` raised `TypeError`, which `rescue Rdkafka::RdkafkaError` did not catch, so it escaped and killed the consumer; because the tombstone sits at the committed offset it was a poison pill that re-crashed on every restart. `dequeue` and the `dead_letters` reader now skip a `nil`-payload record and continue, so a following real record is still delivered. No mocks — driven against a real librdkafka producer/broker (#167).

## 3.13.161 - 2026-11-09

### Fixed

- TestClient now loads `.env` the way the app does (first-wins, `.env.local` then `.env`), so a test that does not boot the app still sees `TINA4_SECRET` and other variables instead of failing with a misleading error that points at `.env` (#296).
- `TestResponse` response-header lookups are now case-insensitive, matching `get_all`, so an assertion like `headers["Location"]` finds a header emitted as `location` instead of returning nil; the stored shape (lower-case keys, last value, emission order) is unchanged (#300).

## 3.13.160 - 2026-11-07

### Fixed
- The secure-by-default auth gate answered a tokenless request to a protected route with
  a raw `401 {"error": "Unauthorized"}` JSON tuple whatever the client's `Accept`, and a
  role/permission-guarded (RBAC) route answered a bare `403` the same way — so a browser
  that posted a form after its session expired saw raw JSON instead of the error page. Both
  now route through a shared negotiated renderer (`RackApp.negotiated_error_tuple`), the same
  negotiation every other framework error already used (ERR-DEC-02): a browser gets
  `errors/401.twig` / `errors/403.twig`, an API client the
  `{error, code, message, status, request_id}` envelope (#342).
- `Tina4::Middleware.middleware_500` answered a raw `500 {"error": "Internal Server Error",
  "status": 500}` body regardless of `Accept` and with no request id. It now negotiates the
  same way — `errors/500.twig` for a browser, the JSON envelope with the request id for an
  API client — while keeping the exception out of the body (CWE-209) (#342).
- `401` gained its `UNAUTHORIZED` entry in the error-code-name map, so the negotiated 401
  JSON envelope carries a real code rather than `HTTP_401`.

## 3.13.159 - 2026-11-06

### Fixed
- `generate route/service/queue/websocket/listener` co-emitted a spec that asserted the
  stub still raised `NotImplementedError`, so filling the handler in correctly turned the
  project's own suite red. The generated spec now asserts the handler is wired and stays
  green both as the scaffold stub and once implemented (#270).
- `tina4ruby migrate` applied a freshly scaffolded comment-only migration and recorded it
  passed, so the real SQL written later under the same filename never ran. The runner now
  keeps a migration pending while it still bears a `tina4:edit` marker and has no
  executable SQL; a scaffolded `CREATE TABLE` is real DDL and still applies (#288).
- `migrate:create create_*_view` scaffolded a runnable `CREATE TABLE <name>_view`, so
  `migrate` built a table and never the view. A `*_view` name now scaffolds commented
  `CREATE VIEW` guidance that is kept pending until written (#297).

## 3.13.158 - 2026-11-05

### Added
- Raw TCP service primitive (feature 142, ADR-0102): an in-process TCP listener with
  on_connect/on_data/on_close callbacks and a connection registry for server->device push.
- ORM chainable `skip()` / `offset()` / `take()` on the query builder.
- CodeQL static security scanning in CI.

### Changed
- Kafka queue backend commits consumer-group offsets durably, per record, and consumes
  externally-produced records (ADR-0105).
- Frond `date` filter accepts both strftime and Twig/PHP `date()` letters (ADR-0103); an
  unclosed `{% block %}` now fails loud (ADR-0104); `form.collect()` sends every selected
  option of a `<select multiple>`.

### Security
- frond.js no longer sends the signed-in bearer token to another origin or accepts a
  FreshToken from one, and no longer writes the token into a `formToken` field
  (GHSA-q2gc-fpw5-3v3c).
- The dev-reload WebSocket is gated on the raw socket peer, not only the Host header (GHSA-ppcq-wpj3-px7m).
- Resolves additional advisories shipped in this release; full notes in the documentation.
- A scheme-less `TINA4_DATABASE_URL` no longer logs its password (GHSA-cxqw-5cwf-wv3r).
- The dev file-save endpoint follows a dangling symlink before the containment check (GHSA-3p39-mqxh-gjxf).

## 3.13.157 - 2026-11-02

### Added
- Parity regression guard for the Frond malformed-`{% endblock %}` contract
  (`spec/frond_malformed_endblock_hang_spec.rb`). Ruby's `extract_blocks` is
  already safe (it advances `pos` after the inner loop); this locks the contract
  against the hang fixed in tina4-python#271. Version bump keeps all four
  frameworks in lockstep.

## 3.13.156 - 2026-11-01

### Added
- Kafka queue: `Queue#push(payload, raw: true)` (and `produce(..., raw: true)`)
  now produces the value with NO Tina4 envelope (the full Job hash) and no
  injected `id`, so a non-Tina4 service consuming the topic receives the exact
  top-level schema it expects (tina4-ruby#264). Kafka-only; the file/rabbitmq/
  mongodb backends refuse `raw: true` by name (the envelope is internal
  bookkeeping that pop/retries/dead-lettering depend on). Default unchanged.

### Fixed
- Kafka queue: the consumer's `auto.offset.reset` was hardcoded to `earliest`,
  so a new consumer group could not opt into `latest`. It now reads
  `TINA4_KAFKA_AUTO_OFFSET_RESET` (then the bare `KAFKA_AUTO_OFFSET_RESET`),
  defaulting to `earliest` so current behaviour is unchanged (tina4-ruby#263).
  rdkafka honours it directly, so `latest` takes real effect on the consume path.
  The dead-letter reader still reads from the earliest offset.

## 3.13.155 - 2026-10-29

Version bump for cross-framework parity. No Ruby framework changes this release —
the 3.13.155 fixes were in tina4-python's scaffolding generator and development
server (generated sync-ORM handlers, the generated test secret, and a serve test
port above 65535). Ruby already handled every one of those cases.

## 3.13.154 - 2026-10-23

### BREAKING
- Realtime (WebRTC): `GET /api/rtc/config` (which mints ephemeral TURN
  credentials) and the `/ws/rtc/{room}` signalling socket now require a valid
  token by default (ADR-0101, tina4-python#252). They were public, with no way
  for an app to close them, so the TURN relay was an open resource. Opt out with
  `TINA4_RTC_REQUIRE_AUTH=false` (or `0`/`no`/`off`) for anonymous calling; any
  other value keeps them secured. If your app relied on the open routes, set
  that env var.

### Fixed
- Frond: a bare reference to a zero-argument callable global (a zero-arity Proc,
  lambda or Method) is now invoked and its return value used for both `{{ g }}`
  output and `{% if g %}` truthiness, matching Node (ADR-0085,
  tina4-documentation#90). `g()` still calls exactly once; a non-callable global
  and a callable that declares parameters are unchanged.
- CSP: the per-response nonce is no longer injected into a `script-src` /
  `style-src` directive that already carries `'unsafe-inline'` (ADR-0100,
  tina4-php#330). A browser ignores `'unsafe-inline'` once a nonce joins the same
  directive, so inline content an app deliberately allowed through `TINA4_CSP`
  was silently blocked from 3.13.143 on. The app's explicit choice now wins; the
  strict default policy is still nonced.

### Changed
- Skills: the maintainer skill gains an off-skill self-audit reflex.

## 3.13.153 - 2026-10-21

### Fixed
- Skills: restore the bundled AI skills that earlier releases dropped —
  tina4-seo and tina4-a11y (#117), and tina4-design's stop-and-wait approval
  gates (#128). No framework code change; this release re-tags the restored
  skills so the install bundle and its CDN fallback mirrors carry them again,
  and the bundle generator now refuses to ship a skill set smaller than the one
  already published.## 3.13.152 - 2026-10-20

### Fixed
- Database: the PostgreSQL adapter recovers after a dropped connection even
  when the first reconnect attempt itself fails, so a query run over a dead
  link no longer wedges once a reconnect failed (#242). Transaction control
  (`BEGIN` / `COMMIT` / `ROLLBACK`) stays raw and surfaces its own failure, and
  the in-transaction flag is cleared even when a commit or rollback raises.
  Reconnect-after-drop is now at parity across Python, PHP and Node.js too
  (#244).
- CLI: `--help` / `-h` on any command prints that command's usage and changes
  nothing. Before, most handlers never looked for it and ran for real:
  `generate model -h` wrote a model named `-h`, `generate auth --help` wrote the
  whole auth scaffold, `lint --help` ran `bundle add rubocop`, `migrate:status
  --help` booted the app. Commands that used OptionParser printed its own banner
  instead; every command now prints the same format. Exception: `serve` /
  `start` keep `-h` as `--host` (`-h 127.0.0.1` still works); `--help` is help
  everywhere. `help --help` prints the full reference.
- CLI: an unknown option is refused with a did-you-mean (`--feilds` →
  `--fields`) instead of being silently dropped, and a value option given no
  value is refused instead of crashing (`serve --port` raised
  `OptionParser::MissingArgument`, `--fields` generated a model with no fields
  and exited 1) or being ignored (`--every`). `--name=value` works as well as
  `--name value`. `test` reads no arguments, so it accepts no options.
- CLI: `generate` refuses a name that starts with `-`.
- CLI: `generate crud <Name> --skip-model` works. `generate model` has always
  suggested it, but no generator had the option; it was silently ignored and
  would now be refused.
- CLI: `ai --all` installs every context file; it crashed with
  `uninitialized constant Tina4::VERSION`. `ai all` works too.
- CLI: the top-level help reads `Usage: tina4ruby <command> [options]`, the
  same wording as the Python, PHP and Node CLIs (it said `COMMAND`).

## 3.13.151 - 2026-10-15

### Security
- Cross-Origin-Opener-Policy joins the default security-header set (`TINA4_COOP`,
  default `same-origin-allow-popups`). It pairs with a COEP header to unlock
  `SharedArrayBuffer` and WASM threads in the browser.
- S3 storage is a zero-dependency SigV4 client (no aws-sdk-s3). It now fails loud on
  a missing credential, retries 429/5xx and dropped connections with capped backoff,
  honours `Retry-After`, and keeps the endpoint path prefix.
- MongoDB keeps bound values out of the parsed SQL text.
- CRUD attributes are de-raw'd, the 302 redirect is guarded, CodeQL core findings
  are cleared, and uploaded files are created owner-only (0600).

### Docs
- The README built-in feature count is corrected (55 -> 140).

## 3.13.150 — 2026-10-11

### Dev admin
- The dashboard AI talks to the `tina4 ai serve` gateway on :11435, not a model
  directly; `/__dev/split` serves the shared split-preview asset; the scaffold
  panel is data-driven from the CLI generators; and the Code Landscape metrics
  bubbles are free to spread (zoom-out + Fit frame the layout, was crammed into
  the viewport). The dashboard metrics scan passes `--no-history` so it stops
  self-reloading. Shipped in the shared SPA bundle.

## 3.13.149 — 2026-10-10

### CRUD
- A CRUD admin page out of the box: `Tina4::Crud.to_crud(request, model: Model)` renders a
  searchable, sortable, paginated admin screen and registers the model's AutoCrud routes (ADR-0094).

### Migrations
- Startup auto-migration holds a cross-process lock, so concurrent boots apply each migration
  exactly once; the SQLite/Firebird lock file now lives in the system temp dir (#277).

### Dev server
- The dev dashboard and toolbar are reachable from a Docker dev box via `TINA4_DEV_ALLOWED_PEERS`;
  a viewer the gate refuses gets no toolbar (#279).
- The database layer accepts the `pgsql://` scheme as an alias of postgres (#280).
- A configurable SMTP timeout is reported as a timeout instead of hanging the request (#278).

## 3.13.148 — 2026-10-05

### Session
- An anonymous request stores no session — a request that never reads or writes session state no longer emits a `Set-Cookie` or persists an empty session record (cross-framework fix, at parity across Python, PHP, Ruby, Node.js).

### AI skills
- `tina4-developer-ruby` skill `updated_for_version` bumped to this release.

## 3.13.147 — 2026-10-05

### Dev MCP tools (fixes #271)
- `database_columns` reads schema metadata so an empty table returns its columns; a missing table returns a clear `table not found` error.
- Tool argument validation returns an actionable `missing/unknown argument` error instead of a raw Ruby error; `api_method` now populates `params` and `return`.
- `route_list` entries include each route's `middleware`.
- A new route file added at runtime surfaces a signal.
- Developer skill corrected: per-language hot-reload reality, and `api_method` shown with argument names.

## 3.13.146 — 2026-10-04

### AI skills
- Every skill now opens with a content list (table of contents) and a degrees-of-freedom legend (what is inviolable, what is a default, what is judgement).
- New `tina4-cli` skill documents every `tina4` command and flag and the scaffolding discipline.
- `tina4-maintainer` gains task checklists (PR review, release, installer signing, parity sweep); `tina4-design` split into focused reference files.
- Skills installer now supports one-level-nested references; `install-skills.ps1` re-signed.

### Framework
- No framework code changes - the version bump carries the skills release across all four frameworks at parity.

## 3.13.145 — 2026-10-03

Two fixes land together. The Api client no longer carries an application-configured header onto a different origin: credentials travel under many names (`X-Api-Key`, a custom bearer header), so on a cross-origin redirect only content-negotiation and transport headers cross, and every configured or per-call header is bound to the origin it was meant for; a same-origin redirect keeps them. And `tina4ruby migrate` now exits 1 when there is no usable database (unreachable or misconfigured), so CI no longer reads a failed migration as success. Both are proven against real dependencies, no mocks. No runtime gems.

## 3.13.144 — 2026-10-02

HEAD responses are locked to exactly one `Content-Length` on the wire, equal to the length the GET would have sent. A HEAD emitting two differing `Content-Length` headers is malformed (RFC 7230 s3.3.2); a strict proxy (nginx) 502s it while lenient clients show 200. Ruby already writes a single, correct `Content-Length` with an empty body; this release LOCKS it with a conformance test that boots the real built-in server and reads the raw socket, because the in-process test reads a response object and cannot see the wire - the layer where tina4-php shipped `Content-Length: 0` on every routed HEAD (fixed in the same release). Also internal: the serve-debug readiness harness is unified on the `Server:`-banner identity guard across all four frameworks, and a carbon-benchmark drift (a `to_paginate` call with arguments, which ADR-0043 forbids) is fixed so `carbon_benchmarks.rb --carbon` runs clean. No runtime behaviour change in ruby. The framework still has no required runtime dependencies.

## 3.13.143 — 2026-10-01

A fresh project's own styling now loads under the strict default Content-Security-Policy. The framework serves `default-src 'self'`, which a browser enforces by refusing every inline `<style>` and `<script>` -- so a new project rendered unstyled with its scripts blocked. The framework now mints one nonce per response, injects it into the `style-src` and `script-src` directives, and stamps it on every inline block it emits, de-inlining the `style=` and `on*=` attributes it used to rely on; a template that needs an inline block stamps `csp_nonce()` on it (ADR-0088, #96). A session's expiry now slides on activity: a read-only request that touched a stored session re-writes the merged record to move the deadline forward, so a request in flight next to a logout no longer loses the wrong state (ADR-0087, #94). Internally, the serve-debug readiness probe is identity-guarded so a foreign server on a reused ephemeral port can no longer be mistaken for the child under test -- a continuous-integration flake fix with no runtime change (#95). The framework still has no required runtime dependencies.

## 3.13.142 — 2026-09-30

A release led by real fixes for anyone on WebSockets, sessions, or the gallery queue, then a round of internal tidying and a new metrics gate that holds the line on complexity. The framework still carries no required runtime dependencies.

### Fixes
- WebSocket now delivers a fragmented message whole. A client that splits a payload across continuation frames (RFC 6455 §5.4) used to have each fragment handed over on its own, so the handler saw pieces instead of the message. The frames are reassembled and delivered once, complete (#87).
- `session.regenerate` mid-request re-emits the session cookie, so a login that rotates the id keeps the browser in step instead of dropping it on the next request. Parity with the same fix in the php framework (tina4-php#253) (#90).
- The gallery queue reads a bounded batch instead of draining without limit, and the NATS backplane keeper stops busy-polling and blocks for work instead. Less wheel-spinning, the same behaviour (#89).
- A flaky serve-debug spec now polls `/__dev` for real readiness and retries a transient boot, so the suite stops tripping over its own startup timing (#91).

### Refactors
- Cyclomatic complexity comes down across the flagged modules, and all six cross-file duplicate blocks in `lib/tina4` are gone, each one characterised first so the behaviour cannot shift (#86, #88).

### Chore
- `TINA4_TEST_NATS_URL` joins the canonical test-env set (ADR-0038), so the NATS URL is named the same way everywhere.
- The nats-pure dependency and its transitive gems were licence-reviewed, unblocking the release-package workflow.
- CI wires the `tina4 metrics --fail-on-regression` ratchet gate with a committed baseline (ADR-0002), so a new complexity offender fails the build instead of drifting in unseen (#92).

## 3.13.141 — 2026-09-29

A hardening release. The sibling php framework shipped committed absolute symlinks that broke `composer install` on Windows, so every framework now refuses a committed symlink up front. Ruby carries no such link today, so this guard is preventive parity: it keeps the door shut before anything can wander in. The framework still carries no required runtime dependencies.

### Security
- A new `scripts/check-no-symlinks.sh` gate refuses any committed symlink (git mode 120000). A committed symlink breaks Windows and Composer extraction and is a supply-chain risk. The gate runs first in the test workflow, and a real RSpec spec proves it by mutation — it stages a symlink in a throwaway git repo, watches the guard go red, then removes it and watches it go green.

## 3.13.140 — 2026-09-28

A housekeeping release that tightens the guards and dedups the SQLite plumbing. The CLAUDE.md doc-drift gate now watches this repo, so a doc that names a Tina4 method the code no longer has fails loudly instead of drifting on quietly. The SQLite path resolver learnt some manners: an escaping relative path is refused, and it creates the parent folders itself at 0775 (ADR-0086). The framework still carries no required runtime dependencies.

### Fixes
- SQLite refuses a relative path that escapes the project and creates its parent directories at 0775, hardening ADR-0086.
- The maintainer skills stale check resolves correctly and warns when an addGlobal closure would go stale (skill bugs 90/91).

### Refactors
- The SQLite `resolve_path` logic moves into one shared `SqlitePathResolver` module, so every caller reads the same path the same way.
- `symbolize_rows` and `symbolize_keys` collapse into one shared module, characterised first so the behaviour cannot shift.

### Docs
- The Web Push skill mirrors sync back to the `.claude` canonical, so the two copies agree.

### CI
- A CLAUDE.md doc-drift gate lands, the tina4-js rtc.md mirror syncs, and the SQLTranslator doc drift is fixed.
- The CLI crud generator locks in single pluralisation, so an `Order` model becomes `orders`, never `orderss`.

## 3.13.139

Outbound requests from the Api client and Web Push are guarded against SSRF: private, loopback and link-local targets are refused unless explicitly allowed (ADR-0084). The development admin surface is hardened -- the health endpoint no longer discloses the framework version outside debug, and development binds loopback by default (ADR-0078). Production refuses to boot with a blank or short HMAC secret so tokens cannot be forged (ADR-0079). Queue reject() dead-letters immediately and size("dead") reports the dead-letter depth (ADR-0022, ADR-0023). Session table first-use is concurrency-safe across every engine. Mail encryption follows the configured TLS/STARTTLS contract (ADR-0071). Log output, driver-install hints and WSDL/mail diagnostics redact credentials and URLs. Publishing is gated behind a protected environment with release actions pinned by commit SHA, and a medium-severity API token-leak path is closed. The framework still has no required runtime dependencies.

## 3.13.138

HTTP clients strip configured-origin Authorization and Cookie credentials from off-origin initial targets across normal, upload, download and streaming paths. Forwarded Host and Proto require a trusted raw transport peer. Every development HTTP method uses the peer, Host and Origin boundary; resolved file paths and database identifiers are confined. Remote non-MCP development routes require the dedicated token while the accepted MCP transport API_KEY fallback remains supported. Development file readers validate and read one descriptor, preserving public in-project symlinks and existing size behavior. Database, MQTT and malformed Redis backplane diagnostics redact connection credentials; raw file responses preserve exact binary bytes.

- Persist generated secrets, dashboard credentials, and RSA private keys with owner-only permissions; refuse symlink, hardlink, and non-regular targets before writing. Preserve the development in-memory secret when persistence fails.

This release is available under MPL-2.0, with separate commercial terms available from Code Infinity. Copyright Code Infinity. Previously published releases retain their original licences.

Security, zero-dependency server and interoperability release, integrating the reviewed changes since 3.13.137.

- Update the development-only Puma dependency to 7.2.1 to fix the reported request-framing advisories. Real HTTP and graceful-shutdown tests cover the opt-in production-server path; the core remains free of runtime dependencies. SMTP and IMAP reject unknown or empty encryption settings before transport construction (ADR-0071).

- Ruby now serves HTTP/1.1 with its built-in stdlib socket server and parses multipart forms itself. Rack, Rackup, WEBrick and Puma are no longer runtime dependencies; applications can opt into Puma. Native SMTP, IMAP, XML and Base64 implementations remove the remaining bundled/default-gem dependencies; SQLite is loaded only when used with an actionable missing-driver error. JSON duplicate keys consistently use the last value, including json 3.
- HTTP headers reject CR/LF/NUL and duplicate Content-Length values using the shared rejection contract. Security headers cover every response and entry point, same-origin requests do not trigger CORS, explicit Content-Type appears once, hash responses are JSON, binary bodies are preserved, and invalid upload limits fall back safely.
- Pooled database operations use exclusive connection leases. Other threads cannot read or commit an open transaction; exhausted pools fail immediately, failed commits retain their lease until rollback, and broken connections are discarded. Raw adapter access remains non-owning; direct I/O uses checkout/checkin.
- ORM, AutoCrud and DocStore enforce declared identifier allow-lists. Mapped model fields read back correctly through queries and relationships. Database writes through fetch/fetch_one execute once, unpaginated, uncached and committed; execute returns produced rows; placeholder parsing preserves SQL literals, identifiers and comments; parameter-free SQL is sent unchanged.
- Frond escapes structured values, hardens escape strategies and sandbox access, and scans template delimiters without polynomial regular expressions. Shared fixtures cover JavaScript and explicit escape strategies.
- API streaming applies a total deadline and closes upstream connections when a reader stops. MongoDB BSON decoding handles replica-set responses, verified against MongoDB 8.
- Development-server banners report the actual bound host and port. Browser opening follows the shared development/CI gate, accepts run!(no_browser:), and stays disabled by default in tests; bare CLI serve resolves its default host correctly.
- Maintainer skills estimate work from measured agent durations and carry the shared ISO control guidance. Contribution/security policies and DCO/CLA checks are included. CI covers real Puma applications, live database contracts, MongoDB 8, and zero-dependency cache transports; fixtures preserve caller service coordinates and installed gem paths.

**Behaviour change, Firebird: a write with RETURNING through `execute` now raises.**
`db.execute("INSERT INTO t (...) VALUES (...) RETURNING id")` on Firebird used to commit the
row and hand back nothing you could read. The `fb` gem never opens a cursor for a singleton
RETURNING result, so the value was lost and the automatic transaction stayed open on the
connection. It now raises `Tina4::Drivers::FirebirdDriver::ReturningNotSupported`, rolls the
statement back (nothing written, nothing left locked) and names the ways out: run the write
without RETURNING and read the row back, use `db.insert(...)`, or write it as
`INSERT ... SELECT ... RETURNING`, which Firebird returns as a real cursor (ADR-0065).

Also in this release, at parity with Python, PHP and Node (tina4-python #133-#139): a write
through `fetch`/`fetch_one` runs once, unpaginated, uncached and committed; `execute` returns
the rows of a statement that produces them; a `?` inside a literal, identifier or comment is
never a placeholder; SQL with no parameters is sent as written; every response and every
entry point carries the security headers; and a same-origin request is never a CORS event.

## 3.13.137

Gemini joins the Ai client as a first-class provider. Set TINA4_AI_PROVIDER=gemini with a
TINA4_AI_KEY and the AI client reaches Google Gemini through its OpenAI-compatible endpoint,
with the same normalised responses, streaming, tool-use, retries and embeddings every other
provider gets and no new dependency. Gemini rides the existing OpenAI wire family, so the
whole provider is a thin alias: the base URL, the endpoint suffix, and the Bearer key.

## 3.13.136

The AI skills learn to build to the user journeys. The tina4-architect skill now maps goals,
user journeys, and system flows with a completeness net before it scaffolds a file (a visible
map marker flags that work while it happens), the developer skills build to those journeys,
and a new tina4-design skill runs the visual-identity chain (brand guidelines plus an
interactive UI guide). Framework fixes: the bundled Swagger UI no longer answers a route miss
with a document that cannot load (#46); and a spec proves the gemspec names no third-party
runtime dependency. Full notes: https://tina4.com/ruby/36-releases

## 3.13.135

Fix release. The dev-admin version check returns no version and a reason when it cannot
reach RubyGems (set TINA4_VERSION_CHECK_URL to override the registry), so the toolbar reports
"could not check" instead of a false "up to date". Web Push pads the VAPID private scalar to
the fixed 32-byte width, so a leading-zero scalar no longer produces a key the app's own
validation rejects; the public point and the ECDH secret were already correct. Full notes:
https://tina4.com/ruby/36-releases

## 3.13.134

Feature 140 Web Push is now available with provider-neutral subscription delivery,
native result envelopes, fail-closed configuration, and the documented runtime
configuration. Developer skills now include the Web Push API and configuration
reference for all supported language stacks.

## 3.13.133

Maintainability pass, no behavior changes. Swagger.generate decomposed into cohesive
helpers (Python 64->6, PHP 83->6, Node 52->2 cyclomatic; Ruby already lean) with the
OpenAPI document byte-for-byte identical. Ruby dev-admin handle_request split from a
138-branch dispatcher into per-concern methods (CC 138->11); routes, responses, and
the localhost/auth gate unchanged. Full notes: https://tina4.com/python/36-releases

## 3.13.132

ORM reads return a ModelCollection carrying the query total (ADR-0064): where,
select, find (filter form), all, and with_trashed hand back the page of models AND
the total for the filter, so you paginate without a second query. get_total_records()
/ to_paginate() (Python, Ruby); getTotalRecords() / toPaginate() (PHP, Node). The
total reuses the count the query already ran - zero extra queries. Python's
where(..., with_count=True) tuple is removed; PHP's return type changes from a bare
array to an array-compatible ModelCollection object (toArray() escape hatch). Also:
the dev server binds dual-stack loopback so localhost works on Windows; the dev-admin
agent chat surface is removed and the dashboard no longer self-reloads; Firebird DDL
no longer reads a row count and Firebird adapters close cleanly on GC (Python); the
Valkey session handler subclasses Redis and shared fetch/execute/Frond loops are
hoisted (behaviour unchanged). Full notes: https://tina4.com/python/36-releases

## 3.13.131

AI skills for a global team: plain English, short replies, effort matched to the
task, ask-before-guess, and a grounding fallback for tools without the coder server.

## 3.13.130

AI skills discipline pass: objective on ideas (disagree when a design is weak),
claim only what was verified, and chat instead of narrate.

## 3.13.129

tina4 generate model stops silently pluralising a reserved-word table. It prints a
note and offers --table-name, so a downstream route or query does not fail with no
clue the table was renamed.

## 3.13.128

tina4 lint: one command runs the project linter (ruff, phpcs, rubocop, or eslint),
installs it as a dev dependency on demand, and falls back to a zero-dependency syntax
baseline with --no-install.

## 3.13.127

A bare TRUE or FALSE now reaches SQL Server and Firebird as 1/0 in every framework.
Node, PHP and Ruby had skipped the boolean translation on SQL Server, and Ruby on
Firebird too.

## 3.13.126

The fake-data seeder reads the column name: a products.name column fills with product
names, not person names.

## 3.13.125

Scaffolded migrations apply on every engine. tina4 generate migration wrote
SQLite-only DDL (TEXT, REAL, CREATE TABLE IF NOT EXISTS); the generators now emit
engine-correct types so a migration runs on Firebird and the rest.

## 3.13.124

The database session backend works on Firebird in all four frameworks, with a
session-engine test in each so the gap cannot reopen.

## 3.13.123

tina4 generate queue <topic> returns the generate_v1_1 envelope: edit_hints[] naming
the handler line to fill and next[] naming what to run after.

## 3.13.122

The default Content-Security-Policy (default-src 'self') no longer fails silently:
when an app relies on something the policy blocks, the framework surfaces it instead
of leaving a blank page.

## 3.13.121

Every migration surface speaks the ADR-0063 generate_v1_1 envelope - the CLI
migrate:create, the MCP migration_create, and the rest, not just tina4 generate
migration. Adds a pre-tag release guard.

## 3.13.120

Scaffolding envelope v1.1 (ADR-0063): every tina4 generate verb reports what to edit
next and what to do after, not just where files went. Introduces the tina4-architect
skill.

## 3.13.119

Skill repair by @MichaelC8E (#44, merged as c1b8c43d5) plus a
small CLAUDE.md footer bump that the 3.13.118 release worker missed.

### Skill file repairs (#44)

Three defects fixed across the three skill trees this repo carries
(`.claude/skills/`, `.agents/skills/`, `.cursor/skills/`):

- The Codex and Cursor copies of `tina4-maintainer` were UTF-8-with-BOM
  with both em dashes replaced by the cp1252 round-trip
  `c3 a2 e2 82 ac e2 80 9d`. Corruption sat inside the `description`
  frontmatter (the text that decides when a skill triggers), and the
  BOM sat in front of the opening `---` (which some frontmatter
  parsers reject outright). All eight tracked copies across the
  language ports were byte-identical, so every diff-based check
  reported them clean.
- Two shared files had gone stale against canonical in tina4-python.
- The Codex and Cursor copies of `tina4-developer-ruby` were around
  60 lines behind `.claude`, and shipped none of the seven
  `references/` files their own SKILL.md cites.

Parity: tina4-python 3.13.119 and tina4-nodejs 3.13.119 are
version-parity bumps. tina4-php 3.13.119 ships @MichaelC8E's
skill-repair PR (tina4-php#205), @cwvermaak-codeinfinity's Messenger
fix (tina4-php#204), and my ImportHelper autoload non-throw fix.

## 3.13.118

Version-parity bump. No framework code changes in Ruby for this
release; the version aligns with tina4-python 3.13.118 which
carries an urgent regression fix (@MichaelC8E's #124 fixed a
3.13.117 pre-import defect in `_import_helper.py`).

In flight for 3.13.119:

- @MichaelC8E's #44 - skill repairs across three skill trees:
  Codex and Cursor copies of `tina4-maintainer` had UTF-8-with-BOM
  + cp1252 mojibake in the `description` frontmatter (byte-identical
  across copies, invisible to diff-based checks). Codex and Cursor
  copies of `tina4-developer-ruby` were around 60 lines behind
  `.claude`, missing seven `references/` files. Two shared files
  had gone stale against canonical in tina4-python.

Approved and queued in the tina4stack Actions runner backlog. Ships
in 3.13.119 the moment CI clears.

## 3.13.117

Agent-experience release. Two paired features (import-hint fallback +
generate-resolution transparency) attack the same defect class: the
framework silently transforming input, then failing downstream with a
message that never names the transformation. See ADR-0062.

### Import-hint fallback (Tina4::Routr -> Tina4::Router)

- New `lib/tina4/import_helper.rb`: two hooks in Ruby's namespace.
  `Tina4.const_missing(name)` catches `Tina4::<Anything>` lookups
  that Ruby could not resolve, walks `Tina4.constants` recursively
  with `DidYouMean::SpellChecker` for the close match, raises
  `NameError` with the suggestion. A `Kernel#require` wrap catches
  `LoadError` for paths prefixed `tina4/`, walks `lib/tina4/*.rb`
  for close matches, re-raises with the suggestion.
- Bounded to the `Tina4::*` and `tina4/*` surfaces. Everything else
  passes through untouched.
- Installed from `lib/tina4.rb` at the end of the require chain.
  Idempotent.
- 8 real-subprocess spec examples cover positive-happy, negative-hint
  (const + require), negative-no-match, masking-gate, and a live
  mutation-gate example that stashes/restores the helper to prove
  the hint text is genuinely dependent on the finder.

### Generate-command resolution transparency

- `tina4ruby generate model|route|migration|middleware --json` emits
  a versioned envelope on stdout, matching the `generate_v1`
  contract advertised in `commands --json`.
- `--dry-run` computes resolution WITHOUT writing files. Composable
  with `--json`.
- Bare invocation prints a human-readable resolution block to stderr
  naming every transformation, path and warning; files are written
  as before.
- Introduced `SQL_RESERVED_TABLE_NAMES` in `lib/tina4/cli.rb` mirroring
  the Python master. `generate model Order` now surfaces the
  "auto-pluralized" transformation and names the `--table X --quote`
  override flag (parsed; the quoted-identifier ORM mode it opts into
  is tracked at tina4-python#123 for a follow-up).
- `commands --json` gains `"resolution_contract" => {"version" => "1",
  "envelope" => "generate_v1"}`.
- 6 real-subprocess spec examples covering json+dry_run,
  reserved-word transformation, bare stderr, reserved-name stderr,
  manifest advertisement.

Side-fixes surfaced by the new reserved-word policy:

- `generate crud/form/view` had a pre-existing `"#{table}s"` bug
  that only appeared once reserved-word tables started pluralising
  (Order -> orders -> orderss). Introduced `to_route_name` that
  always pluralises from the class-name snake. `Category` was
  ALREADY producing `categorys` (wrong); now correctly `categories`.
- Detail-view path collision (`#{table}.twig` collided with the
  list view for reserved-word classes; both `orders.twig`). Fixed
  by keying detail on `to_snake_case(name)`.

Parity: tina4-python, tina4-php, tina4-nodejs ship the same two
features in 3.13.117 through their language-native mechanisms.

## 3.13.116

Cooperative service-runner shutdown + version-contract test hardening.
Parity with tina4-python #118, tina4-nodejs #58, and the tina4-php
port landing in this same release.

### ServiceRunner.stop calls the registered Tina4::Service instance

Before: `Tina4::ServiceRunner.stop(name)` only flipped `ctx.running =
false` on the ServiceContext and joined the worker thread; a
class-based Tina4::Service subclass whose #run looped on
`until should_stop?` never exited cooperatively because @running
(the ivar should_stop? reads) was untouched — the thread was killed
by thread.join(5) timeout, leaving the run loop still spinning.

Fix: BEFORE thread.join(5), iterate the target names and for each
@registry entry that carries an :instance responding to #stop,
call entry[:instance].stop cooperatively. Wrapped so a misbehaving
user-override cannot strand siblings. ctx.running-based
block-handler daemons keep working (fix is additive).

The docstring on register_service (service_runner.rb:53-55) has
claimed this exact wiring since v3 arrived — the code was missing.

Regression: `spec/service_runner_stop_class_instance_spec.rb` — real
Tina4::Service subclass, real register_service, real
ServiceRunner.stop; asserts the instance's should_stop? flips. Gate
proven by mutation (positive example fails without the fix).

### Version-contract test hardening

- `spec/version_contract_spec.rb`:
  `VersionContractProbe.parse_cli_manifest(stdout, context)` locates
  the first `{` in the child's stdout before JSON.parse, and raises
  RuntimeError with a 400-char stdout slice on parse failure.
  `cli_run` subprocess env now sets `RUBYOPT=-W0` so a child ruby
  warning cannot leak onto stdout via any misconfigured require path.
- Both callsites (`spec/version_contract_spec.rb`,
  `spec/commands_manifest_spec.rb`) routed through the resilient
  parser.
- Two named regression examples: positive (polluted stdout still
  parses) + negative (no-JSON stdout raises with context).

Parity: sibling Python / PHP / Node fixes landing alongside.

## 3.13.115

Parity version bump. No framework code changes in Ruby for this
release — Ruby already carried the 3.13.114 tool-loop and typed-
streaming features. The bundled `tina4-developer-ruby` skill gains
a "Project layout" section that codifies the full-stack paradigm
(never pollute the root with source; split into `backend/` and
`frontend/` with per-side `plan/` folders; ask the backend framework
before scaffolding). See tina4-ruby#43.

Companion release: tina4-nodejs 3.13.115 fixes issue #56 (bundler-
renamed handler args mapped to the wrong object; every POST body
read as empty under a bundler); Node-only fix, no Ruby impact.

## 3.13.114

Feature: the tool loop closes — `Tina4::Ai.chat` accepts `tools:` and
`tool_choice:`, and validates tool-result turns in either OpenAI or Anthropic
form (ADR-0061).

### Send-side additions

- `Tina4::Ai.chat(messages, tools: [...])` translates the neutral tool shape
  (`{name:, description:, parameters: <JSON-Schema Hash>}`) into each
  provider's outbound body: OpenAI/local as
  `[{type: "function", function: {name, description, parameters}}]`;
  Anthropic as `[{name, description, input_schema}]` (`parameters` renamed).
  Missing `tools:` omits the field entirely.
- `Tina4::Ai.chat(..., tool_choice: ...)` accepts `'auto'`, `'none'`,
  `'required'`, or `{name: 'x'}` (String or Symbol; String or Symbol keys on
  the Hash). Translation per ADR-0061: `'auto'` → OpenAI `"auto"` / Anthropic
  `{type: "auto"}`; `'none'` → OpenAI `"none"` / Anthropic OMITS `tools`;
  `'required'` → OpenAI `"required"` / Anthropic `{type: "any"}`;
  `{name: 'x'}` → OpenAI `{type: "function", function: {name: "x"}}` /
  Anthropic `{type: "tool", name: "x"}`.
- `validate_messages` accepts the two tool-result forms: OpenAI
  `{role: "tool", tool_call_id:, content:}` and Anthropic
  `{role: "user", content: [{type: "tool_result", tool_use_id:, content:}]}`.
  Malformed shapes raise `Tina4::AiConfigError` before any bytes hit the
  wire.
- The client normalises whichever form the caller sent to whichever form the
  configured provider expects, so an agent loop written against `Ai.chat` is
  provider-neutral. An assistant message with `tool_calls:` and `nil` content
  now validates too (the OpenAI wire form for a model's tool invocation).

### Tests

`spec/ai_client_contract_spec.rb` grows by 13 fixture-mapped cases across four
groups: `ai-tools-openai-body-shape`, `ai-tools-anthropic-body-shape`,
`ai-tools-parameters-passthrough-jsonschema`, `ai-tool-choice-auto`,
`ai-tool-choice-none`, `ai-tool-choice-required`, `ai-tool-choice-named`,
`ai-tool-result-openai-form-passthrough`,
`ai-tool-result-anthropic-form-passthrough`,
`ai-tool-result-openai-to-anthropic-translation`,
`ai-tool-result-anthropic-to-openai-translation`,
`ai-agent-loop-openai-round-trip`, `ai-agent-loop-anthropic-round-trip`. The
inline `AiContractServer` gains `/tool-echo-openai`, `/tool-echo-anthropic`,
`/agent-openai`, and `/agent-anthropic` endpoints so the full loop is proven
against real sockets, no mocks.

## 3.13.113

Feature: streaming and multimodal AI, plus reusable `Api.stream` primitives
(ADR-0060).

### Api.stream primitives

- `Tina4::API#stream_bytes(path, ...)` streams the response body as raw
  chunks in transport order. Pass a block or take an Enumerator.
- `Tina4::API#stream_lines(path, ...)` yields one UTF-8 String per LF- or
  CRLF-terminated line; a trailing line without a newline is yielded on EOF;
  multibyte sequences that split across chunks are buffered.
- `Tina4::API#stream_sse(path, ...)` frames SSE events into
  `{data:, event:, id:, retry:}` Hashes; blank line separates events;
  `:` comment lines are dropped; multi-line `data:` fields are joined with
  `\n`; the OpenAI `[DONE]` sentinel is delivered as the last event and the
  iterator ends. Each primitive is layered on the one below it.
- `Tina4::APIStreamError` (with `#status`) is raised when a stream opens
  with a non-2xx HTTP status (pre-stream error, no bytes yielded).

### Ai.chat streaming: typed events (breaking)

- `Tina4::Ai.chat(messages, stream: true)` now yields typed event Hashes:
  `{ type: :text_delta, text: ... }`, `{ type: :tool_call, id:, name:, args: }`,
  `{ type: :done, finish_reason:, usage: nil }`, or
  `{ type: :error, message:, code: nil }`. Text deltas fire per chunk;
  OpenAI `tool_calls` fragments and Anthropic `input_json_delta` fragments
  are aggregated and emitted as a single `tool_call` event; `done` fires
  exactly once on the terminal wire signal; `error` replaces `done` on a
  mid-stream failure. Malformed tool-call arguments JSON raises
  `Tina4::AiParseError`.
- The stream path is implemented on top of `Tina4::API#stream_sse`; there is
  one SSE reader for the framework, shared between `Api` and `Ai`.
- Migration for 3.13.101–3.13.112 callers: `for chunk in stream` becomes
  `for event in stream; event[:text] if event[:type] == :text_delta; end`.
  No shim (feedback_no_aliases, feedback_breaking_changes).

### Ai.chat multimodal content

- `message[:content]` accepts a String OR an Array of parts:
  `{ type: "text", text: String }` and
  `{ type: "image", source: "data:<mime>;base64,<payload>" }` or
  `{ type: "image", source: "https://..." }` (also with symbol keys).
- Parts are translated per provider before the request is sent:
  OpenAI / local get `{ type: "image_url", image_url: { url } }`;
  Anthropic gets `{ type: "image", source: { type: "base64", media_type, data } }`
  for data URIs or `{ type: "image", source: { type: "url", url } }` for
  https URLs.
- Malformed parts (missing `text` or `source`, unknown `type`, non-string
  values, a `data:` URI without `;base64,`, a plain `http:` URL) raise
  `Tina4::AiConfigError` before any request is sent.

### Tests

- New `spec/api_stream_contract_spec.rb` with a real local TCP fixture
  server exercising chunked transport, LF/CRLF line splitting, trailing
  lines, multibyte-across-chunk-boundary buffering, and every SSE framing
  case (single/multi-line/named/comment/blank/[DONE]/retry). Verifies the
  request body reaches the server and that a transport drop raises.
- Extended `spec/ai_client_contract_spec.rb` with `/stream-openai-tools`,
  `/stream-anthropic-tools`, `/stream-midstream-drop`, and
  `/multimodal-echo` cases proving typed events, tool-call aggregation on
  both providers, one-and-only-one `done`, mid-stream error semantics,
  no-retry-after-first-event, and the OpenAI/Anthropic body shapes for
  multimodal parts.

## 3.13.107

Feature: RBAC role and permission guards (parity across all four frameworks).
`role(...)` / `can(...)` route guards read the cryptographically-verified JWT
`roles` / `permissions` claims — OR within a guard, AND by stacking guards, with
granted-side wildcards (`posts.*`, `*`) and a legacy singular `role` claim coerced
to a list. A guarded route implies auth: no or invalid token → 401, authenticated
but unauthorised → 403; the handler never runs on a miss. Feature 138 / ADR-0058.

## 3.13.105

Bug release. Route inspection stops touching the app; Firebird's migration
ledger tolerates whatever case the driver hands back; PHP loses a colon-in-
filename that broke Windows checkouts.

### Route inspection scans, never boots

- `tina4 routes` now walks canonical route files and never executes the
  application entrypoint or starts the server. Feature 115 / ADR-0058.
- Fixes the case where `tina4 routes --override` would boot the app on the
  same port and kill whatever process was already holding it (tina4-python
  issue #104).

### Firebird migration ledger is case-agnostic

- `tina4_migration` reads and writes work regardless of the case the
  Firebird driver returns for the `migration_name` column.
- Uses the atomic sequence table pattern already in place for other engines.

### Queue and ORM audit bugs closed

- **`Model.clear_cache()` cascades to `db.cache_clear()`.** Under both
  `TINA4_AUTO_CACHING=true` and `TINA4_DB_CACHE=true`, a manual `clear_cache()`
  used to leave the DB-layer cache holding stale rows (PY-06-22).
- **`Queue.retry()` revives every dead letter.** The no-arg form used a
  generator inside `any(...)` and short-circuited after the first success.
  Now materialised so all N dead letters revive (PY-12-04).
- **`Job.retry()` unlinks the dead-letter file.** Iterating `dead_letters()`
  and calling `.retry()` on each used to leave the failed directory carrying
  every revived job, so the next `dead_letters()` call re-reported them
  (PY-12-05).
- **MongoDB `retry_job(id)` searches the dead-letter namespace by data.id,
  deletes the DL doc, and upserts the original back to pending.** The old
  filter `{_id, self._topic, "failed"}` could never match a dead letter.
- **MongoDB `purge(status)` returns `deleted_count`, honours every status, and
  routes dead/failed/dead_letter aliases to the `.dead_letter` namespace.**
  Previously returned None and only handled `pending` — via `clear()`, which
  nuked every doc under the topic regardless of status.

### Test-harness fixes

- **SIGTERM port probe checks both interfaces.** The graceful-shutdown test
  probed only `0.0.0.0`; on macOS with the framework's default `127.0.0.1`
  listener holding the port, that bind succeeded and the pre-assertion
  concluded the port was free. Now probes both interfaces.
- **MySQL connect-timeout assertion parses the reported elapsed via regex**
  and checks it against the configured bound instead of the outer clock;
  mysql-connector's post-abort cleanup adds ~0.7s that the two stopwatches
  legitimately disagreed on.
- **AI installer tests sandbox `HOME` per-test.** `install_context()` writes
  the global skills bundle to `Path.home()/.claude/skills` by design; in the
  test suite that raced other tests and hit stale root-owned files from prior
  sudo runs. `monkeypatch.setenv("HOME", ...)` redirects the global install
  to a throwaway dir.

### Developer skills — announce and 💩

- **Announce before you act.** All four framework developer skills now
  instruct: say what you are about to do in one line before doing it —
  Plan / Next / Done. Never write more than two files between announcements.
  Never run a schema migration, install a dependency, or edit the boot file
  without a preceding "About to:" line.
- **💩 stale-skill detection.** All four framework developer skills gained
  `updated_for_version: 3.13.105` in the frontmatter and a self-check that
  compares this to the latest published skill version at
  `https://tina4.com/skills/<name>/version` (never against the project's
  framework version — the framework version is the developer's call). If a
  newer skill is available, 💩 rides beside 🤖 on every reply plus a one-time
  update instruction.

### Doc parity

- `Queue.size()`, `Queue.failed()` and `Queue.dead_letters()` gained matching
  in-source docstrings across Python, PHP, Ruby and Node: `size("failed")` /
  `size("dead")` / `size("dead_letter")` are aliases for the dead-letter
  count (== length of `dead_letters()`); `failed()` lists retryable-but-
  attempted jobs, counted under `size("pending")`, NOT `size("failed")`.

## 3.13.103

### Metrics reports what it can prove

- Require signed Tina4 client 3.8.76 for the native metrics handoff.
- Expose `has_referencing_test` as a source-reference signal. It does not claim
  that a test ran or that coverage exists.
- Fail when the native client is stale instead of falling back to a second
  framework-owned analyser.

### Frond stays stable and gets smaller

- Split expression parsing and evaluation into focused internal steps.
- Preserve public APIs and the shared 84-case expression corpus across all four
  languages.

### One client starts every project

- Lead framework skills with `tina4 init` and `tina4 serve`.
- Keep scaffolding guidance visible and separate runtime dependencies from
  language extensions.

### Release integrity

- Align source, runtime, package, lockfile, and AI-facing guide versions.
- Reject a release tag that does not match the source package version before
  any registry publish begins.

+## 3.13.101

### Breaking: metrics has one owner

- Remove the framework `metrics` command and local quick census. Use the native `tina4 metrics` CLI.
- Keep dev-admin metrics as a thin `/metrics/full` and `/metrics/file` JSON handoff to that CLI.

### App-facing AI client

- Add zero-dependency `Tina4::Ai.chat`, `Tina4::Ai.complete`, and `Tina4::Ai.embed`.
- Support local/OpenAI-compatible, OpenAI, and Anthropic chat providers.
- Normalize chat responses, stream ordered deltas, and preserve embedding cardinality.
- Fail closed on missing hosted-provider keys, verify TLS, redact sensitive failures, and
  distinguish bounded connection and total-request timeouts.
- Retry only transient connection, HTTP 429, and HTTP 5xx failures, never a partial stream.

## 3.13.100

### Breaking: Frond instance extensions stay local

Calling `add_filter`, `add_global`, or `add_test` on a Frond instance now changes
that renderer only. Register on `Frond` itself when every later instance must
inherit the extension.

- Reject a second `{% extends %}` tag instead of replacing the first parent without warning.
- Resolve multi-level inheritance without recursing through the same child template.
- Preserve nested root blocks through a depth-aware final substitution pass.
- Bound template, fragment, and expression caches, with TTL sweeps for stale entries.
- Retry transient AI skill-download failures.
- Activate the tina4-js skill for `tina4js` and `Tina4 JS` spellings as well as `tina4-js`.
- Keep `Tina4::VERSION` and both AI-facing guide markers on one version.

## 3.13.99

### Breaking: `request.params` is route-params-only, and `path_params` is renamed `params`

Ruby had the worst version of the param-pollution bug: `params` used to merge the query
string, the parsed body, AND the route params, so `request.params["id"]` could silently
return a client-supplied value that shadowed the real route parameter. Client input now
lives only in `request.query` and `request.body`. **The route-param accessor itself is
renamed: `path_params` becomes `params`, with no alias.** A malformed JSON body used to parse
to `{}`; it now returns the raw string it failed to parse. An empty body used to parse to
`{}`; it now returns `nil`. `header()` lookup is case-fold only now (it no longer also
converts `_` to `-`).

**Migration.** Rename every `path_params` call site to `params`. Replace any `params[...]`
read of a client-supplied value with `query[...]` or `body[...]`.

### Breaking: security headers, CSRF, and the dev server default on

`Content-Security-Policy: default-src 'self'` and the other security headers now emit by
default (relax with `TINA4_CSP`; HSTS on HTTPS via `TINA4_HSTS`). The CSRF `403` body is
unified to `{error, code, message, status}`, where Ruby used to send
`{error: "CSRF_INVALID"}`. `TINA4_CSRF=true` now actually attaches the CSRF middleware, and a
blank `TINA4_SECRET` fails closed instead of minting a forgeable public-default token. The
dev server binds `127.0.0.1` by default (`TINA4_HOST=0.0.0.0` to expose it), refuses a
cross-origin `/__dev` mutation, and never serves `.env` through the file endpoints. Static
asset serving drops the `src/assets`/`assets` search directories and now honours
`TINA4_PUBLIC_DIR`. A reflected XSS in the `403` error page is closed
(`CGI.escapeHTML`-escaped now).

**Migration.** Move assets under the configured public directory. Set `TINA4_CSP` if you
depend on inline scripts or a third-party CDN.

### Breaking: Mongo, MSSQL, and file-upload footguns closed

An unparseable/unsupported MongoDB WHERE now raises instead of silently matching every
document (a DELETE/UPDATE with no WHERE is rejected); `truncate()` on Mongo now actually
empties the collection. The MSSQL adapter now raises on a genuinely unbindable parameter type
instead of silently stringifying it (was preventing an injection/corruption risk). A repeated
multipart file field now yields a list instead of silently dropping every upload but the
last; an over-limit upload now answers `413` mid-stream instead of after buffering the whole
body. Frond `{% include %}`/`{% extends %}`/`{% import %}` now raise on a path that escapes
the templates directory.

**Migration.** Add an explicit WHERE to any Mongo query relying on the old match-all
fallback, or call `truncate()`. Handle `request.files[x]` as a list when multiple files can
share a field name.

### Breaking: ORM write-path and AutoCrud parity fixes

`decimal_field` now emits a real `DECIMAL(p,s)` column instead of `REAL`, dropping precision
and scale. A foreign-key auto `related_name` is now smart-pluralized (`Category` ->
`categories`, not `categorys`). `validate()` on save now enforces length/type/format, where it
used to check only for `null` -- a model that previously saved an over-length or
wrong-format value now returns `false` from `save()` and writes nothing. `create_table()`
injects the configured `soft_delete_field` automatically. `load()`'s signature changes to
`load(filter, params, include)`, from `load(arg, params)` with no `include`, and it now
JSON-coerces json columns. AutoCrud returns `422` (was `500`) on an invalid create/update, and
never accepts `is_deleted` or a client-supplied primary key in the write body. `seed_table`'s
`seed:` keyword is dropped, `FakeData#boolean` returns a native `true`/`false` (was `0`/`1`),
and `seed_orm`'s idempotency skip is opt-in now via `idempotent:` (was unconditional -- it
silently returned `seeded: 0` when the table already held enough rows).

**Migration.** Update any accessor using the misspelled `categorys` name. Pass the RNG seed to
your own `FakeData` instance instead of `seed_table(seed: ...)`. Update any `load()` call
using the old positional shape.

### Breaking: response, database-adapter, and dev-tooling fixes

Responses gzip-compress when eligible; a cacheable 200 gets a strong ETag, and the
static-file ETag format is unified to `W/"<size>-<mtime>"` across all four frameworks. Error
pages can emit JSON now, not only HTML: `403`/`404`/`500` all negotiate `Accept`, and `404`
carries a `request_id`. An undecorated route emits only `200` in the OpenAPI spec;
`description` is omitted when unset instead of `description:""`. A route group's prefix join
is normalized to match PHP. `tina4ruby serve` now honours `TINA4_PORT`, where it used to read
only the bare `PORT` variable. `serverInfo.version` over MCP now reports the real framework
version instead of `1.0.0`. The inline `@tests` descriptor builders are renamed
`Tina4::Testing.assert_*` -> `expect_*`. `DatabaseAdapter::CONTRACT` was fictional (it named
methods no driver implemented, and omitted `execute_many`/`fetch_one`); `get_database_type`
existed on none of the seven drivers and is added to all of them. A legacy bracket-wrapped
log-level spelling that duplicated the variable name inside the brackets is rejected now; use
the plain level name (for example `TINA4_LOG_LEVEL=ALL`).

**Migration.** Rename any `assert_*` descriptor call to `expect_*`. Reconcile `TINA4_PORT` vs
bare `PORT` if your app set both. Expect every cache to revalidate once after upgrade, since
the static-file ETag format changed.

### Breaking: Messenger `inbox()` / `read()` item shapes (3.13.96 parity)

The IMAP read path is aligned to the settled cross-framework shape (Python is the
reference). Measured against live GreenMail.

**`inbox()` item is EXACTLY `{uid, subject, from, to, date, snippet, seen}`.**
- `from` and `to` are header STRINGS (`"Name <email>"`), not arrays of
  `{name, email}`.
- the `read` key is renamed `seen` (Boolean).
- `date` is ISO-8601.
- `flags` and `size` are dropped.
- a new `snippet` field carries decoded, transfer-decoded, tag-stripped plain
  text, truncated to 200 chars (no more raw base64 / no more absent field).

**`read()` item uses `body_text` / `body_html`** (renamed from `body` / `html`),
returns `from`/`to`/`cc` as STRINGS, an `attachments` array of
`{filename, content_type, size}`, and a `headers` Hash (Message-ID lives there).
The old `flags` / `read` / `raw` / `message_id` top-level keys are dropped
(`headers["Message-ID"]` replaces `message_id`).

**`inbox` and `read` are callable POSITIONALLY** — `inbox("INBOX", 10, 0)`,
`read(uid, "INBOX")` — as well as by keyword (both forms work).

**New methods:** `mark_unread`, `send_template` (renders a Frond template string
to HTML and sends), and `delete` (flags `\Deleted` + expunge; fails loud like the
other reads).

**`TINA4_MAIL_IMAP_USERNAME` / `_PASSWORD` are honoured**, falling back to
`TINA4_MAIL_USERNAME` / `_PASSWORD`. Ruby authenticated IMAP to the SMTP account,
so an app whose reading mailbox differed from its SMTP relay account read the
wrong mailbox. There are matching `imap_username:` / `imap_password:` constructor
args (explicit beats env, ADR-0041).

**Migration.** Code reading `item[:from].first[:email]` becomes
`item[:from]` (a string); `item[:read]` becomes `item[:seen]`; `msg[:body]` /
`msg[:html]` become `msg[:body_text]` / `msg[:body_html]`; `msg[:message_id]`
becomes `msg[:headers]["Message-ID"]`.

### Breaking: Swagger defaults, response codes, and operationId (3.13.96 parity)

Four measured cross-framework divergences in the OpenAPI generator, settled to
match the Python/PHP reference.

**`info.version` defaults to `1.0.0`, `info.description` to `""`.** Ruby defaulted
`info.version` to the FRAMEWORK version (`Tina4::VERSION`), so an undocumented app
claimed API `v3.13.x`. `info.version` is the APPLICATION's API version; it now
defaults to `1.0.0`. `info.description` defaults to empty instead of the canned
"Auto-generated API documentation". `TINA4_SWAGGER_VERSION` /
`TINA4_SWAGGER_DESCRIPTION` still override.

**An undecorated route emits only `200`; `401` appears only on a secured route.**
Ruby stamped `200/400/401/404/500` on EVERY operation, including a public GET,
advertising status codes nothing in the framework produces. Now an undecorated
route carries only `200`, and a route documented as secured also carries `401`.

**`operationId` preserves the path's underscores.** `/__health` and `/health`
both collapsed to `get_health` and then one got a `_2` suffix by registration
order. They now produce distinct `get___health` / `get_health` — an
operationId is a generated client's method name and must be stable and unique.

**AutoCrud emits `components.schemas`.** Generated write routes referenced a bare
`{"type":"object"}` request body. They now `$ref` a `components.schemas` entry
keyed by the model CLASS name, with a `required` array derived from column
nullability.

**Migration.** A generated client that hard-coded the app version from
`info.version`, or generated error handlers from the phantom `400/404/500`
responses, or a method name from the collapsed `get_health`, will regenerate to
the corrected shape. No runtime behaviour of a Tina4 server changes.

### Breaking: Messenger `uid` is a String, and `inbox()` pages newest first

Two cross-framework divergences, both MEASURED 2026-08-06 against live GreenMail
with all four frameworks asked the same question about the same mailbox.

    uid type    python str     php string   node string   ruby Integer
    page order  python P3,P2   php P3,P2    node P3,P2    ruby P2,P3

Ruby was the outlier on both.

**`uid` is now a String.** The documented contract says String in all four, so a
caller comparing `uid == "3"` got false in Ruby alone. `read()` / `mark_read()` /
`delete()` still accept a String or an Integer, so passing an id back in is
unchanged.

**`inbox()` and `search()` now page newest first.** `uid_search` was already
reversed and the page sliced correctly, but `uid_fetch` returns rows in SERVER
(ascending) order however the uids were asked for, silently re-sorting the page.
So `inbox(limit: 1)` returned the OLDEST message in Ruby and the NEWEST in the
other three - the most common inbox call there is.

**Migration.** Code doing `uid == 3` or `uid.to_i` keeps working; code relying on
`uid.is_a?(Integer)` does not. Code that took `inbox(limit: n).first` as the
oldest message in that page now gets the newest, which is what the other three
frameworks always returned.


This file is deliberately NOT a copy of those notes. Duplicating them is exactly how a
changelog rots into claiming a version that was never cut, so this file records only
UNRELEASED work. When a version ships, its notes go to the release notes above.

### Breaking (the queue store moved to the canonical cross-framework layout)

**Breaking: the file-backed queue's default store moved from
`<cwd>/.queue/<topic>/<id>.json` to
`<TINA4_QUEUE_PATH|data/queue>/<topic>/<id>.queue-data`. The DIRECTORY and the
FILE EXTENSION both changed.** No job is lost - see the migration note below.

Ruby was the odd one out. Python, PHP and Node all store jobs at
`<TINA4_QUEUE_PATH|data/queue>/<topic>/*.queue-data`. Ruby wrote
`<cwd>/.queue/<topic>/<id>.json` and read `TINA4_QUEUE_PATH` **nowhere**, so the
variable `.env.example` has documented all along ("Queue storage path (file
backend)") did nothing whatsoever: an operator who pointed the store at a
mounted volume kept writing to the container's ephemeral filesystem and lost
every queued job on restart, with no error and no warning.

The store's layout - root, topic segment, job extension, dead-letter directory -
is now defined once on `Tina4::Queue` (`base_path`, `topic_dirname`,
`topic_path`, `job_files`, `job_file`, `JOB_EXTENSION`,
`DEAD_LETTER_DIRNAME`) and is the single answer both the backend and the
dev-admin queue panel ask. The topic is sanitised to one path segment there,
in the one place that resolves it, because the panel takes its topic straight
off a query string.

**MIGRATION NOTE.** Nothing is required of you, and no job is stranded.

- The first time the file backend resolves its own store, it **moves** every
  `*.json` under `<cwd>/.queue/` into the new store, renaming to
  `*.queue-data` and preserving the `<topic>/`, `<topic>/reserved/` and
  `dead_letter/` structure. It logs `Queue: moved N job(s) ...` at INFO.
- It is a MOVE, never a copy, so a job cannot be delivered twice; it never
  overwrites a file already at the destination, so concurrent processes cannot
  clobber each other; and emptied legacy directories are removed, so the check
  costs one `Dir.exist?` afterwards.
- **If you had `TINA4_QUEUE_PATH` set:** it previously did nothing in Ruby, so
  your jobs are in `<cwd>/.queue` too. They move into the path you configured,
  which now works as it does in the other three frameworks.
- **If you did not:** your jobs move to `<cwd>/data/queue`.
- **If you construct `LiteBackend.new(dir: ...)` yourself:** that store is yours
  and is never touched.
- Add `data/queue/` to your `.gitignore`. Newly scaffolded projects get it.
- The rescue triggers on the legacy directory EXISTING, not on the new store
  being absent, so a rolling upgrade in which an old instance keeps writing to
  `.queue` still has those jobs collected.

Pending jobs and reservations now interoperate with a store written by Python,
PHP or Node. Dead letters still do not: Ruby keeps them in a shared
`<base>/dead_letter/` tagged by topic, where Python and Node use a per-topic
`<base>/<topic>/failed/`. That divergence is unchanged here.

### Fixed (the dev-admin queue panel listed a different store from the one it counted)

The panel's job list and its stats read different sources, so the two disagreed.
`GET /__dev/api/queue/topics` scanned a hardcoded `<cwd>/data/queue` that no
Ruby app ever wrote to, so it could not name a real topic. `GET /__dev/api/queue`
never listed pending or reserved jobs at all - only `queue.failed()` and
`queue.dead_letters()` - while its stats counted all four buckets, and it ignored
the `?status=` filter the panel's own badges have always sent.

Four defects, all the same shape - the list describes a different set from the
counts:

1. **The directory.** Both handlers re-derived the path instead of asking where
   the store is.
2. **The set.** Pending and reserved jobs were counted and never listed. A
   failed-but-retryable job - which lives in the PENDING directory - was counted
   by `stats.pending` and listed as `"failed"`: one job, two contradictory
   answers.
3. **max_retries.** Dead letters were listed via `queue.dead_letters()`, which
   filters on the max_retries of the Queue the dev admin itself constructed (3).
   An app configured `max_retries: 1` dead-letters at ONE attempt, and every one
   of those jobs was counted by `stats.failed` and never shown. The list now
   uses `max_retries: 0` - the same "no attempt-count filter" spelling
   `tina4ruby queue retry` already used.
4. **Duplicate JSON keys.** `job.merge(status: "...")` added a SYMBOL key beside
   the record's existing STRING one, so every job went out as
   `{"status":"dead", ..., "status":"dead_letter"}` - two `status` names in one
   object.

Every job now appears exactly once, in the bucket its own stat counts it in, so
`sum(pending, completed, failed, reserved) == jobs.length` by construction on a
quiescent store, and every `?status=` filter returns exactly what its stat
counts.

### Fixed (the documented sort spelling raised on real MongoDB, ADR-0036)

`cursor.sort("total", -1)` - the spelling this file documents - raised
`ArgumentError: wrong number of arguments (given 2, expected 0..1)` on a real
MongoDB, because `Mongo::Collection::View#sort` takes ONE spec document. The
list-of-pairs form was worse: it reached the server as an ARRAY and came back

```
[14:TypeMismatch]: Expected field sort to be of type object
```

so of the three spellings the fallback accepted, only the hash form survived the
swap - and it was not the documented one.

`sort` now normalises all three to the driver's single spec document, so
`sort("total", -1)`, `sort({ "total" => -1 })` and `sort([["total", -1]])` are
equivalent on both providers. Ruby's fallback `Cursor` already accepted all
three; it is the DRIVER side that was narrow, and `MongoView` now bridges it.

  NOT affected: Ruby's chain was already lazy on both providers, because a
  `Mongo::Collection::View` is lazy and immutable. PHP's was not, and ADR-0036
  fixes that separately.

  MEASURED 2026-08-04 against a real MongoDB 7.0.39: 4 chain cases x 2 providers
  x 4 frameworks = 32 combinations, of which **10 failed** before this change and
  0 fail after. Pinned by the substitutability suite in all four frameworks,
  which asserts every spelling on BOTH providers, that `skip` composes, that an
  ASCENDING sort actually ascends (a direction ignored outright would pass a
  descending-only test), and that the chain is LAZY - a document inserted after
  the chain is built but before it is iterated must appear.

### Fixed (the uniform DocStore spellings now work on the real provider, ADR-0035)

- `collection.find_one(filter)` and `cursor.to_list` worked on the SQLite
  fallback and did not exist on `Mongo::Collection`, so code that used them
  raised `NoMethodError` the moment `TINA4_MONGO_URI` was set. They now work on
  BOTH providers.

  `get_collection` returns `Tina4::DocStore::MongoCollection` on the Mongo path -
  a `SimpleDelegator` that adds the two methods and forwards the entire driver
  surface untouched. `aggregate`, `bulk_write`, `indexes`, `watch`, sessions and
  transactions are all still reachable; measured 2026-08-04 against a real
  MongoDB 7.0.39, with 0 fallback-only collection methods and 0 fallback-only
  cursor methods.

  ADDITIVE, not a replacement. `find(filter).first` and `to_a` are the driver's
  spellings, they are unchanged, and both forms return the same answer.

  ADR-0025 corollary 1 said to DELETE a method the driver lacks. ADR-0035
  supersedes that corollary only: a method may exist on the fallback when it
  also exists on what `get_collection` RETURNS, and Tina4 may supply it on both
  sides. The core rule and corollaries 2, 3 and 4 stand.

  Pinned by `spec/docstore_substitutability_spec.rb`, which reads a document
  back through every spelling on BOTH providers and measures the fallback's
  public methods against the wrapped driver rather than a hand-kept list.

  **Breaking: on the Mongo path `get_collection` now returns a delegator, so a
  CLASS check answers differently.** Every method call, `==` against the raw
  collection, and the whole driver surface behave exactly as before, but

      Tina4::DocStore.get_collection("x").is_a?(Mongo::Collection)   # was true, now false
      Tina4::DocStore.get_collection("x").class                      # was Mongo::Collection

  **Migration:** stop type-checking the return, or reach the real object with
  `__getobj__`:

      collection.__getobj__.is_a?(Mongo::Collection)   # true

  Nothing in the framework type-checks it; this is stated because a user
  application might.

  KNOWN and NOT fixed here: the fallback `Cursor#sort(key, direction)` takes two
  arguments and `Mongo::Collection::View#sort` takes one. Use the hash spelling
  `sort({ "total" => -1 })`, which both providers accept.

### Breaking (DocStore: a missing MongoDB driver now raises)

`TINA4_MONGO_URI` set with the `mongo` gem NOT installed used to return the local SQLite collection. It now
raises `Tina4::DocStore::DocStoreDriverMissing`, naming the provider and what is missing (ADR-0033,
applying ADR-0024 rule 3).

Re-measured 2026-08-04 at `v3` HEAD in a REAL driverless environment - no mock, no
faked import - one env produced two shapes and four messages across the family:
Python, PHP and Ruby silently returned the local SQLite store, Node threw a bare
`ERR_MODULE_NOT_FOUND`. Silent degradation here means production writes landing in a
container-local file nobody reads, which vanishes on the next deploy, with no error at
any point.

**Migration - one of two lines:**

```
gem install mongo            # use the real provider
unset TINA4_MONGO_URI        # or use the local SQLite store, explicitly
```

Also changed: `serverless?` is now CONFIGURATION ONLY. It used to also return true when the gem was absent, which is
what routed the call into the local branch; without this an app branching on it would
take the local path and never reach the raise. The error message names the env var that
supplied the URI and never its VALUE, because a Mongo URI routinely carries
`user:password@` and an error string is the most-logged text a framework emits.

### Breaking (the query-cache key carried no database identity)

**Breaking: every existing persistent query-cache entry becomes a miss on upgrade.**

`Database#cache_key` was `sha256(sql + params)` with nothing naming the connection, so
on ANY shared cache backend two databases cross-served each other's rows. Two apps
pointed at one Redis, or one app with a primary and an analytics connection, silently
read each other's data. Identical SQL text across tenants is the COMMON case in a
multi-tenant deployment, not an edge case, so the collision was the normal outcome.
This is a data-isolation failure, not a caching inefficiency.

The key is now `sha256(engine://host:port/database \0 sql \0 params)`. Credentials are
deliberately excluded: a password in the key would cold-start the cache on every
rotation, and a shared backend's key namespace is readable by every tenant of that
backend. Nothing per-process is included either (no pid, no object_id, no salt) - that
would isolate the databases by accident and destroy the point of a shared cache, since
no instance would ever hit another instance's entry.

**Migration:** the key format changed, so entries written by an earlier version are
unreachable and simply miss. A cold cache is safe - it costs one repopulating read per
key. Cross-served rows are not safe, which is why this ships as a break rather than a
compatibility shim. Nothing needs to be run: no config change, no manual flush. If you
would rather not carry the dead entries until their TTL expires, call `db.cache_clear`
once after deploying.

### Fixed (queue operations acted on the local file store, not the configured backend)

Every operation must act on the CONFIGURED backend. These calls appeared to succeed
while operating on the wrong data, which is the worst failure class because nothing
surfaces it. `pop_by_id` was broken in ALL FOUR frameworks.

- `clear()` and `pop_by_id()` returned `0`/`nil` because `MongoBackend` had NEITHER
  method and `Queue` guarded on `respond_to?`. Clearing a mongo-backed queue was a
  no-op that looked exactly like an already-empty queue. Both are implemented on
  mongodb now, and the guards raise a named refusal instead of a silent 0/nil.

### Fixed (a queue method could be a fatal error instead of resolving)

Every public `Queue` method must RESOLVE on every backend the framework offers. A
method that does not exist cannot even reach a refusal, so the upgrade path is
severed rather than degraded.

- `queue.size` raised `NoMethodError` on the kafka backend, which simply had no
  `size` method. It now answers `0` - the value ADR-0022 decision 5 already records,
  and the one Python and PHP already gave. A log has no queue depth, and computing
  one means an admin round-trip per call.

### Fixed (queue priority was ignored on every backend but file)

- `push(..., priority)` is now honoured on the `mongodb` backend: priority is stored
  top-level and the dequeue sorts highest-first, ties oldest-first — the same policy
  the file backend already applied. An urgent job queued behind a backlog used to wait
  for all of it in production while prioritising correctly in development. Here the Mongo backend never WROTE the field its own `dequeue` read back
  (`doc["priority"] || 0`), so every job scored 0, and it sorted on `created_at`
  alone.
- **Breaking:** pushing with a priority to `rabbitmq` or `kafka` now RAISES, naming the
  backend and the operation, instead of silently discarding it. A RabbitMQ queue is
  FIFO: native priority needs the queue DECLARED with `x-max-priority`, and an existing
  queue cannot be redeclared with one (the broker answers PRECONDITION_FAILED), so
  switching it on would break every queue already in service. Kafka has no priority
  concept at all. Migration: use the `file` or `mongodb` backend for prioritised jobs.
  A push with priority 0 (the default) is unaffected.

### Fixed (a queue delay was silently dropped on every non-file backend)

- `push(..., delay)` is now honoured on the `mongodb` backend. It was silently DROPPED
  on every non-file backend in ALL FOUR frameworks, so a scheduled job fired immediately
  in production and on time in development. Here the Mongo backend never WROTE the `available_at` that `Queue#push` had already
  computed, AND its `dequeue` never FILTERED on it. Writing the field alone would
  have changed nothing.
- **Breaking:** pushing with a delay to `rabbitmq` or `kafka` now RAISES, naming the
  backend and the operation, instead of silently discarding the delay. Neither broker
  has a per-message delay: RabbitMQ's delayed-message-exchange is a non-core plugin and
  the TTL + dead-letter workaround head-of-line blocks, and Kafka reads a partition in
  offset order. Migration: use the `file` or `mongodb` backend for delayed jobs, or
  schedule the push itself. A push with no delay is unaffected.

### Fixed (an unknown queue backend name silently used the file store)

- An unrecognised `TINA4_QUEUE_BACKEND` now RAISES, naming the bad value and the
  valid set, instead of falling through to the local file store. The name is also
  normalised (trimmed + lowercased), so ` RabbitMQ ` resolves.

  WHY: MEASURED 2026-08-03. A typo in `TINA4_QUEUE_BACKEND` produced a RUNNING app
  writing every job to local disk while the operator believed they were in
  RabbitMQ - jobs nothing consumes, on a container filesystem that vanishes on
  the next deploy, with no error at any point.

      python   raised, named the valid set     <- already correct
      ruby     raised, named the valid set     <- already correct
      php      SILENT FALLBACK to file
      nodejs   SILENT FALLBACK to file

  This is the same rule the SESSION backend already adopted, for the same
  reason, so two of four were simply behind.

  Ruby-specific, found while proving the shared case: `.downcase.strip` bound
  only to the `ENV.fetch` branch, so an explicit `Queue.new(backend: "FILE")`
  raised while the identical spelling in `TINA4_QUEUE_BACKEND` resolved - and
  while python, php and nodejs all accepted it. Both sources are normalised now.
  Python is master on internal API design.

  Pinned by `spec/queue_backend_validation_spec.rb`, with a negative case asserting the guard still accepts
  every documented name - without it, "make everything raise" would pass.
  Mutation-proved in both directions (guard disabled, normalisation removed).

### Fixed (array queries diverged from MongoDB, ADR-0025 clause 4)

- A query against an ARRAY field now behaves the way MongoDB behaves. The rule is
  one sentence: a condition on an array-valued field matches when ANY ELEMENT
  matches it (or the whole array equals the operand), and a negation matches when
  NO element does. Implemented over SQLite's `json_each`.

  WHY: MEASURED 2026-08-03 against a real MongoDB with an 18-case matrix. EIGHT
  behaviours diverged IDENTICALLY in all four frameworks, which is the signature
  of a contract nobody had written down:

      tags = "x" against ["x","y"]      mongo 1, fallback 0   (containment)
      tags $in ["x"]                    mongo 1, fallback 0
      nums = 1 against [1,2,3]          mongo 1, fallback 0
      nums $lt 2 against [1,2,3]        mongo 1, fallback 0
      tags $regex "^x$"                 mongo 1, fallback 0
      tags $nin ["x"]                   mongo 0, fallback 1   <- FALSE POSITIVE
      tags $ne "x"                      mongo 0, fallback 1   <- FALSE POSITIVE
      nums $gt 9 against [1,2,3]        mongo 0, fallback 1   <- FALSE POSITIVE

  The three false positives are the worst of it: the fallback returned documents
  Mongo EXCLUDES. `nums $gt 9` matched [1,2,3] because json_extract of an array
  returns its JSON TEXT and SQLite sorts any text above any number - a wrong
  answer, not a missing feature.

  Also fixed in the same pass: an object field is no longer matched by one of its
  values, and IS matched by the whole object.

  Pinned by `spec/docstore_substitutability_spec.rb`, which runs a 20-case matrix against BOTH providers and
  asserts they return the SAME counts - not a hard-coded number, so the test
  cannot drift towards whatever the fallback happens to do. Mutation-proved by
  removing the array branch from equality.

### Fixed (DocStore leaked a Mongo client per call, ADR-0025)

- `get_collection` cached the connected client instead of building a new one on every
  call. Added `Tina4::DocStore.close_doc_store` to close every Mongo client and the SQLite store.

  WHY: MEASURED 2026-08-03 against a real MongoDB - 20 calls left 60 server
  connections open, growing LINEARLY and without bound. It was invisible in
  development, because the SQLite fallback opens no connections at all: a
  resource leak that existed ONLY after the swap to the real provider, and that
  exhausts the server rather than erroring.

  The cache is keyed per (uri, database) so a reconfigure gets its own client, and it is
  guarded against the check-then-act race in which two concurrent first-callers
  both build a client and one is orphaned - the same leak, just rarer.

  Pinned by `spec/docstore_substitutability_spec.rb`, which drives three identical rounds plus 100 further
  calls and asserts the growth PLATEAUS. That is the distinction that matters: a
  pool legitimately opens several connections and then flattens; a leak keeps
  climbing. Mutation-proved by restoring one-client-per-call.

  NOT affected: PHP. Its ext-mongodb driver pools at the libmongoc level, so
  many Client objects sharing a URI share one pool - measured 0 growth over 60
  calls. It gets the same named test anyway, because correct-for-a-reason-we-did-
  not-choose is exactly what regresses silently.

## 3.13.82 to 3.13.95

### Breaking: the rate limiter keys on the socket peer, not X-Forwarded-For

`X-Forwarded-For` is written by whoever sends it. Reading it unconditionally let
any client pick its own rate-limit bucket, and - worse - pick SOMEONE ELSE'S,
exhausting a third party's quota. Measured with `TINA4_RATE_LIMIT=3`: a rotating
`X-Forwarded-For` scored 200,200,200,200,200,200 where a fixed one correctly
scored 200,200,200,429,429,429.

`X-Forwarded-For` and `X-Real-IP` are now read ONLY when the raw socket peer is
listed in the new `TINA4_TRUSTED_PROXIES`. Within the chain the RIGHTMOST hop
that is not itself a trusted proxy wins, matching Rack and Express (a client can
prepend its own hop, so the leftmost entry is attacker-controlled even behind a
real proxy).

**Migration.** If your app runs behind a proxy, load balancer or ingress, set
`TINA4_TRUSTED_PROXIES` to that proxy's address or range. It accepts a
comma-separated mix of exact addresses and CIDR ranges, IPv4 and IPv6:

```
TINA4_TRUSTED_PROXIES=10.0.0.0/8
TINA4_TRUSTED_PROXIES=192.168.1.5, ::1, fd00::/8
```

It is EMPTY by default, which means trust nothing. If you leave it unset behind a
proxy, every client is bucketed under the proxy's address and you will
over-limit. That is deliberate: over-limiting is a degraded service, while the
previous behaviour was an open door. Direct-to-internet apps need no change.

See ADR-0019.
### Auth: the `jwt` gem is gone, RS256 is opt-in stdlib OpenSSL

`tina4ruby` no longer depends on the `jwt` gem. Runtime dependencies drop from 12 to 11.
Every JWT is now signed and verified with stdlib OpenSSL: `OpenSSL::HMAC` for the standard
HS256/HS384/HS512 family, and `OpenSSL::PKey::RSA#sign`/`#verify` for the opt-in RS256. The
gem was only ever wrapping the base64url `header.payload.signature` envelope that
`lib/tina4/auth.rb` already builds for its HMAC path, so it bought nothing and cost a
dependency. Tokens are unchanged on the wire: an RS256 token minted by the new code verifies
under PHP `openssl_verify` and Node `crypto.createVerify`, and a tampered payload is rejected
by both.

HMAC (HS256/HS384/HS512) is the standard algorithm family across all four frameworks and is
zero-dependency in each. RS256 stays available in Ruby, opt-in via key presence
(`.keys/private.pem` + `.keys/public.pem` with a blank `TINA4_SECRET`), and needs no library.
If a Ruby build somehow lacks `OpenSSL::PKey::RSA`, the RS256 path raises
`NotImplementedError` naming what is missing and the remedy, instead of failing silently.

Note that HMAC is symmetric: every service that VERIFIES a token holds the secret that SIGNS
it, so any verifier can also mint tokens. That is fine for one app or a trusted fleet, and
wrong when handing tokens to a third party you do not control. Use RS256 there, so a verifier
can hold only the public key.

Algorithm pinning is unchanged and now explicitly covered: under an HMAC configuration a
token whose header claims `RS256` is rejected, and `alg: "none"` is rejected, even when the
accompanying signature is a genuinely valid HMAC. See `spec/auth_rs256_optin_spec.rb`.

**Breaking:** `Tina4::Auth.valid_token_detail` (alias `validate_token`) previously reported
the `jwt` gem's own wording on the RS256 path - `{ valid: false, error: "Token expired" }`
for an expired token, and the gem's raw decode message for anything else. Both paths now
report the single HMAC-path wording, `{ valid: false, error: "Invalid or expired token" }`.
*Migration:* do not branch on the `error` STRING. Test `result[:valid]`, which is unchanged,
and read `result[:payload]` on success. Applications that matched `error == "Token expired"`
to distinguish expiry from a bad signature must instead inspect the `exp` claim themselves
via `Tina4::Auth.get_payload(token)`. This aligns the RS256 detail shape with the HMAC one,
so the response no longer depends on which algorithm signed.

### Security: the auth + session contract (ADR-0021)

**Breaking:** the API-key auth result is now `{ "_auth" => "api_key" }` instead of
`{ "api_key" => true }`, in `Tina4::Auth.authenticate_request`, the `env["tina4.auth"]`
set by `Tina4::Auth.bearer_auth`, and the `env["tina4.auth_payload"]` set by the
write-route gate. *Migration:* replace `payload["api_key"]` with
`payload["_auth"] == "api_key"`. PHP and Node already used `_auth`; Python moved to it
in the same change, so the same successful auth no longer reads three different ways
across the four frameworks.

Also in this change:

- **Breaking: strict session mode.** A session id is now adopted only when it is BOTH a well-formed opaque id
  (`Tina4::Session.valid_session_id?`, `/\A[A-Za-z0-9_-]{1,128}\z/` — the constraint is
  the alphabet, there is deliberately no entropy floor) AND an id the backend already
  holds a session under. Anything else is DISCARDED and a fresh `SecureRandom.hex(32)`
  minted. This is OWASP strict mode / PHP's `session.use_strict_mode=1`, and it closes
  session fixation: Ruby previously adopted any cookie id, so an attacker could plant
  one, wait for the victim to log in under it, and already hold the authenticated
  session id. A backend OUTAGE is deliberately not treated as "unknown" — it logs and
  still adopts, so one Redis blip cannot rotate every id at once.

  Strict mode on its own logs NOBODY out: an id the backend already holds is still
  adopted, on every backend. (An earlier draft of this bullet claimed a one-time
  logout for everyone. That was wrong. The one-time logout is caused by the filename
  change in the next bullet, and it reaches the FILE backend only.)
- **Breaking: session filenames are a SHA-256 of the id.** `FileHandler#session_path`
  did `gsub(/[^a-zA-Z0-9_-]/, "")` — traversal-safe but LOSSY, so `a/b` and `ab` both
  became `sess_ab.json` and one user's session data surfaced under another user's id.
  It is now `sess_<sha256(id)>.json`, parity with Python's `FileSessionHandler._file`.

  **This invalidates live sessions on the FILE backend ONLY.** An existing
  `sess_<id>.json` is not found under the new name, so those users are handed a fresh
  session and sign in again once. Do not tell operators on the other backends that
  everyone is logged out - it is not true for them. Verified backend by backend
  against this release:

  | session backend | live sessions after upgrade | why |
  | --- | --- | --- |
  | file | LOST, sign in again once | filename moved from `sess_<stripped-id>.json` to `sess_<sha256(id)>.json` |
  | redis | survive | key is still `tina4:session:<id>`, the raw id |
  | valkey | survive | key is still `tina4:session:<id>`, the raw id |
  | mongodb | survive | `_id` is still the raw id |
  | database | survive | `tina4_session.session_id` is still the raw id |
  | memcached | not applicable | new session backend in this release, no prior sessions to lose |

  The memcached handler hashes a key only when the composed key would exceed
  memcached's 250-byte limit or carry a control character, so a normal id is stored
  under the raw value there too.

  *Migration:* nothing to run. On the file backend, expect one round of sign-ins on
  the deploy, so avoid shipping it in the middle of a checkout flow or alongside a
  change that assumes a warm session. Delete stale `sessions/sess_*.json` at your
  leisure; they are unreadable, not dangerous.
- **A malformed `exp`/`nbf` no longer reads as "no constraint".** RFC 7519 s2 defines
  them as NumericDate; the check was `payload["exp"] && ...`, so `exp: null` or
  `exp: false` skipped it entirely and the token never expired. A present-but-non-numeric
  claim now rejects the token. A token with no `exp`/`nbf` key at all stays
  unconstrained (non-breaking).
- **`authenticate_request` / `bearer_auth` check the JWT BEFORE the API key**, matching
  Python, PHP and Node.
- **The write-route gate compares the API key timing-safely.** `RackApp.enforce_route_auth`
  used a plain `token == api_key`, which returns as soon as two bytes differ and leaks
  the key prefix through response timing; it now routes through
  `Tina4::Auth.validate_api_key` (`OpenSSL.fixed_length_secure_compare`).

Locked in by `spec/auth_session_contract_spec.rb`, whose example names are identical in
all four frameworks.

### Breaking: `Session#get` returns a STORED false instead of the default

`Tina4::Session#get` was `@data[key.to_s] || default`, and `||` hands back the
caller's default for ANY falsy stored value. A legitimately stored `false` read back
as `true` whenever the caller passed `true` as the default - so
`session.get("marketing_opt_in", true)` reported opted-IN for a user who had
explicitly opted OUT. It is now `value.nil? ? default : value`, which keys off
PRESENCE, matching Python's `dict.get(key, default)`.

The `nil?` form is deliberate rather than `@data.key?(k) ? @data[k] : default`: both
fix the `false` case, but the `key?` form would also make a stored `nil` win over the
default, which is a second behaviour change nobody asked for.

**Migration.** Read the call sites where you pass a TRUTHY default and can store a
`false` under that key - typically feature flags, consent and opt-out flags. Those
now return the stored `false` where they used to return your default. A key that was
never stored still returns the default, unchanged. Python, PHP and Node were already
correct here; only Ruby moves.

Locked by the cross-framework example `session get returns a stored false instead of
the default`, whose name is identical in all four repos.

### Breaking: the response cache obeys RFC 9111 (Authorization and Vary)

The response cache keyed entries on method plus URL, with NO request header in
the key. It is a shared, server-side store, so on a secured GET route the first
caller's body was served to every later caller of the same URL. Measured
end-to-end on a real secured route: a valid token for `bob` returned alice's
private body with `X-Cache: HIT`. In Node, where route middleware runs before
the auth gate, an ANONYMOUS request returned 200 with alice's body.

Two RFC 9111 rules now apply, as they do in Varnish, nginx and Rails:

- Section 3 / 3.5: a response to a request carrying `Authorization` is NOT
  stored unless the response carries `Cache-Control: public`, `s-maxage` or
  `must-revalidate`.
- Section 4.1: `Vary` is honoured. The nominated request headers are recorded
  with the entry and must match on lookup; an absent field matches only an
  absent field. `Vary: *` is never stored.

**Migration.** Authenticated GETs are no longer cached by default. If a
response body is genuinely identical for every caller, opt back in per
response:

```ruby
response.headers["Cache-Control"] = "public"
```

Only add it where the body carries nothing user-specific. Public GET caching is
unchanged. See ADR-0020 and `plan/v3/features/043-caching.md`.

### Breaking: an unknown TINA4_CACHE_BACKEND raises instead of falling back to memory

An unrecognised name silently became an in-process memory cache, so a typo
(`TINA4_CACHE_BACKEND=redsi`) produced a running app that shared nothing while the
operator believed it was Redis. It now raises, naming the bad value and the valid
set - the contract `TINA4_SESSION_BACKEND` already uses.

**Migration.** Fix the spelling. Valid: `memory`, `file`, `redis`, `valkey`,
`memcached`, `mongodb`, `database` (plus the aliases `memcache`, `mongo`, `db`).

### Security: a before hook that refuses without returning the pair no longer runs the handler

A `before_*` middleware hook that set a 4xx status and returned `nil` did NOT
short-circuit - the response carried the 403 but the route handler ran anyway.
The `status_code >= 400` check was nested INSIDE the "did the hook return a
2-element Array" branch, so refusal was only honoured for hooks that also
returned `[request, response]`. Any auth/guard middleware written as

```ruby
def self.before_auth(request, response)
  response.json({ error: "denied" }, 403) unless authorised?(request)
end
```

executed its protected handler. Reproduced with a real `Tina4::Request` /
`Tina4::Response`: the pair-returning form returned `false` (correct), the
nil-returning form returned `true`. The check is now unconditional after EVERY
hook call, matching Python, PHP and Node (Rails short-circuits on the response
STATE, not on what the filter returned).

Regression test: `a before hook that sets 4xx and returns nothing skips the
handler` in `spec/middleware_pipeline_characterisation_spec.rb`.

### Fixed: per-route class middleware now runs its before_*/after_* hooks

`Route#run_middleware` called `mw.call(request, response)` on every attached
middleware. A class declaring `def self.before_auth` does not respond to
`.call`, so per-route class middleware raised `NoMethodError` and the
dispatcher turned every such request into a clean 500. **In Ruby this is
broken-to-working, not inert-to-active**: the documented per-route
`before_*`/`after_*` mechanism did not silently do nothing, it 500'd. (In PHP
and Node the equivalent fix makes previously-INERT middleware start running -
that difference matters when reading those changelogs.)

Per-route class middleware now goes through `Tina4::Middleware.run_before` /
`run_after` - the SAME orchestrator, hook discovery and return-value table as
global middleware, not a second parallel runner. 2-arg callable ("filter")
middleware and 3-arg function middleware are unchanged.

**Migration:** if you attached a class with `before_*`/`after_*` hooks to a
route, those hooks now RUN. Routes that were returning 500 will start serving,
and a hook that refuses will now actually refuse. Audit any such middleware
before upgrading - it has never executed in production.

**Also breaking:** a halting per-route middleware used to answer with a
hardcoded `[403, text/html, "403 Forbidden"]`, discarding whatever the
middleware had set. The response the middleware SET is now sent - a 401 with
`WWW-Authenticate`, a 302 to `/login`, or a JSON error body all survive. A
middleware that halts having set nothing still gets a 403 (now
`{"error":"Forbidden","status":403}`, the same shape as the middleware 500).

### Middleware hook return values are one documented table

Applied to EVERY `before_*`/`after_*` hook at EVERY scope (global and
per-route):

| return value | meaning |
| --- | --- |
| a `Tina4::Response` | SHORT-CIRCUIT; that object IS the response, at ANY status |
| `[request, response]` | rebind both, continue |
| `false` | SHORT-CIRCUIT; send the response as set, 403 only if still default/empty |
| `nil` | continue |

The `Tina4::Response` row is the PRIMARY rule and is new: it is the only one
that can express a 302 redirect from middleware. The `status >= 400`
short-circuit is retained as a documented LEGACY COMPATIBILITY PATH so
middleware written before it keeps working.

Note for Ruby specifically: Ruby has implicit returns, so a hook whose last
expression is a chainable response call (`response.add_header(...)` returns
`self`) now short-circuits. End such hooks with `[request, response]` or `nil`.
Block-based handlers registered with `Tina4::Middleware.before(pattern) { }`
are deliberately NOT covered by the table - a block's value is its last
expression, so reading a returned Response as a refusal there would fire
constantly. They keep their "`false` halts" contract.

### String-form route middleware (Python/PHP/Node parity)

`middleware: ["ResponseCache"]` and `middleware: ["ResponseCache:300"]` now
resolve, via `Tina4::Router.resolve_string_middleware`. Ruby was the only one
of the four frameworks without the mechanism - a String reached
`mw.call(request, response)` and raised `NoMethodError`. One instance is
memoised per spec so the cache can actually hit across requests (PHP does the
same; Python gets it by resolving at registration). An unknown name raises
`ArgumentError` naming the known set - never a silent skip, which for an auth
middleware would mean serving the route unprotected. The registry holds
`ResponseCache` only, matching PHP and Node; unifying it with Python's larger
name list is scheduled separately.
### CORS denies by default, and never pairs the wildcard with credentials

**Breaking:** `TINA4_CORS_ORIGINS` defaulted to `*`, which allowed every origin
on a fresh install. It now defaults to UNSET, which denies every cross-origin
request: no `Access-Control-Allow-Origin` is sent, and the browser's own CORS
check blocks the request. Django, Rails and ASP.NET all require an explicit
policy before emitting any CORS header, and now so does Tina4.

**Migration:** name the origins your frontend runs on.

```
TINA4_CORS_ORIGINS=https://app.example.com
```

Comma-separate several. `TINA4_CORS_ORIGINS=*` restores the old allow-any
behaviour for anyone who wants it: only the DEFAULT changed, not the capability.
Non-browser clients (curl, server-to-server) never consult CORS and are
unaffected. The status code of a denied preflight is unchanged at 204.

Also in this change:

- `Access-Control-Allow-Origin: *` is never sent alongside
  `Access-Control-Allow-Credentials: true`. The Fetch Standard's CORS check
  treats `*` as a literal once the request carries credentials, so every browser
  rejects the pair. When both are configured the wildcard wins, credentials are
  dropped, and a warning names the fix.
- `Vary: Origin` is now sent whenever the allowed origin is computed from the
  request's `Origin` header, including when the origin is REJECTED. Without it a
  shared cache can store one origin's response and serve it to another
  (RFC 9110 s12.5.5). It is not sent for a constant `*`, which does not vary.
- Every rejected cross-origin request logs an actionable warning naming the
  origin, the environment variable, and the fix. Silence was the common thread
  in every defect this audit found.

See ADR-0018.

### Fixed: CORS headers now reach the actual response, not only the preflight

`Tina4::CorsMiddleware.apply_headers` was never called from the dispatch path.
Only the preflight was answered. A browser sent its preflight, got a 204 saying
yes, sent the real request, and received no `Access-Control-Allow-Origin`, so it
blocked the response. Cross-origin browser access did not work in ANY
configuration. `apply_cors` now runs as an `ALWAYS_STAGE`, so the headers also
survive a short-circuited 401 and the early-returning swagger and static paths.

Ruby was also the only framework of the four that emitted
`Access-Control-Allow-Origin: *` together with
`Access-Control-Allow-Credentials: true`. It no longer does.

`Tina4::CorsClassMiddleware` is now a thin adapter over `Tina4::CorsMiddleware`
instead of a second copy of the rules. The copy had already drifted three ways:
no wildcard guard, a `Referer` fallback (a `Referer` is a URL, not an origin),
and an allow-list miss that returned the FIRST allowed origin, stamping another
site's origin onto a rejected caller's response. The `Referer` fallback is gone.

### CORS preflight responses now carry `Allow`

A CORS preflight (`OPTIONS` with an `Origin`) returned 204 with the
`Access-Control-*` headers but no `Allow`, while a bare `OPTIONS` to the same
path returned `Allow`. A preflight IS an OPTIONS response, so it now carries
`Allow` too, derived from the router's real method set (RFC 9110 s9.3.7).

This is conformance, not a deviation - see ADR-0013. The frameworks' own
OPTIONS handlers already emit `Allow` (Django's `View.options()`, Express's
router). The add-on CORS libraries omit it only because they short-circuit
ahead of the framework and skip its OPTIONS handler. Tina4 owns both paths in
one dispatcher.

`Allow` and `Access-Control-Allow-Methods` are NOT interchangeable: `Allow` is
what the RESOURCE supports, `Access-Control-Allow-Methods` is what the CORS
POLICY permits cross-origin (`TINA4_CORS_METHODS`, a static list as in every
mainstream library). A policy naming DELETE on a GET-only route is still a 405.

Non-breaking: one added response header on a 204; no existing header changes.


### Breaking: global middleware now runs before the auth gate

Dispatch order is now identical in all four frameworks:

```
pre-match globals -> match -> post-match globals -> auth gate -> route middleware -> handler
```

Ruby (and Python) previously ran the auth gate FIRST, so a global middleware
never saw a rejected request. That made a global rate limiter unable to throttle
a brute-force login, and dropped every 401 from an access log. Node and PHP
already ran the globals first; every mainstream framework does the same (Django
ships `CsrfViewMiddleware` ahead of `AuthenticationMiddleware` and enforces auth
in a view decorator after all `MIDDLEWARE`; Laravel runs the `web` group before
the `auth` route middleware; ASP.NET puts `UseAuthorization` last before the
endpoint). See ADR-0012.

**Migration:** a global middleware (registered via `Tina4::Middleware.use` /
`Router.use`) now runs on requests that are about to be rejected, including
401s. If yours assumes an authenticated request, check for it - `request.user`
is only populated after the gate. A middleware that must NOT see rejected
requests should be attached to the route instead of registered globally; route
middleware still runs after the gate.


### Changed

- **Breaking: the metrics payload is now the native engine's shape.** `full_analysis` no
  longer returns a `violations` key. The ranked `offenders` list replaces it and
  `--fail-on` reads that same list, so one concept has one name instead of two.
  Verified before removal: zero consumers outside the tests.

- **Breaking: `file_detail` returns the engine's per-file shape.** It no longer returns
  `total_lines`, `classes`, `imports` or `warnings`, and `functions` is now a COUNT rather
  than a list. Anything reading those keys must move to the engine's fields, or call
  `full_analysis` and read `most_complex_functions` for per-function detail.

- **Breaking: the empty-class warning is gone and is not coming back.** The old
  hand-rolled analyzer flagged `class Foo {}` with no members. An empty class is usually
  CORRECT rather than a defect: marker classes, base exception types, DTO placeholders.
  Tina4 itself ships `MetricsEngineError` as exactly that, so the check flagged the
  framework's own correct code. A check that fires on correct code is noise, and noise is
  why the offenders list went unread for months. The engine's vocabulary stays the four
  things that are actionable: complexity, large file, low maintainability, untested.

- **Breaking: the column-metadata primary-key flag is `primary_key`.** Ruby and Python use `primary_key`; PHP and Node use `primaryKey`. Each follows its own
  language's paradigm because this is framework API surface, not data. A dead `:primary`
  fallback that nothing ever set was deleted.

- **Breaking: metrics REQUIRE the `tina4` CLI on PATH, with no fallback.** All four
  frameworks deleted their own hand-rolled analyzer, so `full_analysis`, `offenders` and
  `file_detail` now shell out to `tina4 metrics --json` (ADR-0002: one engine, so a number
  measured in one language is comparable with the same number measured in another). A
  missing or stale CLI raises and names the install command instead of quietly returning
  worse numbers; the dev-admin endpoints answer 503, or 404 for an unknown file path.
  Previously a failure fell back to the local analyzer, which is exactly how four
  frameworks came to disagree about the same file. The file census behind the dashboard
  (`quick_metrics`) stays in-process and needs no CLI: it is a glob-and-count, and the
  engine is 8x to 37x slower on that path.

- **Breaking: every ORM read path that takes a `limit:` now defaults to 100 rows, and
  three of them were returning EVERY ROW.** `where`, `all` and `select` defaulted to
  `limit: nil`, and `Database#fetch` skips `apply_limit` entirely when the limit is nil,
  so all three read the whole table. `with_trashed` and a `scope`-generated method
  defaulted to 20. All five now default to 100.

  Migration: this one can change results in both directions. A caller relying (knowingly
  or not) on an unbounded read must now ask for it: `Model.all(limit: 10_000)`. A caller
  relying on the old 20 gets 100. Code that already passes a limit is unaffected.

  `QueryBuilder#get` and `fetch_all` are deliberately UNCHANGED and stay uncapped.
  Neither takes a `limit:`, so a cap there can only ever be silent, and that silent
  `LIMIT 100` was the data-loss-on-read footgun removed in 3.13.39 (ruby#4). The rule: a
  path that advertises `limit:` caps at 100, a path without one never caps.

- **Fixed** a `scope`-generated method accepted `limit:` and `offset:` and then discarded
  both. It called `where(filter_sql, params)` without passing either, so
  `User.active(limit: 5)` returned the whole table: 150 rows came back from a 5-row
  request against a 150-row table. Both arguments now reach `where`.

- Internal: the SQL dialect-translation file is renamed
  `lib/tina4/sql_translation.rb` -> `lib/tina4/sql_translator.rb`, so the filename matches the
  `Tina4::SQLTranslator` class it defines (and the sibling frameworks). The class name, its
  methods and its behaviour are unchanged, and `require "tina4"` is unaffected - this is a
  filename alignment, not an API change. Only code that bypassed the gem's own entry point with
  a direct `require "tina4/sql_translation"` needs to update the path.

### Fixed

- **`tina4 deploy docker` produced images that could not start.** Of the eight
  Dockerfile generators in the stack (four templates in the `tina4` CLI plus one
  in each framework's own CLI), exactly one was correct. Python named
  `python -m tina4_python.cli`, a package with no `__main__.py`, so the container
  died on startup; PHP ran `php index.php <addr>`, but `App::run(?host, port)`
  never reads argv so the address was dropped and production never engaged;
  Node named a path that exists only inside the tina4-nodejs monorepo and
  depended on tsx, which `npm ci --omit=dev` strips. Every generator now names a
  published entry point and requests production. Verified by scaffolding,
  generating, building and running a container for all four languages.
- **`serve` no longer kills PID 1.** The port-reclaim step read `lsof -ti`
  without validating it. Where lsof prints a different shape, a non-numeric field
  coerced to 0 or 1 -- and signalling PID 0 hits every process in the caller's
  own process group. In a container the server IS PID 1, so it killed itself
  (Node logged "Killed existing process on port 7148 (PID: 1 ...)" then exited
  143; PHP logged the same attempt and survived by luck). Reclaiming is now
  skipped inside a container, only all-digit PIDs are accepted, and PID 0, PID 1
  and the current process are never signalled.
- **The Ruby image builds.** The builder stage was `ruby:3.3-slim`, which has no
  compiler, so `bundle install` failed with `Gem::Ext::BuildError` on the first
  native extension (date, json, nio4r, sqlite3 are all in the default set). The
  builder is now the full `ruby:3.3` image and the slim runtime installs
  `libsqlite3-0`. Bundler's `deployment true` is gone: it demands a lockfile
  matching the image's bundler exactly, so a lockfile from a newer bundler on a
  developer machine hard-failed the build.

## Earlier history (pre-3.x)

Kept for reference only. The versions below are from the 0.x line, long before the unified
3.x versioning; everything from 3.x onward is in the release notes linked above.

## [0.4.0] - 2026-03-18

### Added
- Multi-stage Dockerfile (ruby:3.3-alpine, build + runtime stages, optimized layer caching)
- .dockerignore for clean Docker builds
- `tina4ruby init` now generates Dockerfile and .dockerignore alongside project scaffolding

## [0.3.0] - 2026-03-14

### Added
- Zero-dependency GraphQL implementation (matching tina4php-graphql)
- Recursive descent GraphQL parser (queries, mutations, fragments, variables, aliases)
- Depth-first AST executor with resolver pattern
- GraphQL schema with programmatic type registration
- ORM auto-schema generation (`schema.from_orm(User)`) - auto-creates CRUD queries/mutations
- GraphiQL UI served at GET /graphql
- Route integration via `gql.register_route("/graphql")`
- Full GraphQL type system (scalars, objects, lists, non-null, input objects)

## [0.2.0] - 2026-03-14

### Added
- Default auth protection for POST/PUT/PATCH/DELETE routes (matching tina4_python behavior)
- API_KEY bypass in bearer auth - if `ENV["API_KEY"]` matches the bearer token, access is granted
- `auth: false` option to make write routes public (equivalent to tina4_python's `@noauth()`)
- `default_secure_auth` cached auth handler for performance
- `resolve_auth` helper for flexible auth resolution
- Puma as default production server (WEBrick fallback)
- `add_header` method on Response object

### Improved
- Performance: lazy-initialized Request fields (headers, body, params, cookies, files)
- Performance: pre-frozen CORS headers and OPTIONS response (zero allocation)
- Performance: method-indexed route lookup (O(1) method filtering)
- Performance: pre-computed static file roots at boot
- Performance: fast-path for API routes skipping static file checks
- Performance: cookie-less response fast path (no header duplication)
- Router: normalized path computed once per request instead of per-route
- Router: `match_path` returns params directly without redundant method check
- Response: frozen content-type constants
- Request: lazy `json_body` parsing
- RackApp: skip `auto_detect` when handler returns response object directly

### Changed
- GET routes remain public by default
- POST/PUT/PATCH/DELETE routes are now secured by default (use `auth: false` to make public)
- `any` routes default to public (`auth: false`)
- `secure_*` variants now use `default_secure_auth` (cached lambda)

## [0.1.0] - 2026-03-14

### Added
- Core framework with Rack-based request pipeline
- DSL routing (get, post, put, patch, delete, any)
- Path parameters with type casting ({id:int}, {id:float}, {id:path})
- Route groups with shared auth handlers
- Request/Response objects with auto-type detection
- Puma production server (WEBrick fallback)
- SQLite, PostgreSQL, MySQL, MSSQL, Firebird database drivers
- Database abstraction with parameterized queries
- ORM with field types DSL and CRUD operations
- SQL migration runner
- JWT RS256 authentication + bcrypt password hashing
- File-based sessions with JWT tokens
- Before/after middleware hooks
- OpenAPI 3.0 Swagger auto-generation
- Twig-compatible template engine (ERB fallback)
- CRUD scaffolding
- REST API client helper
- WebSocket support
- Message queue abstraction (file, RabbitMQ, Kafka backends)
- SCSS auto-compilation
- Dev reload with file watching
- i18n localization
- Inline testing framework
- CLI commands (init, start, migrate, test)
- .env auto-creation and loading
- Colored debug logging with rotation
