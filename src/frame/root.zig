const std = @import("std");
const protocol = @import("../protocol/root.zig");

const magic = "ZCOM";
pub const header_len = 24;
pub const max_payload_len = 64 * 1024;

pub const Header = struct {
    version: protocol.Version,
    kind: protocol.Kind,
    flags: u8,
    stream_id: u32,
    sequence: u64,
    len: u32,
};

/// The payload is borrowed from its owner.
pub const Frame = struct {
    header: Header,
    payload: []const u8,
};

pub const HeaderError = error{
    BadMagic,
    UnsupportedVersion,
    UnknownKind,
    UnsupportedFlags,
    ReservedStreamId,
    PayloadTooLarge,
    LengthOverflow,
    TruncatedHeader,
    OutputTooSmall,
};

pub fn total_len(len: u32) HeaderError!usize {
    if (len > max_payload_len) return error.PayloadTooLarge;
    const payload_len = std.math.cast(usize, len) orelse return error.LengthOverflow;
    return std.math.add(usize, header_len, payload_len) catch error.LengthOverflow;
}

fn validate_header(header: Header) HeaderError!void {
    if (header.version != protocol.v1) return error.UnsupportedVersion;
    if (header.flags != 0) return error.UnsupportedFlags;
    if (header.stream_id == 0) return error.ReservedStreamId;
    _ = try total_len(header.len);
}

pub fn encode_header(out: []u8, header: Header) HeaderError!void {
    try validate_header(header);
    if (out.len < header_len) return error.OutputTooSmall;

    out[0..4].* = magic.*;
    std.mem.writeInt(u16, out[4..6], @intCast(@intFromEnum(header.version)), .big);
    out[6] = @intFromEnum(header.kind);
    out[7] = header.flags;
    std.mem.writeInt(u32, out[8..12], header.stream_id, .big);
    std.mem.writeInt(u64, out[12..20], header.sequence, .big);
    std.mem.writeInt(u32, out[20..24], header.len, .big);
}

pub fn decode_header(buf: []const u8) HeaderError!Header {
    if (buf.len < header_len) return error.TruncatedHeader;
    if (!std.mem.eql(u8, buf[0..4], magic)) return error.BadMagic;

    const version: protocol.Version = @enumFromInt(std.mem.readInt(u16, buf[4..6], .big));
    if (version != protocol.v1) return error.UnsupportedVersion;
    const kind = std.enums.fromInt(protocol.Kind, buf[6]) orelse return error.UnknownKind;
    const header: Header = .{
        .version = version,
        .kind = kind,
        .flags = buf[7],
        .stream_id = std.mem.readInt(u32, buf[8..12], .big),
        .sequence = std.mem.readInt(u64, buf[12..20], .big),
        .len = std.mem.readInt(u32, buf[20..24], .big),
    };
    try validate_header(header);
    return header;
}
