# Native C ABI

Zicomm ABI **1.1.0** exposes bounded frame encoding and decoding, session and stream lifecycle, ingress, egress, transport capability queries, and peer authorization. Its one public header is `<zicomm/zicomm.h>`. ABI version and wire version are independent. The ABI uses fixed-width integers for protocol fields and status values, and `size_t` for native memory sizes. Opaque object pointers and stream tokens are local to the process. The C header struct uses host representation. The codec reads and writes the canonical 24-byte wire header explicitly.

## Installation and linking

```sh
zig build native-library -Doptimize=ReleaseFast -Dcpu=baseline -Dstrip=true --prefix ./local
cc -std=c11 -I./local/include app.c ./local/lib/libzicomm.a -o app-static
cc -std=c11 -I./local/include app.c -L./local/lib -lzicomm \
  -Wl,-rpath,"$PWD/local/lib" -o app-shared
```

Zig 0.16.0 installs `libzicomm.a` and a major-versioned ELF `libzicomm.so` on Linux or Mach-O `libzicomm.dylib` on macOS, along with the header. The core uses the target C runtime. An ordinary compatible C or C++ compiler can link either artifact. Use the C++ compiler to link C++ applications. Linux looks up the major-versioned SONAME and macOS uses the major-versioned `@rpath` install name. Install the versioned files and symlinks together. Native Linux C11 and C++11 were qualified. macOS arm64 artifact compilation was checked from Linux, with native C and C++ execution unverified. Windows is outside scope.

`zicomm_abi_version()` returns the runtime version as major in bits 31–24, minor in bits 23–16, and patch in bits 15–0. Compare against `ZICOMM_ABI_VERSION` or check major equality and the minimum required minor. Major releases may break ABI compatibility. Minor releases may add compatible symbols or capabilities. Patch releases preserve ABI compatibility. ABI 1.1 retains the 37 symbols and public layouts of 1.0 and adds eight symbols. This policy applies to the C ABI and does not freeze Zig internals or storage sizes.

## Storage and handles

Query byte size and alignment before allocating. The session query includes its fixed-capacity stream registry. Each coordinator has an independent size/alignment query and a separate caller-owned workspace. Use C11 aligned allocation with a size rounded to the returned alignment, or another allocator that honors that alignment. A maximum-payload receiver needs `ZICOMM_MAX_PAYLOAD` bytes of scratch and a full-size sender needs `ZICOMM_MAX_FRAME` bytes. Smaller workspaces are permitted and may reject frames for capacity.

Keep all backing allocations live, stable, exclusive and disjoint. Each session supports one ingress and one egress at a time. All calls on the session and those coordinators share one serialized owner. Calls on independent sessions may execute concurrently. Raw object pointers become invalid on release, even if the allocation remains live. The caller must supply accessible, correctly typed pointers. The ABI checks null, object backing alignment, capacity and overlap among a session's live storage regions. Byte pointers can be null with length zero. Output parameter storage must be disjoint from object, scratch and input storage.

A stream token is a copyable value. Its words are opaque and have no wire representation or serialization contract. The session checks scope, lifetime, slot and generation. Supply a nonzero lifetime never reused at the same backing address while old stream tokens can exist. Wire stream IDs remain strictly increasing within each session and retirement makes old tokens stale. Finish-close and retirement assert that external uses have settled. The ABI rejects both operations while its ingress holds a pending or accepted frame for the stream or its egress has an outstanding commitment. Release coordinators and retire all streams before releasing a closed or failed session. Release never frees caller memory.

## Frame, ingress and egress

```c
#include <zicomm/zicomm.h>

zicomm_status make_frame(uint8_t *out, size_t capacity, size_t *written) {
    const uint8_t body[] = {0x41, 0x42};
    const zicomm_header header = {
        .sequence = 0, .stream_id = 1, .payload_len = sizeof body,
        .version = ZICOMM_WIRE_VERSION, .kind = ZICOMM_KIND_DATA
    };
    return zicomm_frame_encode(&header, body, sizeof body, out, capacity, written);
}
```

