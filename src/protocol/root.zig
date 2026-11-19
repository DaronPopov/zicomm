const types = @import("types");

/// A logical protocol version identifier. Its encoding is specified separately.
pub const Version = enum(types.U32) { _ };

pub const v1: Version = @enumFromInt(1);

pub const Kind = enum(types.U8) {
    hello = 1,
    data = 2,
    @"error" = 3,
};
