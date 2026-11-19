const std = @import("std");
const z = @import("zicomm");
const fixtures = @import("fixtures.zig");
const independent = @import("../stress/independent.zig");

pub const payload_len = 64;
pub const frame_len = z.frame.header_len + payload_len;
pub const batch_len = 128;
pub const capacity = 32;
pub const occupancy = 24;
pub const interleave = 4;

pub const Config = struct {
    chunk: usize = 4 * frame_len,
    streams: usize = interleave,
    active: usize = occupancy,
    pause: bool = true,
};

pub const Measurement = struct { elapsed_ns: u64, result: independent.Result };

fn consume(ingress: *z.ingress.Ingress, wire: []const u8, seed: u64, offset: usize, config: Config) !u64 {
    var cursor: usize = 0;
    var seen: usize = 0;
    var checksum: u64 = 0;
    while (cursor < wire.len) {
        const end = @min(cursor + config.chunk, wire.len);
        while (cursor < end) {
            const status = ingress.feed(wire[cursor..end]);
            if (status.consumed == 0 or status.consumed > end - cursor) return error.BadIngressCount;
            cursor += status.consumed;
            switch (status.event) {
                .incomplete => if (cursor != end) return error.BadIngressCount,
                .pending => {
                    if (config.pause) {
                        const blocked = ingress.feed(wire[cursor..end]);
                        if (blocked.consumed != 0 or blocked.event != .pending or ingress.inspect_pending() == null)
                            return error.BadIngressState;
                    }
                    const value = try ingress.accept_pending();
                    if (config.pause) {
                        const blocked = ingress.feed(wire[cursor..end]);
                        if (blocked.consumed != 0 or blocked.event != .awaiting_settlement) return error.BadIngressState;
                    }
                    std.mem.doNotOptimizeAway(value.payload.ptr);
                    const id = config.active - config.streams + 1 + seen % config.streams;
                    const seq = seen / config.streams;
                    const token: u8 = @truncate(seed +% offset +% seen);
                    if (value.header.stream_id != id or value.header.sequence != seq or
                        value.payload.len != payload_len or !std.mem.allEqual(u8, value.payload, token))
                        return error.BadIngressFrame;
                    checksum +%= value.header.stream_id +% value.header.sequence +% value.payload[0];
                    seen += 1;
                    try ingress.settle();
                },
                else => return error.BadIngressState,
            }
        }
    }
    if (seen != wire.len / frame_len) return error.BadIngressCount;
    return checksum;
}

/// Bench timings exclude encoding fixtures, registry setup, and teardown.
/// Stress omits the optional batch clocks and times the whole worker run.
pub fn run(io: ?std.Io, seed: u64, frames: usize, config: Config) !Measurement {
    var backing: z.session.Storage = .{};
    var slots: [capacity]z.session.Slot = undefined;
    var keys: [capacity]z.session.StreamHandle = undefined;
    var wire: [batch_len * frame_len]u8 = undefined;
    var storage: [payload_len]u8 = undefined;
    var elapsed: u64 = 0;
    var checksum: u64 = 0;
    var offset: usize = 0;
    while (offset < frames) {
        const len: usize = @min(batch_len, frames - offset);
        const session = try z.session.Session.init(&backing, &slots, offset + 1);
        for (keys[0..config.active], 1..) |*key, id| key.* = try session.admit_stream(@intCast(id));
        var ingress_storage: z.ingress.Storage = .{};
        const ingress = z.ingress.Ingress.init(&ingress_storage, session, &storage);
        for (0..len) |i| {
            const id = config.active - config.streams + 1 + i % config.streams;
            const payload = [_]u8{@truncate(seed +% offset +% i)} ** payload_len;
            _ = try z.codec.encode(wire[i * frame_len ..][0..frame_len], .{
                .header = fixtures.header(@intCast(id), i / config.streams, payload_len),
                .payload = &payload,
            });
        }
        const start = if (io) |clock| std.Io.Clock.awake.now(clock) else std.Io.Timestamp.zero;
        checksum +%= try consume(ingress, wire[0 .. len * frame_len], seed, offset, config);
        if (io) |clock| {
            const ns = start.durationTo(std.Io.Clock.awake.now(clock)).nanoseconds;
            elapsed = try std.math.add(u64, elapsed, std.math.cast(u64, ns) orelse return error.Overflow);
        }
        try ingress.finish();
        for (keys[0..config.active]) |key| try fixtures.close_stream(session, key);
        try session.begin_close();
        try session.finish_close();
        offset += len;
    }
    return .{ .elapsed_ns = elapsed, .result = .{
        .counts = .{ .ops = frames, .payload_bytes = frames * payload_len },
        .checksum = checksum,
    } };
}

pub fn expected(seed: u64, frames: usize, config: Config) independent.Result {
    var checksum: u64 = 0;
    for (0..frames) |i| {
        const local = i % batch_len;
        const id = config.active - config.streams + 1 + local % config.streams;
        checksum +%= id +% (local / config.streams) +% @as(u8, @truncate(seed +% i));
    }
    return .{ .counts = .{ .ops = frames, .payload_bytes = frames * payload_len }, .checksum = checksum };
}
