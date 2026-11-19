# 0001. EBU ownership and per-stream commit

**Status** Accepted as an architectural contract.

Zicomm needs parallel preparation and processing while preserving exclusive mutation and stream order. The unit of ordering is the logical stream. A successful stream commit establishes the outbound sequence. Each mutable resource has one semantic owner. Work requires admission, cross-owner communication uses bounded requests or immutable snapshots, and transfers of mutable authority are explicit. The host controls execution and transport I/O.

This permits concurrent preparation and independent stream progress. Components shared by several streams may coordinate their own state, including key and nonce state and pending writes. Stream eligibility and dispatch must still preserve each stream's committed sequence. Every retained operation or buffer has an admission and settlement condition.

## Evidence

Reviewed `DaronPopov/ebu` at `c8c2692dcabe5f4148873432c6f582ab7f726a7a` through the authenticated GitHub connection.

- The architecture specifies admission before use, exclusive ownership, and serialized owner turns. [EBU architecture](https://github.com/DaronPopov/ebu/blob/c8c2692dcabe5f4148873432c6f582ab7f726a7a/ARCHITECTURE.md)
- The core gate checks liveness and generation. Owned admission checks the current owner inside its turn and explicitly rewires ownership on a move. The ownership tests include serialized turns and old-owner rejection after a move. [Core](https://github.com/DaronPopov/ebu/blob/c8c2692dcabe5f4148873432c6f582ab7f726a7a/src/core/index.ts) · [Owned admission](https://github.com/DaronPopov/ebu/blob/c8c2692dcabe5f4148873432c6f582ab7f726a7a/src/oad/index.ts) · [Ownership tests](https://github.com/DaronPopov/ebu/blob/c8c2692dcabe5f4148873432c6f582ab7f726a7a/tests/dialect/ownership.test.ts)
- Visor handles carry a generation for local resolution, and propagation detaches the published state from the live slot. [Handles](https://github.com/DaronPopov/ebu/blob/c8c2692dcabe5f4148873432c6f582ab7f726a7a/src/visor/handle.ts) · [Propagation](https://github.com/DaronPopov/ebu/blob/c8c2692dcabe5f4148873432c6f582ab7f726a7a/src/visor/propagate.ts)

The evidence is a source and test review. Zicomm adopts the ownership rules. Its stream commit and I/O settlement rules are protocol design decisions. EBU's TypeScript machinery, worker model, and GPU-specific execution mechanisms remain outside this architecture.

## Deferred decisions

Wire sequence representation, wraparound, fragmentation, gap and failure handling, security profile and nonce scope, transport adapter behavior, stream and session close semantics, cancellation acknowledgments, handle generations and reuse, buffer implementation, and admission policy remain open. The documents specify the constraints those decisions must satisfy.

See [Ownership](../ownership.md), [Concurrency](../concurrency.md), and [Serialization boundaries](../serialization-boundaries.md).
