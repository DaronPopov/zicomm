const std = @import("std");
const zicomm = @import("zicomm");
const codec = zicomm.codec;
const frame = zicomm.frame;
const protocol = zicomm.protocol;
const Receiver = frame.Receiver;
const testing = std.testing;

const data = "ZCOM\x00\x01\x02\x00\x00\x00\x00\x07\x00\x00\x00\x00\x00\x00\x00\x05\x00\x00\x00\x04\x00abc";
const hello = "ZCOM\x00\x01\x01\x00\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00";

fn expect_frame(result: Receiver.Result, consumed: usize, encoded: []const u8) !void {
    try testing.expectEqual(consumed, result.consumed);
    try testing.expectEqual(.complete, std.meta.activeTag(result.event));
    const expected = try codec.decode(encoded);
    try testing.expectEqual(expected.header, result.event.complete.header);
    try testing.expectEqualSlices(u8, expected.payload, result.event.complete.payload);
}

fn expect_incomplete(result: Receiver.Result, consumed: usize) !void {
    try testing.expectEqual(consumed, result.consumed);
    try testing.expectEqual(.incomplete, std.meta.activeTag(result.event));
}

fn expect_failure(result: Receiver.Result, consumed: usize, err: Receiver.Error) !void {
    try testing.expectEqual(consumed, result.consumed);
    try testing.expectEqual(.failed, std.meta.activeTag(result.event));
    try testing.expectEqual(err, result.event.failed);
}

test "one receive chunk emits a frame once and blocks until settlement" {
    var storage = [_]u8{0xaa} ** 4;
    var receiver = Receiver.init(&storage);
    try testing.expectError(error.NoFrame, receiver.settle());
    const result = receiver.feed(data);
    try expect_frame(result, data.len, data);
    const payload = result.event.complete.payload;
    try testing.expectEqual(storage[0..].ptr, payload.ptr);

    for ([_][]const u8{ "", hello, data }) |input| {
        const pending = receiver.feed(input);
        try testing.expectEqual(@as(usize, 0), pending.consumed);
        try testing.expectEqual(.awaiting_settlement, std.meta.activeTag(pending.event));
    }
    var other = [_]u8{0xbb} ** 4;
    try testing.expectError(error.FramePending, receiver.finish());
    try testing.expectError(error.FramePending, receiver.reset(&other));
    try testing.expectEqualSlices(u8, "\x00abc", payload);
    try testing.expectEqual([_]u8{0xbb} ** 4, other);
    try receiver.settle();
    try testing.expectError(error.NoFrame, receiver.settle());
    try expect_frame(receiver.feed(hello), hello.len, hello);
    try receiver.settle();
    try receiver.finish();
}

test "incremental header and payload one byte at a time" {
    var storage: [4]u8 = undefined;
    var receiver = Receiver.init(&storage);
    try expect_incomplete(receiver.feed(""), 0);
    for (0..data.len - 1) |i| {
        try expect_incomplete(receiver.feed(data[i..][0..1]), 1);
        try expect_incomplete(receiver.feed(""), 0);
    }
    try expect_frame(receiver.feed(data[data.len - 1 ..]), 1, data);
    try receiver.settle();
    try receiver.finish();
}

test "every two-chunk split of nonempty and empty frames" {
    var storage: [4]u8 = undefined;
    for ([_][]const u8{ data, hello }) |encoded| {
        for (0..encoded.len + 1) |split| {
            var receiver = Receiver.init(&storage);
            const first = receiver.feed(encoded[0..split]);
            if (split == encoded.len) {
                try expect_frame(first, split, encoded);
            } else {
                try expect_incomplete(first, split);
                try expect_frame(receiver.feed(encoded[split..]), encoded.len - split, encoded);
            }
            try receiver.settle();
            try receiver.finish();
        }
    }
}

test "coalesced frames and a partial suffix preserve byte accounting" {
    const input = data ++ hello ++ data[0..25];
    var storage: [4]u8 = undefined;
    var receiver = Receiver.init(&storage);
    var remaining: []const u8 = input;
    for ([_][]const u8{ data, hello }) |encoded| {
        const result = receiver.feed(remaining);
        try expect_frame(result, encoded.len, encoded);
        remaining = remaining[result.consumed..];
        try receiver.settle();
    }
    try testing.expectEqualSlices(u8, data[0..25], remaining);
    try expect_incomplete(receiver.feed(remaining), remaining.len);
    try expect_frame(receiver.feed(data[25..]), data.len - 25, data);
    try receiver.settle();
    try receiver.finish();
}

test "header-only storage accepts zero payload and rejects larger frames" {
    var receiver = Receiver.init(&.{});
    try expect_frame(receiver.feed(hello), frame.header_len, hello);
    try receiver.settle();

    const input = data ++ hello;
    try expect_incomplete(receiver.feed(input[0..23]), 23);
    try expect_failure(receiver.feed(input[23..]), 1, error.InsufficientStorage);
    try expect_failure(receiver.feed(input[24..]), 0, error.InsufficientStorage);
    try testing.expectError(error.InsufficientStorage, receiver.finish());

    var storage: [4]u8 = undefined;
    try receiver.reset(&storage);
    try expect_frame(receiver.feed(data), data.len, data);
    try receiver.settle();
}

