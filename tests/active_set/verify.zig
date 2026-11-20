const std = @import("std");
const z = @import("zicomm");
const fixtures = @import("../harness/fixtures.zig");

pub fn accepted(value: z.frame.Frame, ordinal: usize, streams: usize, tail: []const u8) !u64 {
    const id = ordinal % streams + 1;
    const sequence = ordinal / streams;
    if (!std.meta.eql(value.header, fixtures.header(@intCast(id), sequence, tail.len + 8)) or
        value.payload.len != tail.len + 8 or
        std.mem.readInt(u64, value.payload[0..8], .little) != ordinal or
        !std.mem.eql(u8, value.payload[8..], tail)) return error.BadFrame;
    return digest(ordinal, streams, value.payload[value.payload.len - 1]);
}

fn digest(ordinal: usize, streams: usize, tail_byte: u8) u64 {
    return @as(u64, ordinal) *% 257 +% (ordinal % streams + 1) *% 17 +% ordinal / streams +% tail_byte;
}

pub fn expected(frames: usize, streams: usize, tail_byte: u8) u64 {
    var checksum: u64 = 0;
    for (0..frames) |ordinal| checksum +%= digest(ordinal, streams, tail_byte);
    return checksum;
}
