# Native transports

Pass 14 implements and qualifies Linux TCP, filesystem Unix-domain stream sockets, and mutually authenticated TLS 1.3 over TCP. The ports and paths used in qualification are local. Windows core and reference builds remain available. Pass 15 adds Linux [HTTP/2 over mutually authenticated TLS](http2.md). Windows native adapters, QUIC, and WebSocket remain deferred.

## Build selection

```sh
zig build test
zig build test -Dnative=true
zig build test -Dtls=true
zig build test -Dhttp2=true
zig build test -Dnative=true -Dtls=true -Doptimize=ReleaseFast
zig build native-bench -Dnative=true -Dtls=true -Doptimize=ReleaseFast -j1
zig build harness-build test-build -Dtarget=x86_64-windows -Doptimize=ReleaseFast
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
| WebSocket | Deferred. Ubuntu libwebsockets 4.3.5 package candidate, local SDK absent | Service-thread writable callbacks and bounded staging including library prefix space. Graceful connection close. | Flatten binary payloads in order across message and fragment boundaries. Configured WSS or an external trust boundary is required. [libwebsockets source and platforms](https://github.com/warmcat/libwebsockets) · [RFC 6455](https://www.rfc-editor.org/rfc/rfc6455.html) |
| HTTP/2 | Linux implementation and native loopback qualification | Partial DATA exchange, flow control and END_STREAM | Mutually verified TLS with ALPN and one CONNECT stream per session |
| Windows named pipes | Deferred. Native Windows runtime unavailable | Would require a duplex byte-mode pipe and externally scheduled, bounded I/O. Half-close support must be established. | Configure an appropriate DACL and endpoint identity policy before admitting ingress. [Windows pipe modes](https://learn.microsoft.com/en-us/windows/win32/ipc/named-pipe-type-read-and-wait-modes) |
| Memory | Pass 13 reference retained and natively tested | Bounded, synchronous, caller-owned rings | Explicit trusted fixture. |

MsQuic is an MIT-licensed active project supporting Windows and Linux. Teardown and cancellation must preserve its buffer ownership through matching send completion. Wrapping `StreamSend` directly as synchronous acceptance of the caller's buffer would violate `Ops`. nghttp2 is MIT licensed and actively releases security fixes. Libwebsockets is primarily MIT licensed with component-specific notices and offers Linux and Windows builds. Only the optional HTTP/2 artifact adds an nghttp2 link dependency. A released version and target build alone cannot establish event admission, thread ownership, or interoperability. [MsQuic execution model](https://microsoft.github.io/msquic/msquicdocs/docs/Execution.html) · [nghttp2 security process](https://github.com/nghttp2/nghttp2/security) · [libwebsockets license](https://github.com/warmcat/libwebsockets/blob/main/LICENSE)

## Ownership and host scheduling

The host creates, connects, or accepts a socket and passes its descriptor to the corresponding adoption function. Successful adoption transfers the descriptor. A rejected adoption leaves it with the caller. Keep the owner object stable, bind one `Adapter`, and use adapter close once bound. Before binding, use engine deinit for cleanup. Socket adoption checks connection state, family, and expected stream protocol. Native Linux I/O applies per-call nonblocking behavior, and sends suppress SIGPIPE without changing process signal policy. Kernel socket buffers belong to the kernel and are controlled by host socket settings, not an application queue. Native progress releases the caller's buffer at syscall return. Bytes accepted locally do not establish peer receipt.

TLS adoption takes explicit trust-anchor and local certificate-chain and key paths and an expected peer DNS identity for each role. It verifies the certificate SAN, with wildcard and common-name fallback disabled. A host drives `handshake` to verified readiness under its connection deadline before binding an adapter. No protocol plaintext is exposed while handshaking. Application identity and authorization remain external. This configuration does not supply a revocation policy or certificate provisioning service.

On TLS writes, OpenSSL receives only a private bounded staging buffer. If it requests retry, `write` returns would-block with no reported progress. Reoffer the same unchanged prefix. Successful `write` accepts that prefix into the TLS driver and releases the caller's borrow, with ciphertext still possibly pending. The host drives `flush` when there are queued bytes, even when no additional frames are due. `has_pending_ciphertext` helps select interest. Each pump call moves at most one contiguous ciphertext prefix in each socket direction. Keep the connection on one serialized owner, use readiness or bounded host scheduling, and apply deadlines rather than spinning. A fatal flush error requires explicit transport and protocol failure handling even if prior bytes were accepted.

Per connection the TLS wrapper reserves two 16 KiB plaintext staging areas and configures two 32 KiB BIO pair buffers. The kernel and OpenSSL also maintain internal state and buffers. No whole-library memory bound is claimed. TLS write shutdown sends close-notify and drains pending ciphertext without waiting for peer receipt. A valid peer close-notify produces read EOF. Bare TCP EOF during TLS is a truncation failure. Close releases library handles and the socket and does not erase outstanding egress obligations.

The memory cursor, session, and stream contracts are unchanged. One Zicomm session uses one transport byte stream. The native HTTP/2 stream has its own identity. A future QUIC integration will also use a separate carrier stream identity. A future callback bridge must transfer or copy into bounded adapter-owned storage before reporting synchronous acceptance, and hold every native borrow until the engine explicitly releases it.

## Pass 15 dependency evaluation

| Engine | Candidate and provenance | Integration status |
| --- | --- | --- |
| HTTP/2 | Ubuntu nghttp2 1.68.0-2ubuntu0.2 and OpenSSL 3.5.5-1ubuntu3.7 | Implemented and tested over real Linux loopback using one CONNECT stream per session. See [HTTP/2](http2.md). |
| QUIC | Microsoft MsQuic v2.6.4 candidate (MIT) | Deferred. The configured package sources supplied no MsQuic SDK. A supported native SDK/build, peer verification, and tests that fence SEND_COMPLETE, received data and final callbacks are still needed. |
| WebSocket | Ubuntu libwebsockets 4.3.5-3ubuntu1.1 candidate (MIT with static-linking exception) | Deferred. Distribution packages were obtainable. Verified WSS client and server setup, bounded callback staging, writable servicing and receive pause/resume still need implementation and native qualification. |

The [MsQuic stream contract](https://microsoft.github.io/msquic/msquicdocs/docs/Streams.html) requires asynchronous ownership and completion tracking. The [libwebsockets write contract](https://libwebsockets.org/lws-api-doc-main/html/lws-write_8h.html) requires writable callbacks and library-specific buffer headroom. Neither engine is linked by the build.
