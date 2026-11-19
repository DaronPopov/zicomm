# ABI

Pass 02 defines three types in the ABI module.

| Type | Contract |
| --- | --- |
| `Version` | Unsigned 32-bit ABI version value. |
| `Status` | Signed 32-bit status value. |
| `Handle` | Opaque referent for handles passed by pointer through the future ABI. |

ABI and wire-protocol versions track separate compatibility boundaries. ABI versioning covers the foreign call contract. Wire-protocol versioning covers messages exchanged between peers. Version assignments, compatibility rules, and status codes are deferred.

Use fixed-width integers for externally represented numeric values. Any future aggregate crossing the ABI needs an explicitly specified C-compatible layout. Keep Zig slices, allocators, error unions, and compiler-dependent layouts on the Zig side. Design buffer ownership, handle lifetime, nullability, and entry points before publishing C declarations. The C surface may expose a subset of the Zig API.