Decode returns a payload view borrowed from the encoded input. Keep those bytes immutable while using the view. The stateless frame API never changes stream sequences. See the [standalone C fixture](../tests/abi/consumer.c) for allocation, two independent endpoint sessions, codec, admission, sequencing, and cleanup.

For ingress, pass trusted or externally verified bytes to `zicomm_ingress_feed`. Advance the host cursor only by the consumed count and retain the suffix. A pending result can be inspected and then accepted once, after the consumer has reserved space. Acceptance commits receive order and borrows the payload. Release that view with `zicomm_ingress_settle` only after every reader has finished. Call `finish` at EOF to detect a truncated frame. Release rejects an accepted view. The host may explicitly release an incomplete or unaccepted frame when abandoning a connection.

For egress, `prepare` copies the payload into scratch without consuming a sequence. `commit` assigns sequence and lends immutable encoded bytes. Retain the write cursor on partial progress or backpressure. Call `settle` after complete handoff and native buffer release. If the handoff fails, release all readers and call `fail`. Sequence commitment survives failure. Borrowed pointers expire on settlement or explicit failure. Native acceptance does not establish peer receipt or application completion.

## Identity, policy, and guarded operations

`zicomm_evidence` pairs the live transport verification state with either unavailable evidence or the exact DNS name verified for that connection by the trusted TLS host. It carries no cryptographic proof. The owner supplies the snapshot under the same serialization boundary as the protocol operation.

| ABI 1.1 function | Ownership and result |
| --- | --- |
| `zicomm_identity_evaluate` | Borrows evidence and DNS bytes through the call. Copies an accepted name into caller-owned `zicomm_identity`. A rejection leaves it unchanged. |
| `zicomm_policy_requirements` | Writes the size and alignment to the caller's output. |
| `zicomm_policy_init` | Copies a validated table of up to 32 rules into disjoint aligned caller backing. The source table and selectors can be released after return. A failed initialization writes neither backing nor the output pointer. Keep backing live, stable and immutable through the last evaluation. No release call is required. |
| `zicomm_authorize` | Borrows the context, DNS bytes and policy through the call. Returns `OK` for a completed decision and writes its outcome and policy revision into caller storage, including for policy denial. Invalid C arguments or missing policy leave the output unchanged. |
| `zicomm_stream_open_guarded` | Borrows current context through the call. A successful check delegates to original admission and writes its generation-checked token. Denial leaves the output and registry unchanged. |
| `zicomm_egress_commit_guarded` | A successful check commits the prepared frame and lends the original wire view until settlement or explicit failure. Denial keeps the preparation and leaves the output unchanged. |
| `zicomm_ingress_accept_guarded` | A successful check accepts the pending frame and lends the original payload until settlement. Denial keeps the frame pending and leaves the output unchanged. |
| `zicomm_ingress_abandon` | Abandons an unaccepted pending frame and terminates ingress without advancing receive sequence or failing the session. Accepted borrows still require settlement. |

Authorization reports `MISSING_POLICY`, `TRANSPORT_NOT_AUTHENTICATED`, `IDENTITY_UNAVAILABLE`, `IDENTITY_INVALID`, `NO_MATCHING_RULE`, or `EXPLICIT_DENY`. Policy construction uses `CAPACITY` for insufficient storage or excess rules and `INVALID_ARGUMENT` for malformed selectors, unknown operation or effect, and zero revision. All pointer regions must be accessible for their stated lengths, with aligned objects and disjoint output and backing storage. Announce replacement policies under the existing owner and retain prior storage until readers finish. Keep unguarded ABI 1.0 mutations within the trusted host. [Security contract](security.md)

## Status values and transport boundary

