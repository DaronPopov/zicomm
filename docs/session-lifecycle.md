# Session lifecycle and stream registry

The session owns registration, handle validity, capacity, and retirement. Each registered stream owns its own sequence and lifecycle state through the existing stream authority. Session failure and stream failure are distinct decisions.

## Storage and admission

Initialize with `Session.init(&storage, slots, lifetime)`, where `storage` is caller-owned `session.Storage`, `slots` is a caller-owned slice of `session.Slot`, and `lifetime` is nonzero. The session starts open with no active entries. The host grants it exclusive mutable access and keeps both allocations at fixed addresses for its lifetime. Each slot holds fixed-size metadata and backing storage for one stream. Memory is one storage object plus the supplied slots. Initialization and ID scans are linear in capacity. Handle lookup is constant time. Zero capacity is valid.

Admission requires an open session, a nonzero wire ID strictly above the highest ID ever admitted during this lifetime, and a reusable slot. An active duplicate returns `DuplicateStreamId`. Any lower or equal nonactive ID returns `StreamIdNotIncreasing`, including skipped IDs and retired IDs. Failed admissions leave the high-water mark, generations, and active entries intact. New IDs are exhausted after admitting maximum `u32`. This conservative rule avoids a history table and defers negotiation and ID assignment to the host. A full registry returns `RegistryFull`. If no slot is reusable and at least one vacant slot has exhausted its generation, admission returns `GenerationExhausted`.

## Local handles and access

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

## Lifecycle and retirement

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
