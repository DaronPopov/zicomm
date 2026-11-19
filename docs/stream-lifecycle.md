# Stream lifecycle and ordering

A stream starts open with a nonzero `u32` wire ID. One authority owns two independent `u64` positions, one for send and one for receive. Each starts at zero. Each success advances only its own direction by one. Stream IDs are supplied by the host. Negotiation and ID assignment are deferred.

## Zig API

| Operation | Contract |
| --- | --- |
| `Stream.init(storage, stream_id)` | Start a new lifetime in caller-owned `stream.Storage`. Zero returns `ReservedStreamId`. |
| `id()`, `state()` | Inspect identity and lifecycle. |
| `next_send()`, `next_recv()` | Inspect the eligible sequence without reserving it. A terminal or closing lifecycle returns its corresponding error. |
| `commit(stream_id)` | Assign and return the next outbound sequence for a prepared message targeting this stream. The caller supplies that sequence to the wire header. |
| `admit(header)` | Accept metadata from a structurally validated frame when its stream ID and sequence are eligible. The stream retains no payload or header. |
| `begin_close()`, `finish_close()`, `fail()` | Apply the lifecycle transitions below. |

The host ensures exclusive mutable access, keeps storage at a stable address, and avoids copying or modifying the backing bytes while the authority is live. Storage reuse requires retirement of the prior authority and release of its references. The state contains only fixed-size scalar values and allocates no memory.

## Sequence decisions

An open stream checks the target ID before checking sequence. A wrong ID returns `WrongStream` without changing either position or lifecycle. The host remains responsible for routing. An inbound sequence below the expected value returns `SequenceBehind`, covering duplicates and stale arrivals. A sequence above the expected value returns `SequenceGap`. Both sequence violations fail the stream without advancing either position. There is no reorder buffer.

The maximum sequence `2^64 − 1` is valid once per direction. Its successful use marks that direction exhausted. Inspection returns `SequenceExhausted` for that direction while the stream remains open. The opposite direction can continue. A subsequent attempt to commit or admit on the exhausted direction returns `SequenceExhausted` and fails the stream. The owner may close normally after the final success. No path wraps or resets either sequence.

Successful commit establishes the canonical outbound position permanently. A later encoding, security, or transport failure cannot roll it back. Receive assembly and decoding establish structural validity. Ordered admission separately validates stream identity and sequence and grants no authentication or execution authority.

## Lifecycle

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

## Registered streams

The session registry owns registered stream backing storage and resolves local handles for each operation. It delegates sequence and stream lifecycle transitions to this authority. The host confirms settlement before the session retires a terminal stream. See [Session lifecycle](session-lifecycle.md).
