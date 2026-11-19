# CPython integration

The extension targets CPython 3.15 and Zicomm C ABI 1.0.0. One `abi3t` binary supports both 3.15 builds. It compiles under `Py_TARGET_ABI3T=0x030f0000` with opaque Python objects, uses Python's ABI check through the module slot, and declares `Py_MOD_GIL_NOT_USED`. On Linux, qualification checked all imported Python symbols against the CPython 3.15.0 Stable ABI manifest. Isolated subprocesses verified that the GIL stayed disabled on free-threaded CPython and enabled on conventional CPython. [CPython Stable ABI](https://docs.python.org/3.15/c-api/stable.html) · [Free-threaded extension guidance](https://docs.python.org/3.15/howto/free-threading-extensions.html) · [CPython 3.15.0 symbol manifest](https://github.com/python/cpython/blob/v3.15.0/Misc/stable_abi.toml)

## Local build and tests

Use Zig 0.16.0, a POSIX C11 compiler and CPython 3.15 development headers. On macOS, use a native SDK and matching CPython and Zig targets. The developer script links the installed PIC static archive and includes the public Zicomm header. It builds into a directory you choose.

```sh
work=$(mktemp -d)
zig build native-library -Doptimize=ReleaseFast --prefix "$work/abi"
python3.15t python/build_native.py "$work/abi" "$work/python" --test-hooks

for py in python3.15t python3.15; do
    "$py" -I -B -X dev -c '
import sys, unittest
sys.path.insert(0, sys.argv[1])
suite = unittest.defaultTestLoader.discover(sys.argv[2])
raise SystemExit(not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful())
' "$work/python" "$PWD/python/tests"
done
```

Omit `--test-hooks` for ordinary use. The developer-only hook drives the real ABI through commit, partial feed, pending admission, borrow and settlement, including explicit committed-frame failure. Python output storage is reserved before commitment.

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
