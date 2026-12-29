# Task: Log an SSE client leaving at DEBUG, not as an ERROR

**Outcome:** a client closing an event stream is logged at DEBUG as
`SSE/stream client disconnected` on the built-in server and on Puma, matching
tina4-python. A source that raises stays an ERROR `SSE/stream source error`.

## Scope
- [x] Read what Python, PHP and Node log for the same event
- [x] Reproduce on a real server with a real client: built-in server and Puma
- [x] `Response#stream_body`: a `StreamSink` tells a failed write (the client leaving) apart from the source raising
- [x] `spec/sse_client_gone_spec.rb`: real child server (built-in + Puma), real TCP client, level read from the real JSON log
- [x] Mutation-prove the spec
- [x] CHANGELOG entry

## Parity
| Event | Python | PHP | Ruby | Node |
|-------|--------|-----|------|------|
| client leaves an SSE stream | DEBUG `SSE/stream client disconnected` (tina4-python#444; v3 logged ERROR `source error: Connection lost` / `[WinError 64]`) | not logged | DEBUG (this PR; v3 logged ERROR) | DEBUG (tina4-nodejs#320; v3 not logged) |
| source raises mid-stream | ERROR `SSE/stream source error` | ERROR | ERROR | ERROR |

## Tests (real server, real client, no doubles)
- [x] built-in: hang-up logged at DEBUG, no source error, the source stops and its `ensure` runs, server still answers
- [x] built-in: a raising source logged once at ERROR, server still answers
- [x] built-in + puma: a RESET connection (SO_LINGER 0: ECONNRESET / ECONNABORTED, WinError 10054 / 10053) is a normal leave: DEBUG, nothing at ERROR
- [x] puma: the same two

## Bugs
- [x] built-in server: `Tina4::HttpServer::ClientGone` (a StandardError) fell into `rescue StandardError` and was logged ERROR "source error"
- [x] puma: `Puma::ConnectionError` was logged the same way

## Bugs found and not fixed
- [ ] an idle source (blocked in user code, e.g. `Queue#pop`) is never told its client left: the request thread waits for good. Closing it needs `Thread#raise` into arbitrary user code, which is unsafe; needs the maintainer's decision.

## Commits
- 7a00545  response: log an SSE client leaving at DEBUG, not as a source error (tina4-ruby#272)
- 5be5a88  spec: prove a reset SSE client is a normal leave on a real socket

## Status: Complete
