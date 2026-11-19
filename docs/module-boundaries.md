# Module boundaries

The package root exposes these eight modules. The responsibilities below describe intended ownership.

| Module | Responsibility |
| --- | --- |
| `abi` | Stable foreign-function interface |
| `protocol` | Agent message semantics and protocol versions |
| `codec` | Binary serialization and deserialization |
| `frame` | Message framing and incremental parsing |
| `session` | Communication session lifecycle |
| `security` | Authentication and cryptographic session protection |
| `stream` | Logical streams and multiplexing |
| `transport` | Transport-independent I/O contracts |

The ABI will depend inward on the protocol core. The session layer will coordinate protocol semantics, encoding, framing, security, and logical streams while using the transport contract for I/O. Codec and framing will remain independent of session lifecycle and concrete networking. Transport adapters will depend on the transport contract and their chosen networking implementation. The transport module itself will remain independent of specific networking implementations.
