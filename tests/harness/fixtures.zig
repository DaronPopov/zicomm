const std = @import("std");
const z = @import("zicomm");

pub const seed: u64 = 0x5a1c0900;

pub fn header(id: u32, sequence: u64, len: usize) z.frame.Header {
    return .{ .version = z.protocol.v1, .kind = .data, .flags = 0, .stream_id = id, .sequence = sequence, .len = @intCast(len) };
}

pub fn close_stream(session: *z.session.Session, key: z.session.StreamHandle) !void {
    try session.begin_stream_close(key);
    try session.finish_stream_close(key);
    try session.retire_settled(key);
}

/// Consume exactly count frames, including settlement and any input suffix.
pub fn receive(receiver: *z.frame.Receiver, input: []const u8, chunk: usize, count: usize) !u64 {
    var used: usize = 0;
    var frames: usize = 0;
    var checksum: u64 = 0;
    while (used < input.len) {
        const end = @min(used + chunk, input.len);
        while (used < end) {
            const result = receiver.feed(input[used..end]);
            if (result.consumed == 0 or result.consumed > end - used) return error.UnexpectedReceive;
            used += result.consumed;
            switch (result.event) {
                .incomplete => {},
                .complete => |value| {
                    std.mem.doNotOptimizeAway(value.payload.ptr);
                    checksum +%= value.header.sequence +% value.header.len;
                    if (value.payload.len != 0) checksum +%= value.payload[value.payload.len - 1];
                    frames += 1;
                    try receiver.settle();
                },
                else => return error.UnexpectedReceive,
            }
        }
    }
    if (frames != count) return error.UnexpectedReceive;
    return checksum;
}
