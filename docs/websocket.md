# WebSocket and WSS

`-Dwebsocket=true` exposes the independent `zicomm_websocket` package module. The default build requires no WebSocket dependency. The implementation uses libwebsockets' built-in poll service and its OpenSSL backend. libwebsockets handles HTTP upgrade, masking, continuation frames, ping/pong and the close exchange.

## Dependencies

Linux qualification used Ubuntu's `libwebsockets-dev` and `libwebsockets19t64` packages at `4.3.5-3ubuntu1.1` and `libssl-dev` at `3.5.5-1ubuntu3.7`. The libwebsockets runtime reported `4.3.5-unknown`. The shared library depends on OpenSSL, libcap, zlib and libc on that host, with libzstd loaded transitively. The build uses the system C ABI and pkg-config entries for `libwebsockets`, `ssl` and `crypto`. Select headers and libraries built for the same target and OpenSSL ABI. On Ubuntu, install `libwebsockets-dev libssl-dev pkgconf openssl`. A libwebsockets build with the built-in poll engine, client and server roles, HTTP/1.1, WebSocket and OpenSSL is required. See the [upstream release and source](https://github.com/warmcat/libwebsockets/releases/tag/v4.3.5) and [MIT license and notices](https://github.com/warmcat/libwebsockets/blob/v4.3.5/LICENSE).

On macOS, install `pkgconf` and an OpenSSL-backed libwebsockets distribution. Homebrew provides `brew install libwebsockets pkgconf`. Use the OpenSSL version that the formula uses and expose its pkg-config directory if the keg is not already discoverable. Run the commands below with a native Zig 0.16.0 and SDK. The Homebrew formula currently uses a newer libwebsockets and OpenSSL pair than the qualified Ubuntu build. Its compile and runtime behavior remain unverified for Zicomm. [Homebrew formula](https://formulae.brew.sh/formula/libwebsockets)

```sh
zig build native-test -Dwebsocket=true
zig build native-bench -Dwebsocket=true -Doptimize=ReleaseFast -j1
```

The test build requires a POSIX shell and OpenSSL CLI for short-lived credentials. The repository carries no certificates or private keys.

## Connection and trust policy

Use stable caller-owned `Storage` for each `Connection`. A listener binds IPv4 loopback, accepts one connection for its whole lifetime, and rejects ordinary HTTP requests. An ephemeral port is available through `listen(..., 0)` and `port()`. `connect` accepts a remote address for WSS. Plain WS restricts both roles to IPv4 loopback, and the application must control which processes can reach the endpoint.

The listener requires an exact configured request path (default `/zicomm`) and the `zicomm.v1` subprotocol. The client requires the selected subprotocol in the response. Endpoint admission applies before adapter binding. Binary message payloads form one ordered byte stream. Multiple Zicomm frames can share a message, and one frame may span messages or continuation fragments. Text input fails the connection. libwebsockets processes controls independently from the data path.

WSS requires TLS 1.3, an explicit trust-anchor file and the expected peer DNS SAN in each role. The server requires a client certificate. Both endpoints check the verified chain and compare the peer DNS identity with wildcard and subject fallback disabled. There are no certificate bypass flags. The host selects the identities authorized to use its endpoint. WSS authenticates that configured identity and protects bytes in transit. Application identity and authorization remain external.

## Progress and ownership

One host owner calls `step`, the adapter and lifecycle methods on a stable connection. libwebsockets invokes callbacks synchronously on the service owner. There is no application callback or background Zicomm thread. The host schedules service turns and any waiting between them. `step` wakes built-in polling before servicing, because the libwebsockets timeout parameter cannot bound waiting. Continue service from the host's readiness or bounded timer policy. Avoid tight idle polling in applications. Bind once after `is_ready()`. Before binding, use `deinit()`. Once bound, close through `Adapter.close()`. Keep configuration strings and storage alive through destruction. The built-in poll context is destroyed synchronously, and callbacks during destruction observe the destruction fence. [libwebsockets service API](https://libwebsockets.org/lws-api-doc-v4.3-stable/html/group__service.html)

A write stages a prefix of at most 4 KiB and returns would-block. Retry the same prefix and do not advance `WriteCursor`. Each `lws_write` runs from the writable callback with private `LWS_PRE` scratch. A short library result fails the connection. A full result may still leave a library-owned tail, so a subsequent writable event and cleared tail are required before reporting the prefix as progress. Egress remains committed on failure until the host explicitly fails that obligation. Local progress does not establish peer receipt. [libwebsockets writable callbacks and buffered tails](https://libwebsockets.org/lws-api-doc-v4.3-stable/html/group__callback-when-writeable.html)

One receive callback copies at most 4 KiB into caller-owned storage and pauses library reception. Reading creates a credit obligation. Retain unread suffixes in `ReadCursor` and return credit for a consumed prefix after it is copied into incomplete ingress assembly. For a pending or accepted frame, withhold the remaining credit until settlement. A maximum-sized frame requires multiple credits while still incomplete. The driver resumes reception after the staging slot has drained and all its read bytes have been credited. libwebsockets, OpenSSL and the kernel may retain their own buffered data. The two 4 KiB payload slots bound Zicomm-owned staging. [libwebsockets receive flow control](https://libwebsockets.org/lws-api-doc-v4.3-stable/html/group__misc.html)

WebSocket closure is connection-wide. `begin_close` requires drained receive credit and acknowledged adapter write progress, then schedules a normal close. A peer close observed by the callback becomes EOF after buffered bytes drain. The library handles the close acknowledgement internally. Local close completion surfaces as `WebSocketLocalClose` because the callback cannot distinguish the acknowledgement from a failure during local shutdown. Unexpected peer termination surfaces as failure. The library owns TLS shutdown. The adapter does not expose separate TLS close-notify evidence. Adapter destruction is immediate cleanup, with graceful close requiring explicit service beforehand.

## Qualification

Seven real Linux loopback tests cover WS and WSS in both directions, frame boundaries and sequences, continuation frames and control interleaving, write retry and receive suspension, close and failure during a partially sent committed frame, and endpoint and TLS negatives. Valgrind Memcheck 3.26.0 ran all seven tests with zero errors and zero lost bytes. It reported 56 bytes still reachable at exit. macOS execution and cross-build were unavailable. QUIC remains deferred.
