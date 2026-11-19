# Module boundaries

| Module | Current declarations | Intended ownership and deferred design |
| --- | --- | --- |
| `types` | `U8` through `U64`, `I8` through `I64`, `Byte` | Shared fixed-width integer vocabulary. Domain types belong to their owning modules. |
| `abi` | `Version`, `Status`, `Handle` | Foreign-function boundary. Version and status values, ownership, and entry points are deferred. |
| `protocol` | `Version`, `v1`, `Kind` | Wire version and category identifiers. Agent message semantics are deferred. |
| `codec` | `encode`, `decode`, `Error` | Complete-frame binary encoding and decoding over caller-owned buffers. |
| `frame` | `Frame`, `Header`, `HeaderError`, `Receiver`, header and length operations | Canonical header layout, field validation, bounded frame sizing, and incremental assembly over caller storage. |
| `egress` | `Egress`, `Storage`, `State`, `Committed`, `Error` | Outbound preparation, ordered commitment, immutable wire views, and explicit settlement or failure. |
| `ingress` | `Ingress`, `Storage`, `Result`, `Error` | Trusted-input receive coordination, explicit acceptance, and frame settlement. |
| `session` | `Session`, `Storage`, `Slot`, `State`, `StreamHandle`, `StreamInfo`, `Error` | Session lifecycle, bounded stream registration, handle validation, and settled retirement. |
| `security` | — | Authentication and cryptographic session protection. Key, nonce, and tag types depend on the security design. |
| `stream` | `Stream`, `Storage`, `State`, `Error` | Stream-local ordering, independent send and receive positions, and lifecycle. ID assignment and multiplexing are deferred. |
| `transport` | `Adapter`, `Ops`, `State`, read/write/shutdown results, `ReadCursor`, `WriteCursor`, `memory` | Byte delivery and directional lifecycle. The memory adapter is a qualification reference. |

## API surfaces

- The **Zig public API** is the package root. It exposes the `types`, `protocol`, `session`, `stream`, `frame`, `codec`, `ingress`, `egress`, and `transport` namespaces. Session and stream are opaque authorities over caller-owned storage. Session operations expose registered streams through checked handles.
- The **C ABI** is a future foreign-language surface designed around fixed representations and opaque handles. Its foundational declarations live in `abi`. See [ABI](abi.md).
- **Internal module contracts** are shared by the modules that need them. Internal modules stay outside the package root. Implementation details stay private to their defining Zig files.
- **Wire-protocol types** will describe byte-level representations. `protocol.Version` is a distinct logical Zig type with a `u32` backing type. Version 1 uses a 16-bit big-endian wire field. See [Wire format](wire-format.md).

## Dependency direction

The ABI will depend inward on the protocol core. The session layer will coordinate protocol semantics, encoding, framing, security, and logical streams while using the transport contract for I/O. Codec and framing will remain independent of session lifecycle and concrete networking. Transport adapters will depend on the transport contract and their chosen networking implementation. The transport module is independent of protocol authorities and specific networking implementations. Ingress composes frame and session operations. Egress composes codec, frame, protocol, and session operations. Both expose the relevant stream errors. Other current module-level dependencies are `codec` → `frame` → `protocol` → `types`, `session` → `stream` and `frame`, `stream` → `frame`, and `abi` → `types`. Stream state representation is package-private. The `types` module has no dependencies.

## Naming

Use conventional Zig casing for types and `snake_case` for local variables and functions. Let the namespace supply context. Use short descriptive type names such as `session.Config`, `protocol.Msg`, and `frame.Frame`. Prefer familiar field names like `buf`, `len`, `size`, `offset`, and `id`, and keep complete terms where they read clearly, such as `version`, `flags`, `limit`, `state`, and `nonce`.

## Execution authority

The module boundaries describe code responsibilities. An ownership domain describes who can authorize use and mutation of a live resource. The session owner coordinates lifecycle while stream, codec workspace, security, and host transport owners control their own mutable state. Frame assembly uses admitted workspace storage. These design constraints are documented in [Ownership and lifetime](ownership.md) and [Serialization boundaries](serialization-boundaries.md).
