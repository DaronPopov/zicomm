# CPython integration

The extension targets CPython 3.15 and Zicomm C ABI 1.0.0. One `abi3t` binary supports both 3.15 builds. It compiles under `Py_TARGET_ABI3T=0x030f0000` with opaque Python objects, uses Python's ABI check through the module slot, and declares `Py_MOD_GIL_NOT_USED`. On Linux, qualification checked all imported Python symbols against the CPython 3.15.0 Stable ABI manifest. Isolated subprocesses verified that the GIL stayed disabled on free-threaded CPython and enabled on conventional CPython. [CPython Stable ABI](https://docs.python.org/3.15/c-api/stable.html) · [Free-threaded extension guidance](https://docs.python.org/3.15/howto/free-threading-extensions.html) · [CPython 3.15.0 symbol manifest](https://github.com/python/cpython/blob/v3.15.0/Misc/stable_abi.toml)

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

Each session owns aligned backing and bounded bookkeeping for registered streams. A session-local mutex serializes its C ABI operations, including operations on child streams. Callers can use a session from different Python threads without a transfer API. Independent sessions have separate locks. Python object creation and exception handling occur outside the mutex.

Both CPython 3.15.0 runtimes passed the Linux x86_64 tests. The Zicomm arm64 macOS library cross-build passed, with macOS extension compilation and execution unverified. Python transport drivers, packaging and subinterpreter support are outside this pass. See the [native ABI guide](abi.md) for the host trust boundary and transport ownership contracts.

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

On the Linux x86_64 qualification host, a capacity-one endpoint used **131,824 bytes** of C-side storage, including session, registry and both frame workspaces. Python retains at most a 16 KiB socket chunk and a single 65,560-byte outbound copy. The receive method returns one Python-owned payload of at most 64 KiB. Allocation overhead, socket buffers and payloads retained by the application add to process memory. The extension handles all framing, sequencing, admission and settlement through ABI 1.0.0.

Both CPython 3.15.0 runtimes passed the networking suite on Linux. The GIL stayed disabled on the free-threaded runtime. Native macOS networking remains unverified. See the [benchmark results and methodology](performance.md#pass-20-python-loopback).
