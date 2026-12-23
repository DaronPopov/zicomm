# Architecture

```text
Application → Bun, Python, C ABI, or Zig API → Protocol core → Host-driven transport
```

The application supplies message semantics and execution policy. The Zig core owns framing, ordered admission and commitment, session lifecycle, and logical stream multiplexing. Bun and Python use the versioned C ABI to reach that core. [C ABI](abi.md) · [Python integration](python.md)

The transport owns connection progress and byte delivery. Applications can supply their own ordered byte carrier or use the existing adapters. Secure transports handle peer authentication, integrity, and encryption. [Native transports](native-transports.md)

## Ownership and concurrency

The host controls execution and I/O. Each mutable resource has one semantic owner, and independent sessions can run concurrently. Serialize calls that share a session, its registry, or its ingress or egress. An ownership transfer fences the previous owner and waits for conflicting uses to settle. A timeout or cancellation request alone cannot release a borrow.

Keep the session, registry, coordinators, and frame workspaces live, stable, exclusive, and disjoint. Admit work within available capacity before retaining it. A borrowed read-only view stays valid until its owner confirms that all consumers released it. Frame settlement releases storage. Stream retirement requires terminal stream state and owner-confirmed settlement of external uses. Transport handoff and application completion are separate events.

Outbound commit assigns canonical order within its stream. Inbound acceptance checks that order. Submission, preparation, and execution can occur at different times. The host emits whole frames in per-stream commit order and can interleave frames from independent streams. There is no global sequence.

### Bun ownership

