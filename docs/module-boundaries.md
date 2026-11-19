# Module boundaries

| Module | Current declarations | Intended ownership and deferred design |
| --- | --- | --- |
| `types` | `U8` through `U64`, `I8` through `I64`, `Byte` | Shared fixed-width integer vocabulary. Domain types belong to their owning modules. |
| `abi` | `Version`, `Status`, `Handle` | Foreign-function boundary. Version and status values, ownership, and entry points are deferred. |
| `protocol` | `Version` | Agent message semantics and logical protocol version identifiers. Version assignments, message kinds, and message representation are deferred. |
| `codec` | — | Binary serialization and deserialization. Encoder and decoder contracts depend on the binary specification. |
| `frame` | — | Message framing and incremental parsing. Frame and header types depend on the framing specification. |
| `session` | `Session` | Communication session lifecycle. Configuration, states, and operations are deferred. |
| `security` | — | Authentication and cryptographic session protection. Key, nonce, and tag types depend on the security design. |
| `stream` | `Stream` | Logical streams and multiplexing. Stream IDs, states, and operations are deferred. |
| `transport` | — | Transport-independent I/O for existing reliable transports. Reader and writer signatures depend on the I/O contract. |

## API surfaces

- The **Zig public API** is the package root. It exposes the `types` namespace, `protocol.Version`, `session.Session`, and `stream.Stream`. Session and stream are opaque types with their operations and lifetimes still to be designed.
- The **C ABI** is a future foreign-language surface designed around fixed representations and opaque handles. Its foundational declarations live in `abi`. See [ABI](abi.md).
- **Internal module contracts** are shared by the modules that need them. Internal modules stay outside the package root. Implementation details stay private to their defining Zig files.
- **Wire-protocol types** will describe byte-level representations. `protocol.Version` is a distinct logical Zig type with a `u32` backing type. Wire width, encoding, and assigned values remain open.

## Dependency direction

The ABI will depend inward on the protocol core. The session layer will coordinate protocol semantics, encoding, framing, security, and logical streams while using the transport contract for I/O. Codec and framing will remain independent of session lifecycle and concrete networking. Transport adapters will depend on the transport contract and their chosen networking implementation. The transport module itself will remain independent of specific networking implementations. The current module-level dependencies are from `abi` and `protocol` to `types`, which has no dependencies.

## Naming

Use conventional Zig casing for types and `snake_case` for local variables and functions. Let the namespace supply context. Use short descriptive type names such as `session.Config`, `protocol.Msg`, and `frame.Frame`. Prefer familiar field names like `buf`, `len`, `size`, `offset`, and `id`, and keep complete terms where they read clearly, such as `version`, `flags`, `limit`, `state`, and `nonce`.

## Execution authority

The module boundaries describe code responsibilities. An ownership domain describes who can authorize use and mutation of a live resource. The session owner coordinates lifecycle while stream, codec workspace, security, and host transport owners control their own mutable state. Frame assembly uses admitted workspace storage. These design constraints are documented in [Ownership and lifetime](ownership.md) and [Serialization boundaries](serialization-boundaries.md).
