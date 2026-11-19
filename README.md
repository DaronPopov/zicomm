# Zicomm

Zicomm is a Zig project for a planned transport-agnostic, binary, encrypted communication protocol for AI agents and other applications. The Zig library encodes and decodes complete binary frames and assembles frames incrementally in caller-provided storage. It also enforces independent send and receive ordering for each logical stream and manages stream lifetimes in a bounded session registry. The inbound coordinator provides explicit acceptance and settlement over a bounded receiver. Outbound egress stages and explicitly commits frames before lending immutable bytes for host handoff. A transport adapter contract and bounded in-memory reference link qualify ordered byte delivery and partial I/O. Feed it only trusted bytes or input already authenticated and integrity-checked by an external boundary.

## Build

Use Zig 0.16.0. The default build has no third-party dependencies. Linux is the native qualification platform, and macOS is a portability target for WebSocket. Windows is outside the current target scope.

```sh
zig build
zig build test
```

Both commands compile and execute the same baseline suite using one test artifact and configuration. The suite covers module imports, public type contracts, exact wire vectors, round trips, receive chunk boundaries, ingress backpressure and settlement, stream ordering, session lifecycle and handle reuse, bounds, and malformed inputs.

## Design

- [Transport adapter contract](docs/architecture.md#transport-adapter-contract)
- [Ordered outbound egress](docs/architecture.md#ordered-outbound-egress)
- [Trusted-input ingress](docs/architecture.md#trusted-input-ingress)
- [Session lifecycle](docs/session-lifecycle.md)
- [Stream lifecycle](docs/stream-lifecycle.md)
- [Wire format](docs/wire-format.md)
- [Architecture](docs/architecture.md)
- [Module boundaries](docs/module-boundaries.md)
- [Foundational types](docs/types.md)
- [ABI](docs/abi.md)
- [Roadmap](docs/roadmap.md)

## Performance and stress

```sh
zig build bench -Doptimize=ReleaseFast
zig build stress -Doptimize=ReleaseFast
```

Optional qualification runs separately from the correctness suite. The benchmark is serial. Stress runs independent fixtures on up to sixteen joined workers. See the [harness commands](docs/test-harness.md) and [performance methodology](docs/performance.md).

Use `-- --json` for raw samples and `-- --extended` for longer measurements. Stress supports readiness and workload controls for comparing scheduling and harness overhead.

Linux TCP, Unix-domain stream sockets, and mutually authenticated TLS 1.3 are optional. Enable native socket qualification with `-Dnative=true` and OpenSSL qualification with `-Dtls=true`. The default build retains the bounded memory reference. See the [native transport setup and qualification matrix](docs/native-transports.md).

On Linux, `-Dhttp2=true` selects the optional nghttp2 CONNECT adapter over mutually authenticated TLS. See [HTTP/2 setup and ownership](docs/http2.md) and the [native transport capability matrix](docs/native-transports.md).

On Linux and macOS, `-Dwebsocket=true` selects the optional libwebsockets adapter for trusted loopback WS and mutually authenticated WSS. See [WebSocket setup, security and qualification](docs/websocket.md).

Install the static library, shared library and C11/C++ public header with `zig build native-library`. See the [native library integration guide](docs/abi.md) for linking and ownership, and run `zig build abi-test` to qualify the installed artifacts.

CPython 3.15 users can run `uv sync --python 3.15t` from the repository root to build and install the extension. See the [Python installation and ownership guide](docs/python.md).
