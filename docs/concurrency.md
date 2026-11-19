# Concurrency and stream order

Each logical stream has an independent ordering domain. Successful stream commit establishes canonical message order for outbound messages on that stream. Concurrent producers coordinate with that stream's owner at commit. The owner admits a prepared message into the committed sequence exactly once, with a definite position. Failed or cancelled attempts before commit acquire no position. Post-commit failure cannot silently remove a position and expose later messages ahead of it. The eventual wire and close rules must define how that failure is resolved or terminates delivery.

| Order | Meaning |
| --- | --- |
| Submission | When a producer offers work. Concurrent producers may have no common submission order. |
| Admission | When a domain accepts work under its resource and authority limits. |
| Serialization | When workspaces produce encoded bytes. Completion can differ from submission and admission. |
| Frame commit | When the stream owner assigns a prepared message its canonical sequence. Framing uses that sequence in the final header. Fragmentation is deferred. |
| Transport delivery | The delivery order supplied by the adapter and underlying reliable transport. Send eligibility and receive admission preserve same-stream order even if work elsewhere finishes out of order. |
| Application execution | The stream dispatch boundary exposes admitted messages in canonical order. Application tasks may start or run independently after that boundary under application control. |
| Application completion | When application work finishes. Completion may differ from the order in which messages were exposed. |

There is no global order across independent streams. A receiving stream admits only the next eligible validated message to ordered dispatch. A later candidate cannot bypass an unresolved predecessor. Any pending out-of-order work must be bounded and admitted. A missing or failed predecessor requires an explicit protocol outcome. The stream contract governs observation at dispatch. Application effect and completion ordering are application responsibilities.

## Outbound

```text
Application producers (task A, task B, task C)
  → bounded admission
  → per-stream ownership
  → immutable message snapshot
  → binary serialization
  → frame preparation
  → ordered stream commit
  → security processing
  → host transport coordinator
  → reliable transport
```

The producer offers bounded work. The stream admits it or returns a disposition. Mutable construction remains with the input owner until publication. Independent snapshots can be encoded and prepared concurrently under separate admitted workspaces, including for the same stream. Stream commit is the ordering point. Security processing follows commit in this model and may impose coordination for the relevant key and nonce scope. Any later stage that completes out of order must preserve same-stream release eligibility. The transport coordinator controls pending writes and I/O, including whichever interleaving the adapter can support while preserving stream order.

## Inbound

```text
Reliable transport
  → incremental frame assembly
  → authentication and validation
  → bounded message decoding
  → stream identification
  → per-stream ordered admission
  → application dispatch (task A, task B, task C)
```

The host receives bytes under admission and supplies a bounded view to framing. Framing may inspect the minimum bounded envelope needed to assemble and authenticate a candidate. Envelope fields remain untrusted and cannot authorize allocation, stream mutation, or dispatch. The eventual security profile establishes where authentication falls relative to deeper parsing. Protected data must satisfy the profile's authentication checks and applicable structural and semantic validation before untrusted operations become dispatchable. Decode uses admitted workspaces. Routing resolves a validated wire identity through the session authority, then offers the candidate to its stream owner for ordered admission and dispatch.

Independent streams and independent workspaces can progress concurrently. Coordination is scoped to the state being changed, including a stream sequence, session lifecycle, security authority, or shared transport. The model requires neither a global mutex nor a single serialization worker.

## Directional sequence state

Each stream authority assigns outbound positions and verifies inbound positions independently. Both directions start at zero and advance by one on success. Inspecting an eligible sequence does not reserve it. Sequence mismatches on the receiving stream fail the authority, and sequence exhaustion never wraps. The host serializes calls for each authority. See [Stream lifecycle](stream-lifecycle.md).

## Registry access

Registry operations run under the session owner. Each delegated operation checks its handle before reaching the stream. A stream-local sequence violation changes only that stream. Session close and failure fence new sequencing calls while permitting explicit cleanup. The registry establishes no cross-stream message order. See [Session lifecycle](session-lifecycle.md).

## Qualification threads

The optional stress harness gives each worker separate session, stream, receiver, and buffer storage. A standard-library event releases the workers, and the host joins them before reading their results. The exercise qualifies independent ownership under concurrent execution. See [Qualification harness](test-harness.md).

The qualification harness can wait for each worker to report readiness before opening the release event. It records worker-local start and completion timestamps and reads them only after joining. Readiness is a harness experiment. It grants no protocol authority and adds no synchronization to production operations.

## Ingress acceptance

One owner serializes ingress and its session operations. While a consumer is unavailable, the complete frame stays pending and all stream sequences stay unchanged. The host reserves consumer capacity before accepting. No fallible callback follows the stream commit. The accepted view remains available until the owner settles it. Pending or accepted storage applies backpressure to the ordered byte source, including bytes for other streams in the same chunk. Independent ingress instances can progress concurrently under separate owners. See [Trusted-input ingress](architecture.md#trusted-input-ingress).

## Egress ordering

The host serializes calls to each egress coordinator and its session authority. Preparation may happen in separate admitted buffers, while successful session commit alone orders frames on their stream. Each stream keeps its own send position. With multiple committed frames, the host preserves per-stream emission order and complete frame boundaries on an ordered byte stream. A partial write retains the original view and offset until handoff or explicit failure. See [Ordered outbound egress](architecture.md#ordered-outbound-egress).

## Delivery scheduling

The host schedules each read, write, shutdown, and close. It pauses reads while ingress holds a pending or accepted frame and preserves the exact write offset while the adapter reports backpressure. The adapter adds no worker or protocol scheduling. Concurrent qualification assigns each worker its own adapter contexts, ring buffers, cursors, and protocol authorities. See [Transport adapter contract](architecture.md#transport-adapter-contract).

The [HTTP/2 driver](http2.md) is progressed by one host owner. Its nghttp2 callbacks run on that owner during the library call. The host chooses readiness and deadline scheduling, including when to resume ingress and return receive credit.

One owner advances each [WebSocket connection](websocket.md), including callbacks, adapter access and destruction. libwebsockets invokes callbacks during the host's service turn. Socket readiness and temporary receive suspension never grant another owner access to session state.
