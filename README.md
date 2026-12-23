# Zicomm

Zicomm is a native library for exchanging bounded binary frames over an ordered byte stream. It gives Zig, C, C++, Python and Bun applications the same ZCOM v1 wire format, per-stream directional sequences and explicit rules for accepting and releasing frames.

Use it when different runtimes need to share a connection across logical streams and control memory use under backpressure. Applications agree on stream IDs, payload encoding and completion rules. Zicomm does not provide RPC, persistence, retransmission or independent network flow control per logical stream. A stalled TCP connection can delay every stream.

## Install

Private release candidate **1.0.0-rc.1**. Python spells this version `1.0.0rc1`. The tested desktop ran Ubuntu 26.04.1, Linux x86-64 and glibc 2.43. Use the authorized local artifacts below. No registry download is required for Zicomm.

| Interface | Qualification | Requirements |
|---|---|---|
| Zig | Tested on Linux x86-64 | Zig 0.16.0, optional [transport dependencies](docs/native-transports.md) |
| C and C++ | Tested static and shared | C11 or C++11 and the installed [header and libraries](docs/abi.md) |
| Python sync and asyncio | Tested on both CPython 3.15 builds | Compatible Linux wheel or Zig and a C11 toolchain for source builds |
| Bun and TypeScript | Tested on Bun 1.5.0+9749a871a | Linux x64 glibc package with both shared objects |
| macOS arm64 | Earlier core ABI cross-build only | Execution unverified, Python source configuration experimental |
| Other targets | Unsupported in this release | No Windows, musl or other architecture binaries qualified |

From a clean project directory containing the wheel and Bun tarball, install either binding as needed. The wheel includes the native core. Bun locates its libraries inside the installed package.

```sh
uv venv --python 3.15t
uv pip install ./zicomm-1.0.0rc1-*.whl
bun add ./zicomm-1.0.0-rc.1.tgz
```

With an active CPython 3.15 environment and current pip, use `python -m pip install ./zicomm-1.0.0rc1-*.whl`. For source builds see [Python](docs/python.md), [Bun](docs/bun.md) and [Zig and C examples](examples/README.md). To upgrade, install the replacement package in a fresh environment and rebuild compiled consumers. Keep the Bun bridge and core from the same build. The C ABI remains 1.1.0.

## Exchange two messages

Save the Python server as `server.py` and start it with `.venv/bin/python server.py`. This example trusts local peers. Use an available loopback port.

```python
import socket
import zicomm

with socket.create_server(("127.0.0.1", 41100)) as listener:
    raw, _ = listener.accept()
    with zicomm.adopt_socket(raw) as connection:
        stream = connection.open_stream()
        for _ in range(2):
            data = stream.recv()
            if data is None:
                raise EOFError("client disconnected")
            stream.send(data)
```

Save the client as `client.ts` and run `bun client.ts` in a second terminal. Both peers register stream 1 before exchanging data.

```ts
import { connect } from "zicomm"
import assert from "node:assert/strict"

using connection = await connect("127.0.0.1", 41100)
connection.open(1)
for (const bytes of [new Uint8Array([0, 255]), new Uint8Array(65536)]) {
  await connection.send(1, bytes)
  const frame = await connection.recv()
  assert.equal(frame?.id, 1)
  assert.deepEqual(frame?.payload, bytes)
}
```

## Architecture and limits

The Zig core validates a 24-byte header and up to 65,536 payload bytes. A session owns stream registrations, sequence state and admission. Host transports drive partial reads and writes. The convenient clients return owned payloads. Low-level callers must keep committed bytes immutable through handoff and settle accepted frames after the last reader finishes. Local write acceptance does not establish peer receipt.

Plain TCP provides no authentication or confidentiality. TLS authenticates peers according to the configured trust policy. Application authorization remains a separate decision. See [security](docs/security.md), [ownership](docs/architecture.md) and the [wire specification](docs/wire-format.md).

## Performance

On an i7-11700 desktop, the optimized Bun path sustained about 2.5 million completed loopback exchanges/s in earlier repeated 64-byte tests with eight streams and 128 requests outstanding. The corresponding TypeScript session reference reached about 1.3 million/s. A single outstanding 64-byte request reached roughly 120,000/s. These tests consume metadata and generate equal-sized replies. They exclude arbitrary payload processing and do not predict latency or throughput for the convenience client. See [measurements and limitations](docs/performance.md).

## License and contributions

[All rights reserved](LICENSE). Separate permission is required for use and redistribution. Authorized contributors should report reproducible defects with the runtime, platform and a minimal example. Follow [repository requirements](AGENTS.md) and run the [qualification suite](docs/test-harness.md) before submitting changes. The [documentation index](docs/README.md) links the integration guides.
