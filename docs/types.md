# Foundational types

The public Zig namespace `types` provides these aliases.

| Aliases | Zig types |
| --- | --- |
| `U8`, `U16`, `U32`, `U64` | `u8`, `u16`, `u32`, `u64` |
| `I8`, `I16`, `I32`, `I64` | `i8`, `i16`, `i32`, `i64` |
| `Byte` | `u8` |

An alias preserves type identity. For example, `types.Byte` gives a byte a descriptive name and is interchangeable with `u8`. A distinct type can keep domains separate at compile time. For example, `protocol.Version` is a distinct enum with a `types.U32` tag. Its tag type describes its Zig representation. The wire encoding and assigned values are separate decisions.

## Domain names

| Concept | Decision |
| --- | --- |
| `Id` | Defer until each identifier domain and range are specified. Streams, sessions, requests, and capabilities may need distinct types. |
| `Len` | Defer until the unit and range of the count are known. |
| `Size` | Defer until the storage or capacity contract specifies its unit and range. |
| `Offset` | Defer until the origin, unit, and bounds of the position are known. |
| `Flags` | Defer until the owning domain defines the bit assignments and width. |

## Naming

Use concise type names with namespace context, such as `types.U32`, `abi.Status`, and `stream.Stream`. Use `snake_case` for local variables and functions, with names such as `buf`, `len`, `offset`, and `state` when their meaning is clear. Native Zig primitives remain available for internal code.
