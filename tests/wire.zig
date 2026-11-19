const std = @import("std");
const zicomm = @import("zicomm");
const codec = zicomm.codec;
const frame = zicomm.frame;
const protocol = zicomm.protocol;
const testing = std.testing;

const golden_data = [_]u8{
    0x5a, 0x43, 0x4f, 0x4d, 0x00, 0x01, 0x02, 0x00,
    0x01, 0x23, 0x45, 0x67, 0x01, 0x23, 0x45, 0x67,
    0x89, 0xab, 0xcd, 0xef, 0x00, 0x00, 0x00, 0x03,
    0x00, 0xff, 0x42,
};

const golden_hello = [_]u8{
    0x5a, 0x43, 0x4f, 0x4d, 0x00, 0x01, 0x01, 0x00,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
};

const data_header: frame.Header = .{
    .version = protocol.v1,
    .kind = .data,
    .flags = 0,
    .stream_id = 0x01234567,
    .sequence = 0x0123456789abcdef,
    .len = 3,
};

test "data golden vector is deterministic and decodes without copying" {
    var payload = [_]u8{ 0x00, 0xff, 0x42 };
    const original = payload;
    const value: frame.Frame = .{ .header = data_header, .payload = &payload };
    var first = [_]u8{0xaa} ** (golden_data.len + 1);
    var second = [_]u8{0x55} ** golden_data.len;

    try testing.expectEqualSlices(u8, &golden_data, try codec.encode(&first, value));
    try testing.expectEqualSlices(u8, &golden_data, try codec.encode(&second, value));
    try testing.expectEqual(@as(u8, 0xaa), first[golden_data.len]);
    try testing.expectEqual(original, payload);

    const decoded = try codec.decode(&golden_data);
    try testing.expectEqual(data_header, decoded.header);
    try testing.expectEqualSlices(u8, &original, decoded.payload);
    try testing.expectEqual(golden_data[frame.header_len..].ptr, decoded.payload.ptr);
}

test "empty hello golden vector and header-only API" {
    const header: frame.Header = .{
        .version = protocol.v1,
        .kind = .hello,
        .flags = 0,
        .stream_id = 1,
        .sequence = 0,
        .len = 0,
    };
    var out: [frame.header_len]u8 = undefined;
    try frame.encode_header(&out, header);
    try testing.expectEqualSlices(u8, &golden_hello, &out);
    try testing.expectEqual(header, try frame.decode_header(&golden_hello));
    try testing.expectEqual(data_header, try frame.decode_header(&golden_data));
    try testing.expectEqualSlices(u8, &golden_hello, try codec.encode(&out, .{ .header = header, .payload = &.{} }));
    try testing.expectEqual(@as(usize, 0), (try codec.decode(&golden_hello)).payload.len);
}

test "maximum payload and integer edge values round trip" {
    var payload = [_]u8{0x3d} ** frame.max_payload_len;
    payload[payload.len - 1] = 0xab;
    var out: [frame.header_len + frame.max_payload_len]u8 = undefined;
    const header: frame.Header = .{
        .version = protocol.v1,
        .kind = .@"error",
        .flags = 0,
        .stream_id = std.math.maxInt(u32),
        .sequence = std.math.maxInt(u64),
        .len = frame.max_payload_len,
    };
    const encoded = try codec.encode(&out, .{ .header = header, .payload = &payload });
    try testing.expectEqual(@as(usize, 65_560), encoded.len);
    try testing.expectEqualSlices(u8, &.{ 0x00, 0x01, 0x00, 0x00 }, encoded[20..24]);
    const decoded = try codec.decode(encoded);
    try testing.expectEqual(header, decoded.header);
    try testing.expectEqualSlices(u8, &payload, decoded.payload);

    try testing.expectError(error.PayloadTooLarge, frame.total_len(std.math.maxInt(u32)));
    var oversized: [frame.max_payload_len + 1]u8 = undefined;
    try testing.expectError(error.PayloadTooLarge, codec.encode(&out, .{ .header = header, .payload = &oversized }));
}

test "reject truncated frames and trailing bytes" {
    for (0..frame.header_len) |len| {
        try testing.expectError(error.TruncatedHeader, codec.decode(golden_data[0..len]));
    }
    for (frame.header_len..golden_data.len) |len| {
        try testing.expectError(error.TruncatedPayload, codec.decode(golden_data[0..len]));
    }
    try testing.expectError(error.TrailingBytes, codec.decode(&(golden_data ++ [_]u8{0})));
    try testing.expectError(error.TrailingBytes, codec.decode(&(golden_hello ++ golden_data)));
}

