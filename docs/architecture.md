# Architecture

```text
Application → ABI → Protocol Core → Transport Contract → Existing Transport
```

The application supplies agent or application logic. The ABI will provide a stable entry point for foreign-language callers. The protocol core will own message semantics, binary encoding, framing, session lifecycle, authentication, encryption, and logical stream multiplexing.

The transport contract will describe the I/O the protocol core needs from a reliable transport. Adapters will connect that contract to existing reliable transports. The underlying networking mechanisms will own connectivity and delivery, while Zicomm will own the meaning and protection of the messages carried over them.

## Foundational types

Zicomm modules can use `types` for fixed-width integer aliases. This shared layer sits below the protocol and ABI modules and has no Zicomm dependencies. Each domain owns its semantic types, and the future ABI and wire specifications own their boundary representations.

## Execution and ownership

The host controls physical execution and transport I/O. Application, session, stream, codec, security, and transport authorities control their own mutable state. Work is admitted before use. Successful stream commit establishes canonical message order, and independent streams can progress concurrently.

- [Ownership and lifetime](ownership.md)
- [Concurrency and stream order](concurrency.md)
- [Serialization boundaries](serialization-boundaries.md)
- [Decision 0001](decisions/0001-ebu-stream-ownership.md)

## Binary frames

The protocol defines wire kinds and the supported version. Framing owns the canonical header and length checks. The codec writes into admitted caller storage and returns validated views of complete frames. Encoding never commits a message. The stream owner retains authority over sequence and commit. The frame receiver assembles arbitrary chunks in bounded caller storage and exposes one validated frame at a time. Its owner explicitly settles the borrowed payload before storage can be reused. Frames are neither encrypted nor authenticated. Security, session execution, and transport I/O remain future layers. See [Wire format](wire-format.md).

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
