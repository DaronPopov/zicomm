const zicomm = @import("zicomm");
const abi = @import("abi");
const types = zicomm.types;

test "all top-level modules are importable" {
    _ = types;
    _ = abi;
    _ = zicomm.codec;
    _ = zicomm.frame;
    _ = zicomm.ingress;
    _ = zicomm.egress;
    _ = @import("security");
    _ = zicomm.transport;
    _ = zicomm.protocol;
    _ = zicomm.session;
    _ = zicomm.stream;
}

test "public package exports" {
    comptime {
        const namespaces = .{ "types", "protocol", "session", "stream", "frame", "codec", "ingress", "egress", "transport" };
        if (@typeInfo(zicomm).@"struct".decls.len != namespaces.len)
            @compileError("unexpected Zig package exports");
        for (namespaces) |name| {
            if (!@hasDecl(zicomm, name))
                @compileError("missing Zig package export: " ++ name);
        }
        const public_types = .{ zicomm.protocol.Version, zicomm.session.Session, zicomm.stream.Stream };
        for (public_types) |PublicType| {
            if (@TypeOf(PublicType) != type)
                @compileError("expected a public type declaration");
        }
    }
}

test "primitive aliases preserve integer identity and size" {
    comptime {
        const aliases = .{
            .{ types.U8, u8, 1 },
            .{ types.U16, u16, 2 },
            .{ types.U32, u32, 4 },
            .{ types.U64, u64, 8 },
            .{ types.I8, i8, 1 },
            .{ types.I16, i16, 2 },
            .{ types.I32, i32, 4 },
            .{ types.I64, i64, 8 },
            .{ types.Byte, u8, 1 },
        };
        for (aliases) |entry| {
            if (entry[0] != entry[1] or @sizeOf(entry[0]) != entry[2])
                @compileError("primitive alias must match " ++ @typeName(entry[1]));
        }
    }
}

test "foundational types preserve Pass 02 representations" {
    comptime {
        if (abi.Version != u32 or abi.Status != i32)
            @compileError("ABI version and status must use their fixed-width integer types");

        const version = @typeInfo(zicomm.protocol.Version).@"enum";
        if (version.tag_type != u32 or version.is_exhaustive or version.fields.len != 0)
            @compileError("protocol version must be a non-exhaustive u32 enum without assigned values");

        if (@typeInfo(abi.Handle) != .@"opaque" or
            @typeInfo(zicomm.session.Session) != .@"opaque" or
            @typeInfo(zicomm.stream.Stream) != .@"opaque")
            @compileError("handle, session, and stream must be opaque");
    }
}

comptime {
    _ = @import("wire.zig");
    _ = @import("receive.zig");
    _ = @import("stream.zig");
    _ = @import("session.zig");
    _ = @import("ingress.zig");
    _ = @import("egress.zig");
    _ = @import("transport.zig");
    _ = @import("security.zig");
    _ = @import("security_policy.zig");
    _ = @import("security_integration.zig");
    _ = @import("harness/transport.zig");
    _ = @import("harness/metrics.zig");
    _ = @import("harness/runner.zig");
    _ = @import("bench/root.zig");
    _ = @import("harness/report.zig");
    _ = @import("stress/controls.zig");
    _ = @import("active_set/root.zig");
}
