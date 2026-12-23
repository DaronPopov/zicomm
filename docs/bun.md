# Bun integration

The [Bun package](../bun/) calls Zicomm ABI 1.1.0 in process through `bun:ffi`. Bun manages sockets and scheduling. Zig validates ZCOM v1 frames and owns sequencing, admission and settlement. Use the unguarded APIs with trusted inputs only. The loopback example provides no authentication.

## Build and test

The desktop configuration uses Linux x86-64, glibc, Bun 1.5.0+9749a871a, Zig 0.16.0, a C11 compiler and Python 3. From the repository root, prepare the [Python extension](python.md#install-with-uv) for cross-runtime checks.

```sh
uv sync --python 3.15t
cd bun
bun run build
bun run test
bun run interop
```

The build verifies TypeScript signatures against the installed-header source, checks host layouts with C static assertions and builds the core and private bridge in `zig-out/lib`. Use `bun run qualify` for the full sequence including exhaustion, C sanitizer checks and executable compilation. `bun run bench` writes a fresh directory under `zig-out`. See [measurements and historical replay](performance.md#bun-runtime).

## Choosing an interface

Import from `bun/index.ts`. Use `bigint` for sequences and ordinary attached, disjoint Uint8Arrays for bytes. The following examples run from the package directory.

```ts
import { Codec, Session } from "./index"

const codec = new Codec()
const output = new Uint8Array(65560)
const n = codec.encode(7, 0n, new Uint8Array([42]), output)
const wire = output.subarray(0, n)
const sequence = codec.decode(wire)
console.log(codec.id, sequence, wire.subarray(24))

using session = new Session(8)
session.open(7)
const frame = session.commit(7, new Uint8Array([42]))
session.feed(frame.wire)
session.sent()
const incoming = session.accept()
session.settle()
session.retire(7)
console.log(incoming.payload)
```

* `encode` and `decode` are convenience functions for individual frames. Decode borrows a subarray. Preserve its input. `Codec` reuses metadata for DATA encoding and exposes the last decoded ID, kind and length. `Pool` manages up to 128 caller-owned slots.
* `Session` opens increasing IDs on demand and returns owned wire and payload arrays. `feed` reports consumed bytes and pending admission. Call `accept` before settlement.
* `Native` registers IDs 1 through capacity at construction. It uses the private C bridge and reusable destinations. `send` combines preparation and commit. `prepare` followed by `cancel` or `commit` exposes the individual steps. The default `feed` admits a complete frame and returns the consumed count.

```ts
import { Native } from "./index"

using session = new Native(8)
session.send(1, new Uint8Array([42]))
session.local(true)
session.sent()
const payload = new Uint8Array(session.length)
session.read(payload)
session.settle()
console.log(payload)
```

This local example forwards a commitment into the same session's receive side. For TCP, use `wire(destination)`, track short writes and call `sent()` after handoff. On receive, preserve any unconsumed suffix. Inspect metadata or call `read` while `active`, then settle before the next feed. See [ownership](architecture.md#bun-ownership) and [batch descriptors](abi.md#bun-bridge).

## TCP and packaging

Run the following in separate terminals from `bun/`, starting the client after the server prints `ready`.

```sh
bun examples/tcp.ts server 41100 8 frag
bun examples/tcp.ts client 41100 8 frag
```

The example agrees on a frame count, checks binary payloads and per-stream sequences, and closes after the last expected frame. Fragment mode limits writes to 997 bytes and feeds to 113 bytes independently of TCP packet boundaries.

For the compiled external probe, set `ZICOMM_BUN_DIR` to the absolute build directory with a trailing slash. Its `lib/` holds both libraries. `ZICOMM_LIB` overrides the direct core path. Keep the bridge and core from the same build. The [embedded probe](../bun/tests/embedded.ts) packages the core for the direct Session API. Bun materializes a shared object at runtime. The optimized Native path uses the external bridge.