test "reject malformed and reserved header fields" {
    const cases = .{
        .{ 0, 0x00, error.BadMagic },
        .{ 5, 0x00, error.UnsupportedVersion },
        .{ 5, 0x02, error.UnsupportedVersion },
        .{ 6, 0x00, error.UnknownKind },
        .{ 6, 0xff, error.UnknownKind },
        .{ 7, 0x01, error.UnsupportedFlags },
        .{ 7, 0x80, error.UnsupportedFlags },
    };
    inline for (cases) |case| {
        var buf = golden_data;
        buf[case[0]] = case[1];
        try testing.expectError(case[2], codec.decode(&buf));
    }
    var buf = golden_data;
    @memset(buf[8..12], 0);
    try testing.expectError(error.ReservedStreamId, codec.decode(&buf));
    buf = golden_data;
    buf[20..24].* = .{ 0x00, 0x01, 0x00, 0x01 };
    try testing.expectError(error.PayloadTooLarge, codec.decode(&buf));
    @memset(buf[20..24], 0xff);
    try testing.expectError(error.PayloadTooLarge, codec.decode(&buf));
}

test "encoding failures leave output unchanged" {
    const original = [_]u8{0xa5} ** golden_data.len;
    var out = original;
    var header = data_header;
    const payload = golden_data[frame.header_len..];
    try testing.expectError(error.OutputTooSmall, frame.encode_header(out[0 .. frame.header_len - 1], header));
    try testing.expectError(error.OutputTooSmall, codec.encode(out[0 .. out.len - 1], .{ .header = header, .payload = payload }));
    try testing.expectError(error.PayloadLengthMismatch, codec.encode(&out, .{ .header = header, .payload = payload[0..2] }));
    header.version = @enumFromInt(std.math.maxInt(u32));
    try testing.expectError(error.UnsupportedVersion, codec.encode(&out, .{ .header = header, .payload = payload }));
    header = data_header;
    header.flags = 1;
    try testing.expectError(error.UnsupportedFlags, codec.encode(&out, .{ .header = header, .payload = payload }));
    header = data_header;
    header.stream_id = 0;
    try testing.expectError(error.ReservedStreamId, codec.encode(&out, .{ .header = header, .payload = payload }));
    try testing.expectError(error.OverlappingBuffers, codec.encode(&out, .{ .header = data_header, .payload = out[0..3] }));
    var shared = [_]u8{0xa5} ** (golden_data.len + 1);
    try testing.expectError(error.OverlappingBuffers, codec.encode(shared[1..], .{ .header = data_header, .payload = shared[0..3] }));
    try testing.expectEqual([_]u8{0xa5} ** shared.len, shared);
    try testing.expectEqual(original, out);
}

test "streams and sequences are independent metadata" {
    const entries = [_][2]u64{ .{ 7, 90 }, .{ 8, 0 }, .{ 7, 1 }, .{ 8, 42 } };
    for (entries) |entry| {
        var header = data_header;
        header.stream_id = @intCast(entry[0]);
        header.sequence = entry[1];
        var out: [golden_data.len]u8 = undefined;
        const encoded = try codec.encode(&out, .{ .header = header, .payload = golden_data[frame.header_len..] });
        try testing.expectEqual(header, (try codec.decode(encoded)).header);
    }
}

test "seeded random bytes and frame variations" {
    var prng = std.Random.DefaultPrng.init(0x5a1c0);
    const random = prng.random();
    var payload: [128]u8 = undefined;
    var out: [frame.header_len + payload.len]u8 = undefined;
    for (0..1024) |_| {
        const len = random.intRangeAtMost(usize, 0, payload.len);
        random.bytes(payload[0..len]);
        if (len < frame.header_len) {
            try testing.expectError(error.TruncatedHeader, codec.decode(payload[0..len]));
        } else {
            payload[0] = 0;
            try testing.expectError(error.BadMagic, codec.decode(payload[0..len]));
        }

        var header = data_header;
        header.stream_id = random.intRangeAtMost(u32, 1, std.math.maxInt(u32));
        header.sequence = random.int(u64);
        header.len = @intCast(len);
        const encoded = try codec.encode(&out, .{ .header = header, .payload = payload[0..len] });
        const decoded = try codec.decode(encoded);
        try testing.expectEqual(header, decoded.header);
        try testing.expectEqualSlices(u8, payload[0..len], decoded.payload);
        encoded[7] = random.intRangeAtMost(u8, 1, 255);
        try testing.expectError(error.UnsupportedFlags, codec.decode(encoded));
    }
}
