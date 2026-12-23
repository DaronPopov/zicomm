# B02 ownership and use

Linux x86-64, glibc, Bun 1.5.0. Run the build commands in [B02](B02.md) first. See [Bun FFI](https://bun.com/docs/runtime/ffi), [Bun TCP](https://bun.com/docs/runtime/networking/tcp) and the [Zicomm ABI](../docs/abi.md). The private C library trusts the binding to supply accessible, correctly typed memory. Use ordinary attached local Uint8Arrays and trusted code. Only trusted loopback data is qualified.

```ts
import {Native,Codec} from "./native"
const bytes = new Uint8Array([42])
const wire = new Uint8Array(25)
const codec = new Codec()
codec.encode(1, 0n, bytes, wire)
if (codec.decode(wire) !== 0n) throw Error("sequence")

using s = new Native(8)
s.send(1, bytes)
s.local(true)
s.sent()
const dest = new Uint8Array(s.length)
s.read(dest)
s.settle()
s.finish()
```

* Codec reuses aligned header, result and length storage. Encode writes into caller storage. Decode consumes exactly the written range, returns bigint sequence and exposes the last successful metadata. Access payload in the caller's original wire at offset 24. The decoded address word is cleared. Preserve the wire while using it. Use the returned length to slice oversized output. A pool holds 1–128 slots. Its generation check rejects duplicate or stale release. Callers must stop using slot references before return. The pool does not revoke JS aliases.
* Native creates one C host with two fixed scratch arrays and three separately aligned ABI allocations sized by the native requirements functions. Alignment is checked on creation. Registration opens consecutive IDs 1 through capacity, up to 128. Tokens stay inside the owning session. One serialized owner per instance. Workers create independent sessions. No JS pointer is stored across calls. Code stays loaded for process lifetime.
* Prepare snapshots bytes. Cancel is valid before commitment only. Send combines prepare and commit. The committed native bytes stay private and unchanged. Wire copies into a reusable caller destination, which the transport owner must keep immutable through handoff. Retain the offset on short writes, resume on drain and call sent once after the last byte. Close with failure on disconnect. Local feeds committed bytes directly to the same host's receive side and requires a complete boundary.
* Feed offers at most 65,560 bytes, returns consumed count and by default admits a complete frame. Preserve the suffix. When active, inspect metadata or read into a destination before settlement. No raw native view can escape. Settle once. Finish checks clean EOF. The granular benchmark uses separate admission on known complete input. After protocol failure discard the connection. No automatic recovery or replay.
* Use explicit close or using. Disposal cancels preparation, fails outstanding output, settles internally held input, releases both coordinators, retires streams, verifies stale tokens and releases the session before freeing backing. The wrapper invalidates the handle before teardown. Unexpected release errors surface and can leak backing. GC is never the resource manager.
* Reference implements the same exercised DATA workload with a bounded map, object identity keys, increasing IDs, separate bigint counters, prepared and committed states, incremental assembly, admission, settlement and explicit retirement. Invalid ordering terminates the path. It has no security policy layer. It serves as a behavioral control for this workload, not a replacement for the whole C API.

[Tests](test.ts) force GC during commitments and accepted frames and verify post-settlement rejection. [Native diagnostics](direct.sh) instrument C with ASan, UBSan and leak checking. The separately built Zig library and Bun runtime are outside sanitizer instrumentation.