For plain TCP, the [Bun queue](bun.md#bounded-tcp-exchange) takes ownership at local handoff. The bridge binds the egress coordinator to successive disjoint slices of one private array during a synchronous call. The queue reserves space before commitment. Native settlement transfers each immutable slice to that queue. The queue then owns the complete unsent suffix through short writes, including writes that end inside another header. It permits no replacement until the cursor reaches the end. Abandoning queued bytes fails the session. Neither transition confirms peer receipt.

The synchronous metadata consumer copies scalar fields before settling each admission. Consumers needing payload bytes retain the ordinary single-frame admission until they finish reading. The benchmark pauses delivery before retaining a callback suffix, processes bounded slices on later turns and resumes only after draining that suffix.

Each [Bun session](bun.md) belongs to one serialized owner. Direct Session holds five aligned allocations for the session, two coordinators and scratch. The private Native bridge owns one host with inline scratch and three separately aligned backing regions. Workers create independent hosts. Neither path retains JS addresses across calls. A committed frame stays immutable until handoff or failure. Native forwarding borrows it only through synchronous feed. No native payload pointer escapes to application code.

Use `using` or close in a finally block. GC cannot reclaim the native host. Close disposes outstanding obligations before coordinator release, retires streams, releases the session and frees backing. Call finish at clean EOF and close(true) on transport failure. Stop accessing pooled slots before release. The generation check rejects a stale release but cannot invalidate existing JS aliases. The libraries remain loaded for the process lifetime.

## Sessions

### Storage and admission

Initialize with `Session.init(&storage, slots, lifetime)`, where `storage` is caller-owned `session.Storage`, `slots` is a caller-owned slice of `session.Slot`, and `lifetime` is nonzero. The session starts open with no active entries. The host grants it exclusive mutable access and keeps both allocations at fixed addresses for its lifetime. Each slot holds fixed-size metadata and backing storage for one stream. Memory is one storage object plus the supplied slots. Initialization and ID scans are linear in capacity. Handle lookup is constant time. Zero capacity is valid.

Admission requires an open session, a nonzero wire ID strictly above the highest ID ever admitted during this lifetime, and a reusable slot. An active duplicate returns `DuplicateStreamId`. Any lower or equal nonactive ID returns `StreamIdNotIncreasing`, including skipped IDs and retired IDs. Failed admissions leave the high-water mark, generations, and active entries intact. New IDs are exhausted after admitting maximum `u32`. This conservative rule avoids a history table and defers negotiation and ID assignment to the host. A full registry returns `RegistryFull`. If no slot is reusable and at least one vacant slot has exhausted its generation, admission returns `GenerationExhausted`.

### Local handles and access

A `StreamHandle` is a value containing an address-derived session scope, a caller-supplied `u64` lifetime, a slot index, and a `u64` generation. It has no wire representation. To reuse a storage address, the host must choose a lifetime distinct from any prior lifetime there whose handles may still be presented. Live session and slot storage must stay disjoint from other live authorities. Handles from another scope or lifetime return `ForeignHandle`. Out-of-range indices return `InvalidSlot`. Vacant slots and generation mismatches return `StaleHandle`.

A slot starts at generation zero. Successful admission increments the generation before publishing the handle. Retirement clears liveness before the slot can be reused, and the next admission uses a new generation. Maximum generation can be issued once. After retirement at maximum, that slot is permanently unavailable for this session lifetime.

| API | Authority |
| --- | --- |
| `state()`, `capacity()`, `active_count()` | Inspect session lifecycle and registry counts. |
| `admit_stream(id)` | Register a stream and return a local handle. |
| `find(id)`, `lookup(handle)` | Resolve a live wire ID to a handle or a live handle to a value snapshot of ID and stream state. |
| `commit(handle)`, `admit_frame(handle, header)` | Revalidate the handle and delegate sequencing to the stream. Inbound headers must already be structurally valid. |
| `begin_stream_close(handle)`, `finish_stream_close(handle)`, `fail_stream(handle)` | Coordinate stream lifecycle through the stream authority. |
| `retire_settled(handle)` | Invalidate a closed or failed stream after owner-confirmed settlement. Open and closing streams return `StreamNotTerminal`. |
| `begin_close()`, `finish_close()`, `fail()` | Control session lifecycle. |

The API returns no stream pointers or registry borrows. Each call is scoped to the session owner. A returned snapshot may outlive retirement, with no authority to access or mutate the stream. The host serializes calls to a session and its registered streams.

### Lifecycle and retirement

| Current | Operation | Next |
| --- | --- | --- |
| Open | `begin_close()` | Closing |
| Open or Closing | `fail()` | Failed |
| Closing | `finish_close()` with zero active entries | Closed |
| Closing | `finish_close()` with active entries | Closing, with `StreamsRemain` |
| Any | Other invalid lifecycle operation | Same state, with `InvalidTransition` |

Closing and Failed fence registration, send commit, and receive admission. Live handles remain usable for inspection, stream lifecycle operations, and retirement. Neither transition changes a stream's own state automatically. Closed has no active entries. Failed remains terminal after explicit drain.

`finish_stream_close()` confirms settlement for graceful stream closure. `retire_settled()` also requires the owner to confirm that all external uses have settled and no permitted borrow remains. These calls cannot verify transport delivery, application completion, or cancellation. Retirement makes a slot available for reuse only after invalidating its handle. Before reusing session storage, the host must retire every stream and release all session references.

The registry performs no parsing, message dispatch, transport shutdown, or delivery recovery. The v1 header carries only the wire ID and stream sequence.

## Streams

A stream starts open with a nonzero `u32` wire ID. One authority owns two independent `u64` positions, one for send and one for receive. Each starts at zero. Each success advances only its own direction by one. Stream IDs are supplied by the host. Negotiation and ID assignment are deferred.

### Zig API

| Operation | Contract |
| --- | --- |
| `Stream.init(storage, stream_id)` | Start a new lifetime in caller-owned `stream.Storage`. Zero returns `ReservedStreamId`. |
| `id()`, `state()` | Inspect identity and lifecycle. |
| `next_send()`, `next_recv()` | Inspect the eligible sequence without reserving it. A terminal or closing lifecycle returns its corresponding error. |
| `commit(stream_id)` | Assign and return the next outbound sequence for a prepared message targeting this stream. The caller supplies that sequence to the wire header. |
| `admit(header)` | Accept metadata from a structurally validated frame when its stream ID and sequence are eligible. The stream retains no payload or header. |
| `begin_close()`, `finish_close()`, `fail()` | Apply the lifecycle transitions below. |

The host ensures exclusive mutable access, keeps storage at a stable address, and avoids copying or modifying the backing bytes while the authority is live. Storage reuse requires retirement of the prior authority and release of its references. The state contains only fixed-size scalar values and allocates no memory.

### Sequence decisions

An open stream checks the target ID before checking sequence. A wrong ID returns `WrongStream` without changing either position or lifecycle. The host remains responsible for routing. An inbound sequence below the expected value returns `SequenceBehind`, covering duplicates and stale arrivals. A sequence above the expected value returns `SequenceGap`. Both sequence violations fail the stream without advancing either position. There is no reorder buffer.

The maximum sequence `2^64 − 1` is valid once per direction. Its successful use marks that direction exhausted. Inspection returns `SequenceExhausted` for that direction while the stream remains open. The opposite direction can continue. A subsequent attempt to commit or admit on the exhausted direction returns `SequenceExhausted` and fails the stream. The owner may close normally after the final success. No path wraps or resets either sequence.

Successful commit establishes the canonical outbound position permanently. A later encoding, security, or transport failure cannot roll it back. Receive assembly and decoding establish structural validity. Ordered admission separately validates stream identity and sequence and grants no authentication or execution authority.

### Stream transitions

| Current | Operation or event | Next |
| --- | --- | --- |
| Open | Successful commit or admission | Open |
| Open | `begin_close()` | Closing |
| Open | `fail()`, an inbound sequence violation, or an attempt to use an exhausted direction | Failed |
| Closing | `finish_close()` after the owner confirms settlement | Closed |
| Closing | `fail()` | Failed |
| Closed or Failed | Any lifecycle operation | Same state, with `InvalidTransition` |

Other lifecycle operations return `InvalidTransition` without changing state. Commit and admission in Closing, Closed, and Failed return `Closing`, `Closed`, and `Failed` respectively. Rejection on lifecycle takes priority over ID and sequence checks.

`finish_close()` is the owner's explicit confirmation that all previously committed or admitted uses have settled. The stream holds no work handles and cannot verify settlement independently. Failure fences new work but grants no authority to reclaim outstanding resources. Transport delivery, application completion, cancellation acknowledgments, peer close, recovery, and retransmission remain deferred.

## Trusted-input ingress

`ingress.Ingress` composes incremental receive and session-checked stream admission. Its input must be trusted or already authenticated and integrity-checked by an external boundary. Structural validation establishes wire validity only. The host supplies the trust boundary and any application authorization.

```text
trusted host chunks → incremental receive → checked stream handle
                    → pending metadata → explicit acceptance → borrowed view
                    → settlement → next frame
```

| State | Transition |
| --- | --- |
| Receiving | `feed` assembles input. A complete valid frame for a registered stream becomes Pending. |
| Pending | `inspect_pending` returns metadata. `accept_pending` revalidates the captured handle and admits the sequence. Success returns the frame directly and enters Accepted. |
| Accepted | `settle` releases the payload borrow and resumes Receiving. |
| Failed | Framing, lookup, or admission failure records an error and fences further input. |
| Ended | `finish` at an empty receive boundary closes input. Subsequent calls to `finish` succeed. |

Keep input disjoint from ingress storage and preserve the captured stream registration through pending acceptance and any accepted external uses. The host initializes the coordinator with `Ingress.init(&storage, session, payload_storage)`. The frame receiver and one pending descriptor are inside the caller's coordinator storage. No allocation or queue is needed. `feed` returns the consumed prefix and an event. Pending and Accepted consume zero on subsequent feeds, so the host saves the original suffix and reoffers it after settlement. Only acceptance advances sequencing. Reserve consumer capacity before calling it. Successful admission returns the view synchronously without a callback or another fallible step.

`finish` returns `FramePending` in both Pending and Accepted without changing state. The host accepts and settles outstanding work, feeds any remaining bytes, and retries EOF. EOF on partial input reports receiver truncation and records failure. EOF never settles a borrow.

Malformed framing fails the underlying receiver and coordinator. An unknown ID reports `StreamNotFound` when the frame completes. Acceptance failure is terminal for the coordinator, preserves the original error, and leaves the rejected frame unpublished in receiver storage until the owner retires the coordinator. Stream sequence violations or exhaustion fail the affected stream through its authority. Other stream and session lifecycle changes remain with their owners. Ingress performs no resynchronization or implicit registration. To start another coordinator, the host must establish a valid input boundary and resolve any protocol failure first.

## Ordered outbound egress

`egress.Egress` gets exclusive mutable access to one caller-provided output buffer. Keep the session and captured stream registration live through commitment and settlement. `prepare(handle, kind, flags, payload)` validates the live handle, raw kind, flags, length, capacity, and codec overlap rules. It stages an unpublished header and one payload copy. A failed preparation leaves the buffer and sequence untouched. The producer can release or reuse its source payload as soon as the call returns.

| State | Operation | Outcome |
| --- | --- | --- |
| Idle | Successful `prepare` | Prepared |
| Prepared | `cancel_prepared` | Idle with no sequence consumed |
| Prepared | Successful `commit_prepared` | Committed with one immutable byte view |
| Prepared | Rejected `commit_prepared` | Prepared and cancellable |
| Committed | `settle_handoff` | Idle after complete handoff and release of all borrows |
| Committed | Successful `fail_committed` | Failed and sending session failed |
| Failed | Further work | Rejected |

The commit point is successful `Session.commit`, which revalidates the captured handle and session and stream eligibility. Only the fixed-width write of the assigned sequence into an already encoded header, a state update, and the return of the byte view follow it. There is no fallible encoding or handoff callback after the sequence advances. An exhausted stream follows its existing failure rules. Preparations capture a handle and do not reserve a position.

The host tracks its partial-write offset in the original immutable view and resumes from that suffix. A committed frame cannot be replaced, canceled, or committed again. `settle_handoff` confirms complete acceptance by the handoff boundary, or transfer of the entire remaining obligation to independent host-owned storage, and release of all borrows. It does not establish peer receipt, acknowledgment, or application completion.

If the host abandons a committed frame, it must first release its borrows and call `fail_committed`. Egress revalidates the originating handle and fails the sending session because an incomplete write can corrupt framing for the shared byte stream. An already failed session can settle this abandonment. A stale or foreign handle leaves the obligation outstanding and the replacement authority untouched. No sequence is rewound. There is no transport shutdown, retransmission, or persistent recovery.

For an in-memory round trip, the host feeds committed bytes to an independent receiving session's ingress, preserves any unconsumed suffix, explicitly accepts and settles the received frame, and releases the outbound view after handoff. Both endpoints register their streams explicitly. Ingress retains its trusted-input precondition.

## Transport adapter contract

One Zicomm session maps to one reliable, ordered, full-duplex byte stream. Zicomm logical streams share that byte stream through framing. The host drives transport I/O and preserves complete frame boundaries on emission and committed order within each logical stream. The adapter owns byte delivery and connection machinery. Ingress reconstructs frames independently of transport read boundaries.

```text
sending session → egress → write cursor → adapter → byte stream
receiving session ← ingress ← read cursor ← adapter ← byte stream
```

| Adapter operation | Contract |
| --- | --- |
| `Adapter.init(context, ops)` | Bind synchronous callbacks for a single live endpoint. The owner keeps them valid through close. |
| `read(dest)` | Report an exact positive prefix, `would_block`, orderly `end_of_stream`, or a permanent `failed` result. |
| `write(source)` | Accept an exact positive prefix in order, return `would_block` with no acceptance, or report permanent failure. |
| `supports_shutdown_write()` | Report whether a live adapter has a write shutdown callback. The callback can still report unsupported for the current endpoint. |
| `shutdown_write()` | Return success, temporary backpressure, unsupported, or permanent failure. Success stops further writes while reads remain available. |
| `state()`, `close()` | Inspect directional and terminal state, or release the adapter once. |

Empty buffers in open directions return zero progress without invoking the adapter callback. Previously ended or terminal directions return their established EOF or error first. Progress for a nonempty request must be between one and the supplied length. Invalid counts fail the wrapper. Backend failure is sticky until close. Read EOF and write shutdown are independent, and both can be present before adapter close. A write after local shutdown returns `WriteShutdown` without failing the read direction.

Each callback borrows its slice for the duration of the call. A read writes only its reported prefix. Backpressure, EOF, and failure report no progress for that operation. An accepted write prefix may enter a bounded transport buffer. Acceptance and successful shutdown establish no peer receipt or application completion. A backend with an asynchronous I/O API must arrange its own admitted buffer ownership before it can meet the synchronous acceptance contract.

The host owns both cursors. `WriteCursor.step` sends the remaining suffix, advances only on accepted progress, and retains its error after permanent failure. After completion and release of the byte borrow, the host may settle egress handoff. If delivery is abandoned, the host calls `Egress.fail_committed` after releasing all borrows. Shutdown or close never settles a frame. Other session-level failure and retirement decisions remain explicit.

`ReadCursor.fill` refuses to overwrite an unread suffix. The owner passes `remaining()` to ingress and calls `consume(fed.consumed)` with the exact reported prefix. If ingress is pending or accepted, the owner pauses further reads even when the cursor is empty. On orderly EOF, finish ingress only after buffered bytes and outstanding frames are settled. On permanent failure, stop feeding new bytes and treat the connection as failed. Preserve existing borrows until their readers release them. An I/O error does not become a clean ingress EOF or erase an outbound delivery obligation.

### Carrier mapping

Each session uses one ordered byte carrier. Native HTTP/2 stream IDs stay separate from Zicomm logical stream IDs. WebSocket binary messages contribute bytes to the carrier in order, regardless of message boundaries. See the [adapter and platform matrix](native-transports.md#capabilities-and-qualification-status).

The in-memory reference uses two caller-owned bounded rings and copies accepted prefixes. It supports fixed per-call limits, initial blocked calls, and read or write byte budgets that fail the link on the next nonempty operation after the budget is exhausted. Orderly write shutdown and close permit accepted outbound bytes to drain to EOF in this reference. The memory adapter borrows both rings exclusively and requires disjoint callback buffers. It models no network latency, buffering guarantees from real adapters, or background execution.

## Optional authorization boundary

The independent security module provides guards for stream admission, outbound commitment, and inbound acceptance. The serialized host supplies current evidence and policy, and the guard delegates an allowed operation to the original session or coordinator before returning. The existing session remains the single authority for handles and sequencing. Pending ingress can be explicitly abandoned into terminal failure. Accepted and committed borrows retain their normal settlement rules. Direct protocol entry points remain available to trusted hosts. [Security and guarded operations](security.md#session-owned-enforcement)

## Zig module boundaries

| Layer | Responsibility |
| --- | --- |
| `types`, `protocol` | Fixed-width integer aliases, wire versions, and message kinds. Aliases preserve Zig type identity. |
| `frame`, `codec` | Canonical header validation, incremental assembly, and complete-frame encoding and decoding. |
| `stream`, `session` | Directional sequences, stream lifecycle, and generation-checked registration. |
| `ingress`, `egress` | Compose frame operations with session authority and explicit settlement. |
| `transport` | Ordered byte I/O and cursors. Optional native engines implement this contract. |

Framing and the codec are independent of session state and networking. The public C ABI wraps the core and keeps internal representations private. Use conventional Zig type casing and `snake_case` for functions and local names. Keep identifiers, counts, and flags scoped to their owning domain. [Wire format](wire-format.md) · [C ABI](abi.md)
