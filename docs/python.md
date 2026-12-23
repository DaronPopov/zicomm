# CPython integration

The extension targets CPython 3.15 and Zicomm C ABI 1.1.0. One `abi3t` binary supports both 3.15 builds. It compiles under `Py_TARGET_ABI3T=0x030f0000` with opaque Python objects, uses Python's ABI check through the module slot, and declares `Py_MOD_GIL_NOT_USED`. On Linux, qualification checked all imported Python symbols against the CPython 3.15.0 Stable ABI manifest. Isolated subprocesses verified that the GIL stayed disabled on free-threaded CPython and enabled on conventional CPython. [CPython Stable ABI](https://docs.python.org/3.15/c-api/stable.html) · [Free-threaded extension guidance](https://docs.python.org/3.15/howto/free-threading-extensions.html) · [CPython 3.15.0 symbol manifest](https://github.com/python/cpython/blob/v3.15.0/Misc/stable_abi.toml)

## Binary installation

See the [quickstart](../README.md#install) for local uv and pip commands. The release wheel targets CPython 3.15 on Linux x86-64. It carries a Linux platform tag with no manylinux compatibility guarantee. For a pip source installation, run `python -m pip install ./zicomm-1.0.0rc1.tar.gz` in a clean 3.15 environment with the build tools below.

## Install with uv

Run the source commands from the repository root, which is the Python project directory. Install Zig **0.16.0** on PATH and a native POSIX C11 toolchain first. uv uses an isolated PEP 517 build with scikit-build-core 1.1.2 and CMake 4.4.5. CMake invokes Zig's static core build automatically.

```sh
uv venv --python 3.15t
uv pip install .
# Alternatively, let uv manage the project environment.
uv sync --python 3.15t

# Build an sdist and a wheel in dist/.
uv build --python 3.15t
```

Use `3.15` instead of `3.15t` for the conventional interpreter. A wheel install needs an appropriate CPython runtime and native platform, with no Zig, compiler, or separately installed Zicomm library.

| Build interpreter | Wheel ABI tag | Conventional CPython 3.15 | Free-threaded CPython 3.15 |
| --- | --- | --- | --- |
| Free-threaded | `cp315-abi3.abi3t` | Yes | Yes |
| Conventional | `cp315-abi3` | Yes | No |

Both builds use the same opaque-object API and `_native.abi3t.so` suffix. The backend assigns the wheel tags. Use a recent uv release with PEP 803 support. The Linux x86_64 wheels were tested with uv 0.13.1. They retain the `linux_x86_64` platform tag and were audited with auditwheel. The arm64 macOS source configuration requires a matching native SDK and interpreter. Native macOS wheels remain unverified. [PEP 803 wheel tags](https://peps.python.org/pep-0803/#the-abi3t-wheel-and-filename-tags) · [scikit-build-core stable ABI configuration](https://scikit-build.org/SIMPLE-Py/stable-abi/)

For qualification, build a separate developer wheel with the private ABI lifecycle hook. Keep it out of the distribution directory.

```sh
work=$(mktemp -d)
uv build --wheel --python 3.15t --out-dir "$work" \
  --config-setting=cmake.define.ZICOMM_TEST_HOOKS=ON

for version in 3.15t 3.15; do
    uv venv --python "$version" "$work/env-$version"
    uv pip install --python "$work/env-$version/bin/python" "$work"/*.whl
    "$work/env-$version/bin/python" -I -B -X dev -c '
import sys, unittest
suite = unittest.defaultTestLoader.discover(sys.argv[1])
raise SystemExit(not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful())
' "$PWD/python/tests"
done
```

The developer-only hook drives the real ABI through commit, partial feed, pending admission, borrow and settlement, including explicit committed-frame failure. Python output storage is reserved before commitment.

If a source build cannot find Zig, check `zig version` and PATH in the shell running uv. Use `--python 3.15t` and rebuild the wheel if a conventional-only tag is rejected by free-threaded CPython. If native loading fails, verify the wheel's architecture and operating system against the target runtime.

## Public API

```python
import zicomm

session = zicomm.Session(capacity=8)
try:
    stream = session.open_stream()
    try:
        encoded = zicomm.encode(stream_id=stream.id, sequence=0, payload=b"hello")
        assert zicomm.decode(encoded)["payload"] == b"hello"
    finally:
        stream.close()
finally:
    session.close()
```

`Session` accepts capacities from 1 through 65,536. `open_stream()` assigns increasing nonzero wire IDs. Closing a stream frees registry capacity and invalidates its token. `Stream.id` checks that the token still resolves. Both close methods are idempotent, and session close retires remaining streams. A stream holds a strong reference to its parent. Dropping a stream wrapper leaves its registry entry owned by the session. When the last session reference goes away, native deallocation releases the backing.

`encode` emits a DATA frame with zero flags. Both framing functions take immutable `bytes` and return Python-owned data. `decode` returns a dictionary with `stream_id`, `sequence`, `kind`, `flags` and `payload`. The framing functions are stateless, so calls leave session sequences unchanged.

`InvalidStateError`, `CapacityError` and `SequenceError` derive from `ZicommError`. Invalid Python arguments or frames raise built-in exceptions such as `TypeError`, `ValueError` and `OverflowError`.

## Ownership and platforms

Each session owns aligned backing and bounded bookkeeping for registered streams. A session-local mutex serializes its C ABI operations, including operations on child streams. Callers can use a session from different Python threads without a transfer API. Independent sessions have separate locks. The explicit prepared-commit method reserves its output bytes under the mutex before commitment. Python exceptions are translated after releasing the mutex.

Both CPython 3.15.0 runtimes passed the Linux x86_64 tests. The Zicomm arm64 macOS library cross-build passed, with macOS extension compilation and execution unverified. Subinterpreter support is unqualified. See the [native ABI guide](abi.md) for the host trust boundary and transport ownership contracts.

## Trusted loopback TCP

Use numeric loopback addresses such as `127.0.0.1` or `::1`. Use this API only with a trusted local peer. A loopback address alone does not authenticate another process.

```python
with zicomm.connect("127.0.0.1", 9000, timeout=5) as connection:
    stream = connection.open_stream()
    stream.send(b"hello")
    response = stream.recv()
    stream.close()
```

```python
async with zicomm.connect_async("127.0.0.1", 9000) as connection:
    stream = await connection.open_stream()
    await stream.send(b"hello")
    response = await stream.recv()
    stream.close()
```

For a server, accept a socket with the standard library and pass it to `adopt_socket` or `adopt_socket_async`. Adoption takes ownership on success. Use a blocking socket for the synchronous form and a nonblocking socket for asyncio. Both endpoints explicitly register streams in the same order before exchanging frames. The network layer adds no negotiation messages. A synchronous connection belongs to its creating thread. An async connection belongs to its entering task. Each endpoint alternates calls under one owner. Parallelize across independently owned connections.

Each `send(bytes)` commits one DATA frame of at most 64 KiB. Repeat sends to stream a larger transfer. Each `recv()` returns one frame payload or `None` at clean EOF. The application tracks its transfer length or finish condition. Receive on the connection instead of a single stream to get the next `(stream_id, payload)`. If a different stream has the pending frame, the targeted receive raises `BackpressureError` with its `stream_id`. Consume that frame to resume. No queue accumulates frames for unattended streams.

Socket writes settle only after the kernel accepts the entire committed frame. A send error or cancellation after commitment closes the connection and explicitly fails the native egress obligation. Cancellation at the pre-commit checkpoint leaves the sequence available. Cancellation while waiting in receive closes the connection because socket progress can race with task cancellation. Truncated EOF and socket errors raise `TransportError`. Native sequencing errors remain `SequenceError`. Context managers release the socket and native state.

On the Linux x86_64 qualification host, the earlier capacity-one TCP benchmark used **131,824 bytes** of C-side storage, including session, registry and both frame workspaces. Python retains at most a 16 KiB socket chunk and a single 65,560-byte outbound copy. The receive method returns one Python-owned payload of at most 64 KiB. Allocation overhead, socket buffers and payloads retained by the application add to process memory. The extension handles all framing, sequencing, admission and settlement through ABI 1.1.0.

Both CPython 3.15.0 runtimes passed the networking suite on Linux. The GIL stayed disabled on the free-threaded runtime. Native macOS networking remains unverified. See the [benchmark results and methodology](performance.md#python-tcp-scaling-and-backpressure).

## Authenticated TLS 1.3

TLS uses CPython's standard-library `ssl` provider. The wheel adds no TLS library dependency of its own. The interpreter still needs a TLS 1.3-capable provider, such as the OpenSSL bundled with the qualified CPython builds. The OpenSSL 3.5 CLI is used only to generate ephemeral test certificates.

The examples use a server certificate with DNS SAN `server.test` and a client certificate for `client.test`. Share the imports and context factory between the scripts and start the server first. Configure a role-specific context with `CERT_REQUIRED`, an explicitly loaded deployment CA, and minimum and maximum versions set to TLS 1.3. Clients require hostname verification through the certificate subject alternative name (SAN). Load the endpoint certificate and private key into each context. The server verifies a client certificate during the initial TLS handshake.

```python
import socket
import ssl
import zicomm

def tls_context(server, certificate, key, ca_file):
    context = ssl.SSLContext(
        ssl.PROTOCOL_TLS_SERVER if server else ssl.PROTOCOL_TLS_CLIENT
    )
    context.verify_mode = ssl.CERT_REQUIRED
    context.hostname_checks_common_name = False
    context.minimum_version = context.maximum_version = ssl.TLSVersion.TLSv1_3
    context.load_verify_locations(cafile=ca_file)
    context.load_cert_chain(certificate, key)
    return context

client = tls_context(False, "client.pem", "client-key.pem", "ca.pem")
with zicomm.connect_tls("127.0.0.1", 9443, ssl_context=client,
                        server_hostname="server.test") as conn:
    print(conn.peer_identity.fingerprint_sha256)
    stream = conn.open_stream()
    stream.send(b"hello")
    reply = stream.recv()
```

The peer accepts TCP with the standard library and passes the connected socket to Zicomm. For example, the synchronous server can echo one frame:

```python
server = tls_context(True, "server.pem", "server-key.pem", "ca.pem")
with socket.create_server(("127.0.0.1", 9443)) as listener:
    raw, _ = listener.accept()
    with raw, zicomm.adopt_tls_socket(raw, ssl_context=server) as conn:
        stream = conn.open_stream()
        stream.send(stream.recv())
```

With asyncio, enter `async with zicomm.connect_tls_async(..., ssl_context=client)`. On the server, use `loop.sock_accept` on a nonblocking listener and enter `async with await zicomm.adopt_tls_socket_async(raw, ssl_context=server)` with the accepted socket nonblocking. Await stream operations as with plaintext. Both peers still register streams explicitly. The plaintext functions remain restricted to trusted loopback.

`PeerIdentity` is an immutable snapshot of the locally verified certificate's SHA-256 fingerprint and SANs, TLS version, and cipher. It carries no application authorization. Configure and replace contexts outside active connections. Use a new context for future connections after certificate or trust rotation. Zicomm checks visible context policy and the negotiated connection, including the presence of loaded CA certificates. CPython cannot inspect the configured local certificate or distinguish which source supplied loaded trust anchors. The caller supplies both intentionally and keeps the context configuration unchanged during use. TLS 1.3 does not give a client a positive acknowledgement that the remote server requested or accepted its certificate before the client's handshake returns. Both peers must enforce the mutual policy. The server allocates no native session on authentication failure. Client-side alerts can arrive during the next I/O operation. [Python SSL contexts and certificate validation](https://docs.python.org/3.15/library/ssl.html)

TCP connection and TLS handshake timeouts default to 10 seconds, and graceful shutdown to 5 seconds. All are configurable and finite. The synchronous connection timeout applies per address attempt and leaves OS DNS resolution outside the socket timeout. Asyncio applies one connection timeout to resolution and TCP connection and a separate timeout to the TLS handshake. Asyncio context exit performs graceful TLS shutdown on normal completion. Its immediate `close()` aborts the transport. The synchronous form waits for TLS shutdown on normal close. Both reject a bare TCP EOF as a clean TLS shutdown.

Synchronous writes handle partial TLS acceptance. Asyncio writes one committed frame, then waits for `drain()` with a near-zero TLS transport watermark. Settlement means local handoff through the transport. The TLS backend or kernel may still own ciphertext, and the peer application has supplied no acknowledgement. An ambiguous, failed, or cancelled post-commit write closes the transport and explicitly fails the native obligation. Receive cancellation also closes the connection. The native frame window is unchanged. Asyncio adds a flow-controlled stream reader. Its threshold can be exceeded by a delivery callback, and TLS and socket memory have separate buffering. [Asyncio stream flow control](https://docs.python.org/3.15/library/asyncio-stream.html)

Both CPython 3.15.0 Linux builds were qualified. The macOS arm64 Zig core cross-built and native TLS execution remains unverified.


## Guarded Python operations

Calls on existing connections use trusted-host mode until the owner calls `configure_policy`. Thereafter, stream admission, send commitment, and receive acceptance all use native guards. `configure_policy(None)` keeps guarded mode active and denies new mutations with `MISSING_POLICY`. Replace a policy from the same thread or task owner. Policy storage is immutable and retained while native calls use it.

```python
policy = zicomm.Policy(revision=1, rules=[
    zicomm.Rule("server.test", operation, zicomm.Effect.ALLOW)
    for operation in zicomm.Operation
])
with zicomm.connect_tls("127.0.0.1", 9443, ssl_context=client,
                        server_hostname="server.test") as conn:
    print(conn.evidence.identity().dns_name)
    conn.configure_policy(policy)
    stream = conn.open_stream()
    stream.send(b"hello")
    reply = stream.recv()
```

The client uses the actual connection's verified hostname and requires an exact ASCII DNS SAN match. Set `peer_dns_name="client.test"` on server adoption to match an expected name against the chain-verified client certificate. A server that omits this argument has no DNS attestation. IP, wildcard, and fingerprint identities do not produce verified DNS evidence. The legacy `peer_identity` certificate summary stays available. A known transport failure fences new guarded operations. An error that the socket has yet to report remains an I/O failure the host must handle.

`Policy.authorize(evidence, operation)` returns an `AuthorizationDecision` containing the revision and denial reason. `AuthorizationError.status` compares with `Denial` values. The connection helpers explicitly cancel unpublished preparation on send denial. Receive denial leaves the frame pending. Publish a different policy and retry only if the connection and stream remain valid, or use `connection.abandon_pending()` to abandon the frame and close the carrier.

For custom trusted scheduling, initialize coordinators with `Session.start_frames()`. Pass `evidence.snapshot(policy)` to `Session.open_stream_guarded(snapshot)`, `Session.commit_prepared(snapshot)`, or `Session.accept_pending(size, snapshot)`. `Evidence` can be constructed by the application and must come from its trusted verification path. Leave the snapshot argument out of commitment or acceptance only on the trusted-host path. `Stream.prepare(payload)` copies the payload. `Session.cancel_prepared()` discards unpublished work, and `Session.finish_send(delivered)` explicitly resolves committed work. `Session.feed(data, offset)` returns the consumed prefix and pending stream ID and size. `accept_pending` returns a Python-owned copy and leaves the native acceptance live until `settle_receive()`. `abandon_pending()` terminates parsing of unaccepted work. `Session.fail()` fences new native work and permits cleanup through the original ABI.

The wheel uses standard-library TCP and TLS for sync and async connections. `transport_capabilities` reports native build flags. Optional Zig TCP and Unix, OpenSSL TLS, HTTP/2, WS and WSS adapters have separate construction and ownership APIs and are outside this bridge. The native memory carrier remains an internal fixture.

Earlier tests qualified installed wheels on Ubuntu 26.04.1 LTS x86_64 with Zig 0.16.0, GCC 15.2.0, uv 0.13.1, CPython 3.15.0 and 3.15.0 free-threaded, and bundled OpenSSL 3.5.9. The dual-tag wheel built from the source distribution and passed 44 public tests on each runtime. Its developer variant passed all 46 tests, including the two private lifecycle probes. The conventional-only wheel also passed all 44 public tests on CPython 3.15.0. The GIL stayed disabled on the free-threaded build. Native macOS and Windows execution were outside this qualification.
