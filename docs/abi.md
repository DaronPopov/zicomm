# ABI

The ABI module defines three foundational types.

| Type | Contract |
| --- | --- |
| `Version` | Unsigned 32-bit ABI version value (`types.U32`). |
| `Status` | Signed 32-bit status value (`types.I32`). |
| `Handle` | Opaque referent for handles passed by pointer through the future ABI. |

ABI and wire-protocol versions track separate compatibility boundaries. ABI versioning covers the foreign call contract. Wire-protocol versioning covers messages exchanged between peers. Version assignments, compatibility rules, and status codes are deferred.

## Representation rules

- Fixed-width integer values may use the corresponding C types, such as `uint32_t` and `int32_t`. Zig aliases preserve the underlying runtime and ABI type.
- Any Zig enum considered for ABI exposure needs an explicitly selected integer tag type and a specified C representation.
- Structs crossing the boundary require an explicitly C-compatible layout.
- Keep Zig slices, error unions, allocator interfaces, and arbitrary tagged unions internal.
- Specify pointer ownership, nullability, handle lifetimes, and buffer lifetimes before exposing foreign-call APIs.
- `usize` and `isize` have target-dependent widths. Externally represented fixed-width values use explicitly sized integers.
- The ABI governs in-process calls. The wire specification governs encoded widths, byte order, and values.

C headers and function exports are deferred.
