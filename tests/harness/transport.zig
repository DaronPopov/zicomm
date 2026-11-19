const std = @import("std");
const z = @import("zicomm");
const t = z.transport;
const egress = @import("egress.zig");
const fixtures = @import("fixtures.zig");
const metrics = @import("metrics.zig");
const independent = @import("../stress/independent.zig");

pub const payload_len = 64;
pub const frame_len = z.frame.header_len + payload_len;
pub const adapter_capacity = 128;
pub const stress_config: Config = .{ .read = 11, .write = 17, .active = egress.occupancy, .streams = egress.streams, .pause = true };

pub const Config = struct {
    read: usize = frame_len,
    write: usize = frame_len,
    active: usize = 1,
    streams: usize = 1,
    pause: bool = false,
};

pub const Measurement = struct { elapsed_ns: u64, result: independent.Result };

fn transfer(sender: *t.Adapter, receiver: *t.Adapter, ingress: *z.ingress.Ingress, bytes: []const u8, output: []u8) !z.frame.Frame {
    var write = t.WriteCursor.init(bytes);
    var read = t.ReadCursor.init(output);
    while (true) {
        var progressed = false;
        if (!write.complete()) {
            switch (write.step(sender)) {
                .progress => progressed = true,
                .would_block => {},
                .failed => |err| return err,
            }
        }
        switch (try read.fill(receiver)) {
            .progress => {
                const fed = ingress.feed(read.remaining());
                try read.consume(fed.consumed);
                if (read.remaining().len != 0) return error.BadTransfer;
                switch (fed.event) {
                    .incomplete => {},
                    .pending => {
                        if (!write.complete()) return error.BadTransfer;
                        return ingress.accept_pending();
                    },
                    else => return error.BadTransfer,
                }
                progressed = true;
            },
            .would_block => {},
            .end_of_stream => return error.UnexpectedEOF,
            .failed => |err| return err,
        }
        if (!progressed) return error.NoProgress;
    }
}

pub fn run(io: ?std.Io, seed: u64, frames: usize, config: Config) !Measurement {
    var tx_storage: z.session.Storage = .{};
    var tx_slots: [egress.capacity]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_storage, &tx_slots, 1);
    var tx_keys: [egress.capacity]z.session.StreamHandle = undefined;
    var rx_storage: z.session.Storage = .{};
    var rx_slots: [egress.capacity]z.session.Slot = undefined;
    const rx = try z.session.Session.init(&rx_storage, &rx_slots, 1);
    var rx_keys: [egress.capacity]z.session.StreamHandle = undefined;
    for (tx_keys[0..config.active], rx_keys[0..config.active], 1..) |*send_key, *recv_key, id| {
        send_key.* = try tx.admit_stream(@intCast(id));
        recv_key.* = try rx.admit_stream(@intCast(id));
    }
    var outbound: z.egress.Storage = .{};
    var wire: [frame_len]u8 = undefined;
    const writer = z.egress.Egress.init(&outbound, tx, &wire);
    var inbound: z.ingress.Storage = .{};
    var workspace: [payload_len]u8 = undefined;
    const ingress = z.ingress.Ingress.init(&inbound, rx, &workspace);

    var link_buf: [adapter_capacity]u8 = undefined;
    var link = t.memory.Pipe.init(&link_buf);
    var reverse = t.memory.Pipe.init(&.{});
    var send_endpoint = t.memory.Endpoint.init(&reverse, &link, .{ .max_write = config.write });
    var recv_endpoint = t.memory.Endpoint.init(&link, &reverse, .{ .max_read = config.read });
    var sender = send_endpoint.adapter();
    var receiver = recv_endpoint.adapter();
    defer sender.close();
    defer receiver.close();
    var buffer: [frame_len]u8 = undefined;
    var payload: [payload_len]u8 = @splat(@truncate(seed));
    var checksum: u64 = 0;
    const began = if (io) |clock| std.Io.Clock.awake.now(clock) else std.Io.Timestamp.zero;
    for (0..frames) |i| {
        const id = config.active - config.streams + 1 + i % config.streams;
        const sequence = i / config.streams;
        payload[payload.len - 1] = @truncate(seed +% i);
        try writer.prepare(tx_keys[id - 1], egress.kind, 0, &payload);
        const committed = try writer.commit_prepared();
        if (committed.sequence != sequence) return error.BadSequence;
        if (config.pause) {
            send_endpoint.config.write_blocks = 1;
            recv_endpoint.config.read_blocks = 1;
            var before = t.WriteCursor.init(committed.bytes);
            if (before.step(&sender) != .would_block or before.offset != 0 or receiver.read(&buffer) != .would_block)
                return error.BadBackpressure;
        }
        const accepted = try transfer(&sender, &receiver, ingress, committed.bytes, &buffer);
        std.mem.doNotOptimizeAway(accepted.payload.ptr);
        if (accepted.header.stream_id != id or accepted.header.sequence != sequence or
            !std.mem.eql(u8, &payload, accepted.payload)) return error.BadFrame;
        if (config.pause and ingress.feed("").event != .awaiting_settlement) return error.BadBackpressure;
        checksum +%= id +% accepted.header.sequence +% accepted.payload[payload.len - 1];
        try ingress.settle();
        try writer.settle_handoff();
    }
    const elapsed = if (io) |clock| try metrics.elapsed(began, std.Io.Clock.awake.now(clock)) else 0;
    if (sender.shutdown_write() != .success or receiver.read(&buffer) != .end_of_stream)
        return error.BadShutdown;
    try ingress.finish();
    for (tx_keys[0..config.active], rx_keys[0..config.active]) |send_key, recv_key| {
        try fixtures.close_stream(tx, send_key);
        try fixtures.close_stream(rx, recv_key);
    }
    try tx.begin_close();
    try tx.finish_close();
    try rx.begin_close();
    try rx.finish_close();
    return .{ .elapsed_ns = elapsed, .result = .{
        .counts = .{ .ops = frames, .payload_bytes = frames * payload_len },
        .checksum = checksum,
    } };
}

pub fn expected(seed: u64, frames: usize, config: Config) independent.Result {
    return egress.expected(seed, frames, payload_len, config.active, config.streams);
}

test "seeded multistream reference adapter schedules preserve ordered frames" {
    for (0..12) |i| {
        const seed = 0x13ab00 + i;
        var prng = std.Random.DefaultPrng.init(seed);
        const random = prng.random();
        const config: Config = .{
            .read = random.intRangeAtMost(usize, 1, frame_len),
            .write = random.intRangeAtMost(usize, 1, frame_len),
            .active = 5,
            .streams = 3,
            .pause = random.boolean(),
        };
        const observed = run(null, seed, 79, config) catch |err| {
            std.debug.print("transport seed 0x{x}\n", .{seed});
            return err;
        };
        try std.testing.expectEqual(expected(seed, 79, config), observed.result);
    }
}
