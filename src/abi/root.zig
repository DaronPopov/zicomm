const types = @import("types");

/// Version of the foreign-function ABI.
pub const Version = types.U32;

/// Signed status value for the future C ABI.
pub const Status = types.I32;

/// Opaque referent for foreign-call handles.
pub const Handle = opaque {};
