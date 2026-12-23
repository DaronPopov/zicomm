# Zicomm

## Install with uv

From the repository root, with [uv](https://docs.astral.sh/uv/), Zig **0.16.0** on PATH, and a C11 toolchain:

```sh
uv sync --python 3.15t
uv run python -c 'import zicomm'
```

Use `--python 3.15` for conventional CPython. To install into an existing uv environment, run `uv pip install .`. uv builds the native extension automatically. A compatible prebuilt wheel includes the Zig core and installs without Zig or a separate Zicomm library. Linux x86_64 is qualified. Native macOS arm64 execution remains unverified. [Installation and wheel compatibility](docs/python.md#install-with-uv)

## What Zicomm does

Zicomm is a transport-independent binary communication library for applications and agents. It frames binary payloads, multiplexes logical streams over one ordered byte connection, and enforces independent sequence order in each direction of each stream. The Zig core uses bounded session and frame storage with explicit admission and settlement.

- **Python** provides synchronous and asyncio connections using the same native engine. Use plaintext TCP with trusted loopback peers and mutually authenticated TLS 1.3 for authenticated connections.
- **Bun** calls the native ABI from TypeScript with caller-owned buffers and bounded sessions. [Build and examples](docs/bun.md)
- **Zig and C** expose the protocol core separately from transport I/O. Optional Zig adapters provide TCP, Unix-domain sockets, TLS, HTTP/2, WebSocket, and WSS.
- **Streaming** uses frames with up to 64 KiB of payload. Send additional frames to transfer larger data incrementally.

TLS authenticates transport peers. The host controls application authorization and scheduling.

## Try framing

```python
import zicomm

frame = zicomm.encode(stream_id=1, sequence=0, payload=b"hello")
assert zicomm.decode(frame)["payload"] == b"hello"
```

For network exchange, see the [Python client and server examples](docs/python.md#trusted-loopback-tcp) and [mutual TLS setup](docs/python.md#authenticated-tls-13).

## Documentation

- [Python integration](docs/python.md)
- [Architecture and protocol layers](docs/architecture.md)
- [Wire format](docs/wire-format.md)
- [Native C ABI](docs/abi.md)
- [Native transports](docs/native-transports.md)
- [Testing and performance](docs/test-harness.md)
- [Complete documentation index](docs/README.md)