| Status | Meaning |
| --- | --- |
| `OK` | Operation succeeded. Examine the ingress event when feeding. |
| `INVALID_ARGUMENT`, `CAPACITY` | Correct the input or provide sufficient backing. A receiver storage failure encountered during feed is terminal to that coordinator. |
| `INVALID_STATE`, `CONFLICT`, `NOT_FOUND` | Check lifecycle, admission rules or stream identity. An unknown stream encountered by ingress terminates the coordinator. |
| `STALE_HANDLE`, `FOREIGN_HANDLE` | Resolve a live token for the correct session before retrying. |
| `SEQUENCE`, `EXHAUSTED` | Ordering violation or depleted sequence/generation space. Consult the authority state before further work. |
| `FRAME` | Invalid, unsupported or truncated frame representation. Malformed ingress is terminal. |
| `WOULD_BLOCK`, `EOF` | Release the outstanding ingress obligation or stop feeding an ended receiver. |
| `UNSUPPORTED`, `INTERNAL` | Unsupported capability or unexpected library failure. |
| `TRANSPORT`, `AUTHENTICATION` | Reserved result categories for transport-facing ABI extensions. |

Capability queries describe ordered delivery, duplex operation, half-close, backpressure, security capability, target availability and selected Zig engines. They never assert that any particular connection is authenticated. The library exposes no native transport constructors or handles in ABI 1.1. The host supplies authenticated reads and progresses writes using its own transport API, or uses the optional transport modules from Zig. No OpenSSL, nghttp2 or libwebsockets dependency is linked into the core ABI. Plain TCP and local IPC require a separate trust decision. TLS, WSS and HTTP/2 input must meet the configured verification and authorization policy. Each engine retains its own progress and native buffer release contract. See [Native transports](native-transports.md).

## Bun bridge

The [private C bridge](../bun/bridge.c) links against the public ABI. Its helper symbols are local to the Bun package. The installed header and core export list are unchanged. The bridge trusts the binding to validate typed storage and keep it live through each call.

`Native.run(session, op, count, N, payload, wire, rows, progress)` processes 1–128 uniform rows of 0–65,536 payload bytes. Use disjoint arrays. Operations 0, 1 and 2 encode, decode and encode then decode respectively. Supply null for the session on those paths. Wire stride is N + 24. Each BigUint64Array row contains ID, sequence, length and kind. Operation 3 requires a live session and assigns sequences through stream authority. It synchronously feeds, settles output, admits, consumes metadata and settles input per row. Existing partial or outstanding work excludes this operation. It cannot represent asynchronous socket handoff.

The four Uint32Array progress words are completed prefix length, failure stage, committed count and admitted count. JS preflight throws before updating progress. Native success returns zero. Stage zero means no failed row. Stages 1–7 identify validation or preparation, commit, feed, send settlement, admission, metadata consumption or receive settlement, and decode. The completed count is the failing row's zero-based index for a row error. A failing row may already have committed. Never retry the entire batch blindly.

The private transport helpers accept at most 128 frames and 1 MiB per call. They use native-endian Uint32Array words. These descriptors never go on the wire.

* `pack_frames` takes a byte arena and triples of stream ID, offset and length. It validates all ranges and the total capacity before the first commit. Output starts with wire bytes and committed count, then low and high sequence words per commit. Each row uses ordinary egress preparation, commitment and handoff to a reserved queue region. The bridge restores its normal scratch before returning on the normal path.
* `consume_frames` returns consumed bytes and settled count followed by ID, low and high sequence words, payload length and kind for each completed frame. Admission uses the same session as scalar ingress. A partial frame can advance bytes without advancing the count. A pending borrow excludes entry.

Read progress even on a native error. The count identifies the completed prefix and the next row index on a sequence or admission failure. Preflight rejection commits nothing. Discard a failed session without replaying its prefix. Combine sequence words with `BigInt(lo) | (BigInt(hi) << 32n)` for exact values.

## Qualification

`zig build abi-test` installs into the selected prefix and checks both symbol sets against the approved manifest. It compiles and runs the C11 and C++11 consumers against static and shared libraries. On Linux x86_64, a C11 consumer built with the 1.0 header and linked to the 1.0 ELF library also passed unchanged against the 1.1 library with the same major SONAME. The consumer checked the major version to permit additive updates. On Mach-O, the manifest excludes the two toolchain-generated image bookkeeping symbols. `zig build abi-bench -Doptimize=ReleaseFast` compares direct Zig calls and shared-library C ABI calls on equivalent workloads.
