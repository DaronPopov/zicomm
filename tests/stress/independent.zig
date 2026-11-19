const std = @import("std");
const z = @import("zicomm");
const fixtures = @import("../harness/fixtures.zig");
const metrics = @import("../harness/metrics.zig");

pub const payload_len = 64;
pub const capacity = 2;
pub const frames_per_cycle = 2;

pub const Result = struct { counts: metrics.Counts, checksum: u64 };

pub const Fixture = struct {
    session: z.session.Storage = .{},
    slots: [capacity]z.session.Slot = undefined,
    stream: z.stream.Storage = .{},
    receive_buf: [payload_len]u8 = undefined,
    payload: [payload_len]u8 = undefined,
    wire: [z.frame.header_len + payload_len]u8 = undefined,

    pub fn run(self: *Fixture, seed: u64, cycles: u32) !Result {
        var random = std.Random.DefaultPrng.init(seed);
        var checksum: u64 = 0;
        var ops: u64 = 0;
        for (0..cycles) |cycle| {
            const session = try z.session.Session.init(&self.session, &self.slots, cycle + 1);
            const key = try session.admit_stream(1);
            const other = try session.admit_stream(2);
            const stream = try z.stream.Stream.init(&self.stream, 1);
            var receiver = z.frame.Receiver.init(&self.receive_buf);
            const token = random.random().int(u64);
            @memset(&self.payload, @truncate(token >> 8));
            std.mem.writeInt(u64, self.payload[0..8], token, .big);
            for (0..frames_per_cycle) |ordinal| {
                const seq = try session.commit(key);
                if (seq != ordinal or try stream.commit(1) != seq) return error.BadSequence;
                const bytes = try z.codec.encode(&self.wire, .{
                    .header = fixtures.header(1, seq, payload_len),
                    .payload = &self.payload,
                });
                std.mem.doNotOptimizeAway(bytes.ptr);
                const decoded = try z.codec.decode(bytes);
                if (!std.mem.eql(u8, decoded.payload, &self.payload) or decoded.header.sequence != seq)
                    return error.BadFrame;
                const split = 1 + @as(usize, @intCast((token >> @intCast(ordinal * 8)) % (bytes.len - 1)));
                const first = receiver.feed(bytes[0..split]);
                if (first.event != .incomplete or first.consumed != split) return error.BadFrame;
                const last = receiver.feed(bytes[split..]);
                if (last.event != .complete or last.consumed != bytes.len - split) return error.BadFrame;
                const assembled = last.event.complete;
                std.mem.doNotOptimizeAway(assembled.payload.ptr);
                if (!std.meta.eql(decoded.header, assembled.header) or !std.mem.eql(u8, decoded.payload, assembled.payload))
                    return error.BadFrame;
                const resolved = try session.find(assembled.header.stream_id);
                if (!std.meta.eql(key, resolved) or (try session.lookup(other)).id != 2) return error.BadHandle;
                try session.admit_frame(resolved, assembled.header);
                try stream.admit(assembled.header);
                checksum +%= std.mem.readInt(u64, assembled.payload[0..8], .big) +% assembled.header.sequence;
                ops += 1;
                try receiver.settle();
            }
            try receiver.finish();
            try stream.begin_close();
            try stream.finish_close();
            try fixtures.close_stream(session, key);
            const replacement = try session.admit_stream(3);
            if (replacement.slot != key.slot or replacement.generation != key.generation + 1)
                return error.BadHandle;
            if (session.lookup(key)) |_| {
                return error.BadHandle;
            } else |err| if (err != error.StaleHandle) return err;
            try fixtures.close_stream(session, replacement);
            try fixtures.close_stream(session, other);
            try session.begin_close();
            try session.finish_close();
        }
        return .{ .counts = .{ .ops = ops, .payload_bytes = ops * payload_len }, .checksum = checksum };
    }
};

pub fn expected(seed: u64, cycles: u32) Result {
    var random = std.Random.DefaultPrng.init(seed);
    var checksum: u64 = 0;
    for (0..cycles) |_| checksum +%= random.random().int(u64) *% frames_per_cycle +% 1;
    const ops = @as(u64, cycles) * frames_per_cycle;
    return .{ .counts = .{ .ops = ops, .payload_bytes = ops * payload_len }, .checksum = checksum };
}
