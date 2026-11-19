const zicomm = @import("zicomm");
const abi = @import("abi");

test "all top-level modules are importable" {
    _ = abi;
    _ = @import("codec");
    _ = @import("frame");
    _ = @import("security");
    _ = @import("transport");
    _ = zicomm.protocol;
    _ = zicomm.session;
    _ = zicomm.stream;
}

test "foundational types have the declared representations" {
    comptime {
        if (abi.Version != u32 or abi.Status != i32)
            @compileError("ABI version and status must use their fixed-width integer types");
        if (@typeInfo(zicomm.protocol.Version).@"enum".tag_type != u32)
            @compileError("protocol version must have a u32 Zig backing type");
        if (@typeInfo(abi.Handle) != .@"opaque" or
            @typeInfo(zicomm.session.Session) != .@"opaque" or
            @typeInfo(zicomm.stream.Stream) != .@"opaque")
            @compileError("handle, session, and stream must be opaque");
    }
}
