const frame = @import("../frame/root.zig");

pub const Error = frame.HeaderError || error{
    PayloadLengthMismatch,
    TruncatedPayload,
    TrailingBytes,
    OverlappingBuffers,
};

/// Encode into caller-owned storage. The returned slice borrows that storage.
/// On error, out is unchanged.
pub fn encode(out: []u8, value: frame.Frame) Error![]u8 {
    if (value.payload.len > frame.max_payload_len) return error.PayloadTooLarge;
    if (value.payload.len != value.header.len) return error.PayloadLengthMismatch;
    const len = try frame.total_len(value.header.len);
    if (out.len < len) return error.OutputTooSmall;

    const encoded = out[0..len];
    if (value.payload.len != 0) {
        const dst = @intFromPtr(encoded.ptr);
        const src = @intFromPtr(value.payload.ptr);
        const overlap = if (dst <= src) src - dst < encoded.len else dst - src < value.payload.len;
        if (overlap) return error.OverlappingBuffers;
    }
    try frame.encode_header(encoded, value.header);
    @memcpy(encoded[frame.header_len..], value.payload);
    return encoded;
}

/// Decode exactly one frame. The payload borrows buf and must remain immutable
/// for the lifetime of the returned view.
pub fn decode(buf: []const u8) Error!frame.Frame {
    const header = try frame.decode_header(buf);
    const len = try frame.total_len(header.len);
    if (buf.len < len) return error.TruncatedPayload;
    if (buf.len > len) return error.TrailingBytes;
    return .{ .header = header, .payload = buf[frame.header_len..] };
}
