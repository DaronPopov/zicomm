# Native transports

The optional Zig adapters carry Zicomm over Linux TCP, Unix-domain sockets, mutual TLS 1.3, HTTP/2 CONNECT, WebSocket, and WSS. Linux is the native qualification platform. The WebSocket module targets macOS as well, with native execution unverified. Python uses its own standard-library networking layer. [Python integration](python.md)

## Build selection

```sh
zig build test
zig build test -Dnative=true
zig build test -Dtls=true
zig build test -Dhttp2=true
zig build test -Dnative=true -Dtls=true -Doptimize=ReleaseFast
zig build native-bench -Dnative=true -Dtls=true -Doptimize=ReleaseFast -j1
zig build native-test -Dwebsocket=true
```

With all options off, the core package and the bounded memory reference retain their package and link behavior. `-Dnative=true` adds the `zicomm_native` package module for Linux libc sockets, with separate `tcp` and `ipc` entry points. `-Dtls=true` adds `zicomm_tls`, linking system OpenSSL only for consumers of that module. A package consumer selects the desired option when declaring its Zig build dependency and imports that module independently of `zicomm`. TLS requires target-compatible OpenSSL 3.5 or newer 3.x development headers and `pkg-config` metadata for `ssl` and `crypto`. The TLS test and benchmark steps additionally require a POSIX shell and `openssl` CLI. Selection on a non-Linux target fails at build configuration. The build performs no dependency downloads.

