# Bun integration

The [Bun package](../bun/) calls Zicomm ABI 1.1.0 in process through `bun:ffi`. Bun manages sockets and scheduling. Zig validates ZCOM v1 frames and owns sequencing, admission and settlement. Use the unguarded APIs with trusted inputs only. The loopback example provides no authentication.

## Install and connect

Install the authorized tarball as shown in the [quickstart](../README.md#install). From a source checkout, run the following from `bun/` to stage an installable directory and a tarball in the repository's `dist/`. Packaging uses the locked TypeScript compiler and Bun types to emit declarations. Consumers need no build tools.

```sh
bun install --frozen-lockfile --ignore-scripts
bun run package
```

From another Bun project, run `bun add /absolute/path/to/dist/bun` or install the tarball. Both packages include the core and bridge in `lib/`. Use `import { connect } from "zicomm"`. See the [two-message exchange](../README.md#exchange-two-messages).

| Client operation | Contract |
|---|---|
| `await connect(hostname, port, capacity = 8)` | Trusted plain TCP. One owner, 1–128 streams. Use `using` or close in a finally block. |
| `open(id)` | Register a locally agreed increasing ID before traffic. No network negotiation. |
| `await send(id, bytes)` | Send one DATA frame up to 64 KiB. Returns its bigint sequence after local handoff. |
| `await recv()` | Return the next owned frame with id, seq, kind and payload across all streams. Clean EOF returns null. A truncated frame rejects. |
| `close()` | Idempotent. Cancels an outstanding operation and releases the connection. |

Serialize calls and agree on turn order. The client pauses on one unread socket callback (limit 1 MiB). Application timeouts should close the connection. A second concurrent operation rejects. Protocol and I/O errors during exchange terminate the connection. Send and receive both copy data for ownership. For pipelining or a server use the lower-level APIs and [socket example](../bun/examples/tcp.ts).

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

## Bounded TCP exchange

Use `Native.queue(arena, plan, count, capacity)` for frames already available together. Each plan row contains a stream ID, byte offset and payload length. Reserve 24 header bytes per payload. The [example](../bun/examples/tcp.ts) caps each group at 16 frames and 256 KiB. There is no fill timer. Input bytes can be reused when the call returns. The queue grows on demand to at most 1 MiB per session.

Use only a trusted plain Bun TCP socket with `session.write(socket)`. It returns the accepted byte count. Wait for `drain` after a short write and continue while `session.queued` is positive. This relies on [Bun TCP buffering rules](https://bun.com/docs/runtime/networking/tcp#buffering). A retaining writer, TLS wrapper or asynchronous sink needs its own lifetime contract. On disconnect or write error call `close(true)`. Never retry a committed prefix on a new connection without an application recovery policy.

For metadata-only consumers, `session.consume(chunk, credit)` accepts up to 1 MiB and 1–128 frames. Grant only as much credit as the consumer can accept synchronously. It settles each admission before returning. Advance by word zero, process word one rows and preserve any suffix. Use `feed`, `read` and `settle` instead when payloads are needed. The [result arrays](abi.md#bun-bridge) are reused on the next corresponding call. Inspect `outbound` or `inbound` immediately on native failure. Copy any scalar results needed later.

## TCP and packaging

Run the following in separate terminals from `bun/`, starting the client after the server prints `ready`.

```sh
bun examples/tcp.ts server 41100 8 frag
bun examples/tcp.ts client 41100 8 frag
```

The example agrees on a frame count, checks binary payloads and per-stream sequences, and closes after the last expected frame. Fragment mode limits writes to 997 bytes and feeds to 113 bytes independently of TCP packet boundaries.

For the compiled external probe, set `ZICOMM_BUN_DIR` to the absolute build directory with a trailing slash. Its `lib/` holds both libraries. `ZICOMM_LIB` overrides the direct core path. Keep the bridge and core from the same build. The [embedded probe](../bun/tests/embedded.ts) packages the core for the direct Session API. Bun materializes a shared object at runtime. The optimized Native path uses the external bridge.
