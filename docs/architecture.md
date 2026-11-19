# Architecture

```text
Application → ABI → Protocol Core → Transport Contract → Existing Transport
```

The application supplies agent or application logic. The ABI will provide a stable entry point for foreign-language callers. The protocol core will own message semantics, binary encoding, framing, session lifecycle, authentication, encryption, and logical stream multiplexing.

The transport contract describes the byte I/O needed by the host. Optional Linux TCP, Unix IPC, and TLS integrations connect that contract to native byte streams. The underlying networking mechanisms will own connectivity and delivery, while Zicomm will own the meaning and protection of the messages carried over them.

## Foundational types

Zicomm modules can use `types` for fixed-width integer aliases. This shared layer sits below the protocol and ABI modules and has no Zicomm dependencies. Each domain owns its semantic types, and the future ABI and wire specifications own their boundary representations.

## Execution and ownership

The host controls physical execution and transport I/O. Application, session, stream, codec, security, and transport authorities control their own mutable state. Work is admitted before use. Successful stream commit establishes canonical message order, and independent streams can progress concurrently.

- [Ownership and lifetime](ownership.md)
- [Concurrency and stream order](concurrency.md)
- [Serialization boundaries](serialization-boundaries.md)
- [Decision 0001](decisions/0001-ebu-stream-ownership.md)

## Binary frames

The protocol defines wire kinds and the supported version. Framing owns the canonical header and length checks. The codec writes into admitted caller storage and returns validated views of complete frames. Encoding never commits a message. The stream owner retains authority over sequence and commit. The frame receiver assembles arbitrary chunks in bounded caller storage and exposes one validated frame at a time. Its owner explicitly settles the borrowed payload before storage can be reused. Frames are neither encrypted nor authenticated. Application execution and application-level security remain future layers. See [Wire format](wire-format.md).

## Stream authority

Each stream owns separate send and receive sequence positions and an explicit lifecycle. Outbound commit assigns the sequence used in the wire header. Inbound admission verifies the sequence in a validated header. Neither operation retains payload storage. The host supplies exclusive storage and confirms settlement before closing. See [Stream lifecycle](stream-lifecycle.md).

## Session authority

The session admits streams into a fixed caller-provided registry. Local handles identify a session lifetime, slot, and generation. Registry operations validate identity and delegate sequence or stream lifecycle changes to the registered authority. The host confirms external settlement before retirement. See [Session lifecycle](session-lifecycle.md).

## Qualification

Correctness, serial benchmarking, and concurrent independent stress are test-layer concerns. Thread and timing primitives live in the harness. Session and stream ownership stays with the caller. See [Qualification harness](test-harness.md).

## Trusted-input ingress

`ingress.Ingress` composes incremental receive and session-checked stream admission. Its input must be trusted or already authenticated and integrity-checked by an external boundary. Structural validation establishes wire validity only. Public network ingress, peer identity, and authorization require future layers.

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

The host initializes the coordinator with `Ingress.init(&storage, session, payload_storage)`. The frame receiver and one pending descriptor are inside the caller's coordinator storage. No allocation or queue is needed. `feed` returns the consumed prefix and an event. Pending and Accepted consume zero on subsequent feeds, so the host saves the original suffix and reoffers it after settlement. Only acceptance advances sequencing. Reserve consumer capacity before calling it. Successful admission returns the view synchronously without a callback or another fallible step.

`finish` returns `FramePending` in both Pending and Accepted without changing state. The host accepts and settles outstanding work, feeds any remaining bytes, and retries EOF. EOF on partial input reports receiver truncation and records failure. EOF never settles a borrow.

Malformed framing fails the underlying receiver and coordinator. An unknown ID reports `StreamNotFound` when the frame completes. Acceptance failure is terminal for the coordinator, preserves the original error, and leaves the rejected frame unpublished in receiver storage until the owner retires the coordinator. Stream sequence violations or exhaustion fail the affected stream through its authority. Other stream and session lifecycle changes remain with their owners. Ingress performs no resynchronization or implicit registration. To start another coordinator, the host must establish a valid input boundary and resolve any protocol failure first.

## Ordered outbound egress

`egress.Egress` owns one caller-provided output buffer. `prepare(handle, kind, flags, payload)` validates the live handle, raw kind, flags, length, capacity, and codec overlap rules. It stages an unpublished header and one payload copy. A failed preparation leaves the buffer and sequence untouched. The producer can release or reuse its source payload as soon as the call returns.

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

### Candidate transport compatibility

These are compatibility mappings. See the current implementation and platform status. [Native transports](native-transports.md)

| Underlying protocol | Candidate mapping | Directional shutdown and security |
| --- | --- | --- |
| TCP | One connection's ordered byte stream | Independent send shutdown is available. Plain TCP needs an external trust and integrity boundary. [RFC 9293](https://www.rfc-editor.org/rfc/rfc9293.html) |
| TLS over TCP | One authenticated TLS connection's application-data byte stream | Map the TLS closure rules and verify the configured peer identity. [RFC 8446](https://www.rfc-editor.org/rfc/rfc8446.html) |
| QUIC reliable streams | One bidirectional native stream per Zicomm session | Stream FIN and reset have distinct outcomes. Verify the configured peer identity. [RFC 9000](https://www.rfc-editor.org/rfc/rfc9000.html) |
| WebSocket | Flatten ordered binary message payloads under an agreed mapping | Connection closure can make write half-close unsupported. Security depends on the underlying connection and deployment configuration. [RFC 6455](https://www.rfc-editor.org/rfc/rfc6455.html) |
| HTTP/2 stream bodies | One exchange whose request and response permit streaming in both directions | Map END_STREAM and reset explicitly. Full-duplex exposure depends on the API and intermediary behavior. [RFC 9113](https://www.rfc-editor.org/rfc/rfc9113.html) |
| Named pipes | A duplex byte-mode pipe or an adapter that explicitly flattens message mode | Platform semantics determine half-close and access control. [Win32 pipe modes](https://learn.microsoft.com/en-us/windows/win32/ipc/named-pipe-type-read-and-wait-modes) |

Native QUIC and HTTP/2 streams are distinct from Zicomm logical streams. Mapping a logical stream to a native transport stream would require negotiation, lifecycle, and ordering rules. Datagram transports need an added reliable ordering layer. Ingress still requires trusted or externally authenticated and integrity-checked bytes. A transport name alone establishes no security property.

The in-memory reference uses two caller-owned bounded rings and copies accepted prefixes. It supports fixed per-call limits, initial blocked calls, and read or write byte budgets that fail the link on the next nonempty operation after the budget is exhausted. Orderly write shutdown and close permit accepted outbound bytes to drain to EOF in this reference. The memory adapter borrows both rings exclusively and requires disjoint callback buffers. It models no network latency, buffering guarantees from real adapters, or background execution.

The optional [HTTP/2 adapter](http2.md) tunnels one session through one CONNECT stream over verified TLS. Native HTTP/2 DATA boundaries and stream identifiers stay within the adapter. The host drives progress and returns receive credit after the corresponding ingress bytes settle.

The optional [WebSocket adapter](websocket.md) presents the ordered bytes of binary messages to Zicomm. The host owns the libwebsockets service turn. Endpoint admission fixes the path and subprotocol, and WSS gates readiness on mutually verified TLS 1.3.
