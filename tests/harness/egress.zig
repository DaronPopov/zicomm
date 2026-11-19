const std = @import("std");
const z = @import("zicomm");
const fixtures = @import("fixtures.zig");
const independent = @import("../stress/independent.zig");

pub const small_payload = 64;
pub const capacity = 32;
pub const occupancy = 24;
pub const streams = 4;
pub const round_trip_chunk = 17;
pub const kind = @intFromEnum(z.protocol.Kind.data);

pub const Measurement = struct { elapsed_ns: u64, result: independent.Result };

fn transfer(ingress: *z.ingress.Ingress, wire: []const u8) !z.frame.Frame {
    var position: usize = 0;
    while (position < wire.len) {
        const end = @min(position + round_trip_chunk, wire.len);
        const result = ingress.feed(wire[position..end]);
        if (result.consumed != end - position) return error.BadTransfer;
        const expected_event: std.meta.Tag(@FieldType(z.ingress.Result, "event")) =
            if (end == wire.len) .pending else .incomplete;
        if (std.meta.activeTag(result.event) != expected_event) return error.BadTransfer;
        position = end;
    }
    return ingress.accept_pending();
}

pub fn run(io: ?std.Io, seed: u64, frames: usize, len: usize, active: usize, mix: usize, round_trip: bool) !Measurement {
    var tx_storage: z.session.Storage = .{};
    var tx_slots: [capacity]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_storage, &tx_slots, 1);
    var keys: [capacity]z.session.StreamHandle = undefined;
    for (keys[0..active], 1..) |*key, id| key.* = try tx.admit_stream(@intCast(id));
    var egress_storage: z.egress.Storage = .{};
    var wire: [z.frame.header_len + z.frame.max_payload_len]u8 = undefined;
    const egress = z.egress.Egress.init(&egress_storage, tx, wire[0 .. z.frame.header_len + len]);
    var rx_storage: z.session.Storage = .{};
    var rx_slots: [capacity]z.session.Slot = undefined;
    var rx_keys: [capacity]z.session.StreamHandle = undefined;
    var ingress_storage: z.ingress.Storage = .{};
    var workspace: [z.frame.max_payload_len]u8 = undefined;
    const inbound = if (round_trip) blk: {
        const rx = try z.session.Session.init(&rx_storage, &rx_slots, 1);
        for (rx_keys[0..active], 1..) |*key, id| key.* = try rx.admit_stream(@intCast(id));
        break :blk .{ rx, z.ingress.Ingress.init(&ingress_storage, rx, workspace[0..len]) };
    } else null;

    var payload: [z.frame.max_payload_len]u8 = undefined;
    @memset(payload[0..len], @truncate(seed));
    var checksum: u64 = 0;
    const began = if (io) |clock| std.Io.Clock.awake.now(clock) else std.Io.Timestamp.zero;
    for (0..frames) |i| {
        const id = active - mix + 1 + i % mix;
        const sequence = i / mix;
        const token: u8 = @truncate(seed +% i);
        payload[len - 1] = token;
        try egress.prepare(keys[id - 1], kind, 0, payload[0..len]);
        const committed = try egress.commit_prepared();
        std.mem.doNotOptimizeAway(committed.bytes.ptr);
        if (committed.sequence != sequence or committed.bytes.len != z.frame.header_len + len or
            committed.bytes[committed.bytes.len - 1] != token) return error.BadOutbound;
        if (inbound) |endpoint| {
            const receiver = endpoint[1];
            const reached = try transfer(receiver, committed.bytes);
            if (reached.header.stream_id != id or reached.header.sequence != sequence or
                !std.mem.eql(u8, reached.payload, payload[0..len])) return error.BadRoundTrip;
            try receiver.settle();
        }
        checksum +%= id +% committed.sequence +% committed.bytes[committed.bytes.len - 1];
        try egress.settle_handoff();
    }
    const elapsed = if (io) |clock|
        try @import("metrics.zig").elapsed(began, std.Io.Clock.awake.now(clock))
    else
        0;
    for (keys[0..active]) |key| try fixtures.close_stream(tx, key);
    try tx.begin_close();
    try tx.finish_close();
    if (inbound) |endpoint| {
        const receiver = endpoint[1];
        try receiver.finish();
        const rx = endpoint[0];
        for (rx_keys[0..active]) |key| try fixtures.close_stream(rx, key);
        try rx.begin_close();
        try rx.finish_close();
    }
    return .{ .elapsed_ns = elapsed, .result = .{
        .counts = .{ .ops = frames, .payload_bytes = frames * len },
        .checksum = checksum,
    } };
}

pub fn expected(seed: u64, frames: usize, len: usize, active: usize, mix: usize) independent.Result {
    var checksum: u64 = 0;
    for (0..frames) |i| {
        checksum +%= (active - mix + 1 + i % mix) +% (i / mix) +% @as(u8, @truncate(seed +% i));
    }
    return .{ .counts = .{ .ops = frames, .payload_bytes = frames * len }, .checksum = checksum };
}