test "maximum payload spans chunks and preserves following frame" {
    const header: frame.Header = .{
        .version = protocol.v1,
        .kind = .data,
        .flags = 0,
        .stream_id = 1,
        .sequence = 9,
        .len = frame.max_payload_len,
    };
    var encoded = [_]u8{0x9b} ** (frame.header_len + frame.max_payload_len);
    try frame.encode_header(&encoded, header);
    encoded[encoded.len - 1] = 0x05;
    var storage: [frame.max_payload_len]u8 = undefined;
    var receiver = Receiver.init(&storage);

    try expect_incomplete(receiver.feed(encoded[0 .. encoded.len - 1]), encoded.len - 1);
    var input: [1 + hello.len]u8 = undefined;
    input[0] = encoded[encoded.len - 1];
    input[1..].* = hello.*;
    const result = receiver.feed(&input);
    try expect_frame(result, 1, &encoded);
    try receiver.settle();
    try expect_frame(receiver.feed(input[result.consumed..]), hello.len, hello);
    try receiver.settle();
    try receiver.finish();
}

test "invalid headers consume through the header and poison receive state" {
    const cases = .{
        .{ 0, "\x00", error.BadMagic },
        .{ 5, "\x02", error.UnsupportedVersion },
        .{ 6, "\xff", error.UnknownKind },
        .{ 7, "\x80", error.UnsupportedFlags },
        .{ 11, "\x00", error.ReservedStreamId },
        .{ 20, "\x00\x01\x00\x01", error.PayloadTooLarge },
        .{ 20, "\xff\xff\xff\xff", error.PayloadTooLarge },
    };
    inline for (cases) |case| {
        const bytes = data ++ hello;
        var input = bytes.*;
        @memcpy(input[case[0]..][0..case[1].len], case[1]);
        var storage = [_]u8{0xaa} ** 4;
        var receiver = Receiver.init(&storage);
        try expect_incomplete(receiver.feed(input[0..13]), 13);
        try expect_failure(receiver.feed(input[13..]), frame.header_len - 13, case[2]);
        try expect_failure(receiver.feed(hello), 0, case[2]);
        try testing.expectError(case[2], receiver.finish());
        try testing.expectError(error.NoFrame, receiver.settle());
        try testing.expectEqual([_]u8{0xaa} ** 4, storage);
        try receiver.reset(&storage);
        try expect_frame(receiver.feed(hello), hello.len, hello);
        try receiver.settle();
    }
}

test "end of stream truncation and clean terminal boundary" {
    var storage: [4]u8 = undefined;
    var receiver = Receiver.init(&storage);
    for (1..data.len) |len| {
        try receiver.reset(&storage);
        try expect_incomplete(receiver.feed(data[0..len]), len);
        const err: Receiver.Error = if (len < frame.header_len) error.TruncatedHeader else error.TruncatedPayload;
        try testing.expectError(err, receiver.finish());
        try expect_failure(receiver.feed(data[len..]), 0, err);
    }
    try receiver.reset(&storage);
    try receiver.finish();
    try receiver.finish();
    const ended = receiver.feed(data);
    try testing.expectEqual(@as(usize, 0), ended.consumed);
    try testing.expectEqual(.ended, std.meta.activeTag(ended.event));
    try receiver.reset(&storage);
    try expect_frame(receiver.feed(data), data.len, data);
    try receiver.settle();
    try receiver.finish();
}

test "independent receivers retain independent partial and complete frames" {
    var storage_a: [4]u8 = undefined;
    var storage_b: [4]u8 = undefined;
    var a = Receiver.init(&storage_a);
    var b = Receiver.init(&storage_b);
    var other = data.*;
    other[11] = 9;
    other[other.len - 1] = 0xcd;
    try expect_incomplete(a.feed(data[0..8]), 8);
    const left = b.feed(&other);
    try expect_frame(left, other.len, &other);
    try expect_frame(a.feed(data[8..]), data.len - 8, data);
    try testing.expectEqualSlices(u8, other[frame.header_len..], left.event.complete.payload);
    try a.settle();
    try b.settle();
}

test "seeded chunk boundaries preserve complete-frame codec sequence" {
    const frames = [_][]const u8{ data, hello, hello, data, hello, data };
    const bytes = data ++ hello ++ hello ++ data ++ hello ++ data;
    var prng = std.Random.DefaultPrng.init(0x61d0);
    const random = prng.random();
    var storage: [4]u8 = undefined;
    for (0..256) |_| {
        var receiver = Receiver.init(&storage);
        var cursor: usize = 0;
        var emitted: usize = 0;
        var frame_start: usize = 0;
        while (cursor < bytes.len) {
            const end = @min(bytes.len, cursor + random.intRangeAtMost(usize, 1, 56));
            if (random.boolean()) try expect_incomplete(receiver.feed(""), 0);
            while (cursor < end) {
                const start = cursor;
                const result = receiver.feed(bytes[cursor..end]);
                try testing.expect(result.consumed > 0 and result.consumed <= end - cursor);
                cursor += result.consumed;
                switch (result.event) {
                    .incomplete => try testing.expectEqual(end, cursor),
                    .complete => {
                        try testing.expect(emitted < frames.len);
                        const expected = frames[emitted];
                        try expect_frame(result, frame_start + expected.len - start, expected);
                        frame_start = cursor;
                        emitted += 1;
                        try receiver.settle();
                    },
                    else => return error.UnexpectedReceiveEvent,
                }
            }
        }
        try testing.expectEqual(frames.len, emitted);
        try testing.expectEqual(bytes.len, frame_start);
        try receiver.finish();
    }
}