The qualified Linux host ran kernel `7.0.0-38-generic` and Ubuntu libc `2.43-2ubuntu2.7` on x86_64. TLS linked OpenSSL `3.5.5-1ubuntu3.7`, the Ubuntu package with security backports. Its shared objects occupied approximately 1.1 MB for libssl and 6.4 MB for libcrypto on this host. OpenSSL 3.5 is an Apache-2.0-licensed LTS line. The host provides a maintained security-patched package. The repository bundles no library binaries, private keys, or certificate material. Tests generate short-lived credentials in the local build cache. [OpenSSL support policy](https://www.openssl-library.org/policies/releasestrat/) · [OpenSSL license](https://github.com/openssl/openssl/blob/openssl-3.5/LICENSE.txt)

## Capabilities and qualification status

Ordered, reliable, duplex byte delivery is required for every adopted adapter. Authenticated ingress remains a host policy decision. `transport.PeerSecurity` describes the selected connection's current verification state. A protocol label carries no authorization.

| Engine | Implementation and platform status | I/O and closure | Security and mapping |
| --- | --- | --- | --- |
| TCP | Linux kernel TCP through libc, real loopback qualified | Nonblocking per-call prefixes, would-block, EOF, send half-close, abortive failure, close | Unverified. One connected socket per Zicomm session. [RFC 9293](https://www.rfc-editor.org/rfc/rfc9293.html) |
| Unix IPC | Linux filesystem Unix stream socket, native connection and permission checks qualified | Same native stream operations and independent send shutdown | Unverified. Establish filesystem permissions and verify peer credentials if required before admitting ingress. |
| TLS | Linux OpenSSL 3.5.5 vendor build, real mutually authenticated TLS 1.3 qualified | Bounded staged nonblocking steps, explicit ciphertext drain, close-notify vs truncation | Both roles verify the configured DNS certificate identity and trust chain. One TLS byte stream per session. [OpenSSL nonblocking guide](https://docs.openssl.org/3.5/man7/ossl-guide-tls-client-non-block/) |
| QUIC | Deferred. MsQuic v2.6.4 evaluated, local SDK absent | Callback-driven send release, receive credit, more than one native stream available | One native bidirectional stream per session when qualified. OpenSSL 3.5 QUIC is an established alternative, but its event and release integration is also unqualified. [MsQuic stream ownership](https://microsoft.github.io/msquic/msquicdocs/docs/Streams.html) · [OpenSSL 3.5 QUIC](https://openssl-library.org/post/2025-04-08-openssl-35-final-release/) |
| WebSocket | Linux real WS and WSS qualification. macOS target enabled with runtime unverified. | Callback-serviced bounded staging, exact partial progress, full-connection close | Binary payload mapping, exact endpoint and subprotocol, mutual TLS 1.3 for WSS. [WebSocket integration](#websocket-and-wss) |
| HTTP/2 | Linux implementation and native loopback qualification | Partial DATA exchange, flow control and END_STREAM | Mutually verified TLS with ALPN and one CONNECT stream per session |
| Memory | Bounded in-memory reference, natively tested | Bounded, synchronous, caller-owned rings | Explicit trusted fixture. |

## Ownership and host scheduling

The host creates, connects, or accepts a socket and passes its descriptor to the corresponding adoption function. Successful adoption transfers the descriptor. A rejected adoption leaves it with the caller. Keep the owner object stable, bind one `Adapter`, and use adapter close once bound. Before binding, use engine deinit for cleanup. Socket adoption checks connection state, family, and expected stream protocol. Native Linux I/O applies per-call nonblocking behavior, and sends suppress SIGPIPE without changing process signal policy. Kernel socket buffers belong to the kernel and are controlled by host socket settings, not an application queue. Native progress releases the caller's buffer at syscall return. Bytes accepted locally do not establish peer receipt.

TLS adoption takes explicit trust-anchor and local certificate-chain and key paths and an expected peer DNS identity for each role. It verifies the certificate SAN, with wildcard and common-name fallback disabled. A host drives `handshake` to verified readiness under its connection deadline before binding an adapter. No protocol plaintext is exposed while handshaking. Application identity and authorization remain external. This configuration does not supply a revocation policy or certificate provisioning service.

On TLS writes, OpenSSL receives only a private bounded staging buffer. If it requests retry, `write` returns would-block with no reported progress. Reoffer the same unchanged prefix. Successful `write` accepts that prefix into the TLS driver and releases the caller's borrow, with ciphertext still possibly pending. The host drives `flush` when there are queued bytes, even when no additional frames are due. `has_pending_ciphertext` helps select interest. Each pump call moves at most one contiguous ciphertext prefix in each socket direction. Keep the connection on one serialized owner, use readiness or bounded host scheduling, and apply deadlines rather than spinning. A fatal flush error requires explicit transport and protocol failure handling even if prior bytes were accepted.

Per connection the TLS wrapper reserves two 16 KiB plaintext staging areas and configures two 32 KiB BIO pair buffers. The kernel and OpenSSL also maintain internal state and buffers. No whole-library memory bound is claimed. TLS write shutdown sends close-notify and drains pending ciphertext without waiting for peer receipt. A valid peer close-notify produces read EOF. Bare TCP EOF during TLS is a truncation failure. Close releases library handles and the socket and does not erase outstanding egress obligations.

The memory cursor, session, and stream contracts are unchanged. One Zicomm session uses one transport byte stream. The native HTTP/2 stream has its own identity. A future QUIC integration will also use a separate carrier stream identity. A future callback bridge must transfer or copy into bounded adapter-owned storage before reporting synchronous acceptance, and hold every native borrow until the engine explicitly releases it.


## HTTP/2 CONNECT

Select `-Dhttp2=true` and import `zicomm_http2`. Install nghttp2 development headers with `mem_send2` and `mem_recv2`, the `libnghttp2` pkg-config entry, and the OpenSSL headers described above. Linux qualification used nghttp2 1.68.0 and OpenSSL 3.5.5.

Establish native TLS with `require_h2 = true`, verify the configured peer, and authorize it for the endpoint before adoption. `Tunnel.init` takes TLS ownership on success. The server matches the CONNECT authority exactly and accepts one CONNECT stream for the session. Drive `Tunnel.step` under one host owner and bind the adapter only after readiness. The request and response DATA directions progress independently.

The driver stages up to 16 KiB of writes and budgets 128 KiB for unread and delivered-but-uncredited receive bytes. Preserve unread suffixes and withhold `Tunnel.credit` for pending or accepted frames until settlement. Credit the exact framed byte count. Drive `shutdown_write` until staged output drains and END_STREAM is sent. Peer END_STREAM becomes EOF after buffered input drains. Reset, GOAWAY, and premature lower-stream termination are terminal. Handle outstanding committed egress explicitly on failure. Direct Linux loopback is qualified. Intermediaries and external HTTP/2 stacks remain unverified.

## WebSocket and WSS

Select `-Dwebsocket=true` and import `zicomm_websocket`. The build needs libwebsockets with built-in polling, client and server roles, HTTP/1.1, WebSocket, and OpenSSL, plus pkg-config entries for `libwebsockets`, `ssl`, and `crypto`. Linux qualification used libwebsockets 4.3.5. On macOS, use an OpenSSL-backed libwebsockets build, `pkgconf`, and a native SDK. Native macOS execution is unverified.

The listener binds IPv4 loopback and accepts one connection per listener lifetime. Plain WS is limited to trusted IPv4 loopback. WSS requires TLS 1.3, explicit trust anchors, and mutual verification of configured peer DNS SANs. The listener checks the configured path (default `/zicomm`) and both roles require `zicomm.v1`. Binary payloads form an ordered byte stream across messages and continuation fragments. Text fails the connection.

One host owner drives `step`, binds the adapter once ready, and keeps connection storage and configuration strings live through destruction. Each direction has one 4 KiB staging slot. On write backpressure, retry the same prefix until library writable confirmation and buffer drain report progress. On receive, credit bytes copied into incomplete assembly and withhold credit for a pending or accepted frame until settlement. This lets frames larger than one staging slot progress. Library and kernel buffering are separate.

Close is connection-wide. Drain receive credit and write progress before `begin_close`, then keep servicing the connection. A peer close becomes EOF after input drains. An unexpected termination is a failure. Local completion is reported as `WebSocketLocalClose`, and this adapter exposes no separate TLS close-notify result. Use `deinit` before binding and `Adapter.close` afterward.
