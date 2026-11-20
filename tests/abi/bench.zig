const std = @import("std");
const z = @import("zicomm");
const c = @cImport(@cInclude("zicomm/zicomm.h"));
const builtin = @import("builtin");

const iterations = 100_000;
const sample_count = 5;
const clock = std.Io.Clock.awake;

fn require(value: c.zicomm_status) !void {
    if (value != c.ZICOMM_OK) return error.AbiBenchmark;
}

const Measurement = struct { ns: f64, checksum: u64 };

fn encode(io: std.Io, comptime abi: bool, count: usize) !Measurement {
    var payload: [64]u8 = @splat(0x47);
    var dest: [88]u8 = undefined;
    var sum: u64 = 0;
    const begin = clock.now(io);
    for (0..count) |i| {
        payload[63] = @truncate(i *% 17);
        const seq: u64 = @intCast(i);
        if (abi) {
            const h: c.zicomm_header = .{
                .sequence = seq,
                .stream_id = 1,
                .payload_len = 64,
                .version = 1,
                .kind = c.ZICOMM_KIND_DATA,
                .flags = 0,
                .reserved = 0,
            };
            var written: usize = 0;
            try require(c.zicomm_frame_encode(&h, &payload, payload.len, &dest, dest.len, &written));
            if (written != dest.len) return error.Length;
        } else {
            const bytes = try z.codec.encode(&dest, .{
                .header = .{ .version = z.protocol.v1, .kind = .data, .flags = 0, .stream_id = 1, .sequence = seq, .len = 64 },
                .payload = &payload,
            });
            if (bytes.len != dest.len) return error.Length;
        }
        std.mem.doNotOptimizeAway(&dest);
        sum += @as(u64, dest[19]) + dest[87];
    }
    return measure(begin, io, count, sum);
}

fn decode(io: std.Io, comptime abi: bool, count: usize) !Measurement {
    var payload: [64]u8 = @splat(0x47);
    var corpus: [256][88]u8 = undefined;
    for (&corpus, 0..) |*frame, i| {
        payload[63] = @truncate(i *% 17);
        _ = try z.codec.encode(frame, .{
            .header = .{ .version = z.protocol.v1, .kind = .data, .flags = 0, .stream_id = 1, .sequence = i, .len = 64 },
            .payload = &payload,
        });
    }
    std.mem.doNotOptimizeAway(&corpus);
    var sum: u64 = 0;
    const begin = clock.now(io);
    for (0..count) |i| {
        const encoded = &corpus[i % corpus.len];
        if (abi) {
            var frame: c.zicomm_frame = undefined;
            try require(c.zicomm_frame_decode(encoded, encoded.len, &frame));
            if (frame.payload.len != payload.len) return error.Length;
            sum += frame.header.sequence + frame.payload.data[63];
        } else {
            const frame = try z.codec.decode(encoded);
            if (frame.payload.len != payload.len) return error.Length;
            sum += frame.header.sequence + frame.payload[63];
        }
    }
    return measure(begin, io, count, sum);
}

fn session_lifecycle(io: std.Io, comptime abi: bool, count: usize) !Measurement {
    var result: u64 = 0;
    var bytes: [4096]u8 align(64) = undefined;
    var storage: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    if (abi) {
        var requirements: c.zicomm_requirements = undefined;
        try require(c.zicomm_session_requirements(1, &requirements));
        if (requirements.size > bytes.len or requirements.alignment > 64) return error.Storage;
    }
    const begin = clock.now(io);
    for (0..count) |i| {
        if (abi) {
            var session: ?*c.zicomm_session = null;
            try require(c.zicomm_session_init(&bytes, bytes.len, 1, i + 1, &session));
            var key: c.zicomm_stream = undefined;
            try require(c.zicomm_stream_open(session, 1, &key));
            std.mem.doNotOptimizeAway(&bytes);
            try require(c.zicomm_stream_begin_close(session, &key));
            try require(c.zicomm_stream_finish_close(session, &key));
            try require(c.zicomm_stream_retire(session, &key));
            try require(c.zicomm_session_begin_close(session));
            try require(c.zicomm_session_finish_close(session));
            try require(c.zicomm_session_release(session));
            std.mem.doNotOptimizeAway(&bytes);
        } else {
            const session = try z.session.Session.init(&storage, &slots, i + 1);
            const key = try session.admit_stream(1);
            std.mem.doNotOptimizeAway(&storage);
            std.mem.doNotOptimizeAway(&slots);
            try session.begin_stream_close(key);
            try session.finish_stream_close(key);
            try session.retire_settled(key);
            try session.begin_close();
            try session.finish_close();
            std.mem.doNotOptimizeAway(&storage);
            std.mem.doNotOptimizeAway(&slots);
        }
        result += 1;
    }
    return measure(begin, io, count, result);
}

fn measure(begin: std.Io.Timestamp, io: std.Io, count: usize, sum: u64) Measurement {
    return .{
        .ns = @as(f64, @floatFromInt(begin.durationTo(clock.now(io)).nanoseconds)) / @as(f64, @floatFromInt(count)),
        .checksum = sum,
    };
}

fn zig_pipeline(io: std.Io, count: usize) !Measurement {
    var tx_store: z.session.Storage = .{};
    var rx_store: z.session.Storage = .{};
    var tx_slots: [1]z.session.Slot = undefined;
    var rx_slots: [1]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_store, &tx_slots, 1);
    const rx = try z.session.Session.init(&rx_store, &rx_slots, 1);
    const key = try tx.admit_stream(1);
    _ = try rx.admit_stream(1);
    var in_store: z.ingress.Storage = .{};
    var out_store: z.egress.Storage = .{};
    var scratch: [64]u8 = undefined;
    var wire: [88]u8 = undefined;
    const send = z.egress.Egress.init(&out_store, tx, &wire);
    const recv = z.ingress.Ingress.init(&in_store, rx, &scratch);
    var payload: [64]u8 = @splat(0x47);
    var sum: u64 = 0;
    const begin = clock.now(io);
    for (0..count) |i| {
        payload[63] = @truncate(i *% 17);
        try send.prepare(key, @intFromEnum(z.protocol.Kind.data), 0, &payload);
        const committed = try send.commit_prepared();
        const fed = recv.feed(committed.bytes);
        if (fed.consumed != wire.len or fed.event != .pending) return error.Feed;
        const view = try recv.accept_pending();
        if (view.header.sequence != i or view.payload.len != payload.len) return error.Sequence;
        std.mem.doNotOptimizeAway(view.payload);
        sum += view.payload[63];
        try recv.settle();
        try send.settle_handoff();
    }
    return measure(begin, io, count, sum);
}

fn abi_pipeline(io: std.Io, count: usize) !Measurement {
    var sr: c.zicomm_requirements = undefined;
    var ir: c.zicomm_requirements = undefined;
    var er: c.zicomm_requirements = undefined;
    try require(c.zicomm_session_requirements(1, &sr));
    try require(c.zicomm_ingress_requirements(&ir));
    try require(c.zicomm_egress_requirements(&er));
    var tx_store: [4096]u8 align(64) = undefined;
    var rx_store: [4096]u8 align(64) = undefined;
    var in_store: [4096]u8 align(64) = undefined;
    var out_store: [4096]u8 align(64) = undefined;
    for ([_]c.zicomm_requirements{ sr, ir, er }) |r| {
        if (r.size > 4096 or r.alignment > 64) return error.Storage;
    }
    var tx: ?*c.zicomm_session = null;
    var rx: ?*c.zicomm_session = null;
    try require(c.zicomm_session_init(&tx_store, tx_store.len, 1, 1, &tx));
    try require(c.zicomm_session_init(&rx_store, rx_store.len, 1, 1, &rx));
    var key: c.zicomm_stream = undefined;
    var recv_key: c.zicomm_stream = undefined;
    try require(c.zicomm_stream_open(tx, 1, &key));
    try require(c.zicomm_stream_open(rx, 1, &recv_key));
    var scratch: [64]u8 = undefined;
    var wire: [88]u8 = undefined;
    var send: ?*c.zicomm_egress = null;
    var recv: ?*c.zicomm_ingress = null;
    try require(c.zicomm_egress_init(tx, &out_store, out_store.len, &wire, wire.len, &send));
    try require(c.zicomm_ingress_init(rx, &in_store, in_store.len, &scratch, scratch.len, &recv));
    var payload: [64]u8 = @splat(0x47);
    var sum: u64 = 0;
    const begin = clock.now(io);
    for (0..count) |i| {
        payload[63] = @truncate(i *% 17);
        try require(c.zicomm_egress_prepare(send, &key, c.ZICOMM_KIND_DATA, 0, &payload, payload.len));
        var committed: c.zicomm_commit = undefined;
        try require(c.zicomm_egress_commit(send, &committed));
        var used: usize = 0;
        var event: u32 = 0;
        try require(c.zicomm_ingress_feed(recv, committed.bytes.data, committed.bytes.len, &used, &event));
        if (used != wire.len or event != c.ZICOMM_PENDING) return error.Feed;
        var view: c.zicomm_frame = undefined;
        try require(c.zicomm_ingress_accept(recv, &view));
        if (view.header.sequence != i or view.payload.len != payload.len) return error.Sequence;
        std.mem.doNotOptimizeAway(view.payload.data[0..view.payload.len]);
        sum += view.payload.data[63];
        try require(c.zicomm_ingress_settle(recv));
        try require(c.zicomm_egress_settle(send));
    }
    const measurement = measure(begin, io, count, sum);
    try require(c.zicomm_ingress_finish(recv));
    try require(c.zicomm_ingress_release(recv));
    try require(c.zicomm_egress_release(send));
    for ([_]?*c.zicomm_session{ tx, rx }, [_]c.zicomm_stream{ key, recv_key }) |session, stream| {
        try require(c.zicomm_stream_begin_close(session, &stream));
        try require(c.zicomm_stream_finish_close(session, &stream));
        try require(c.zicomm_stream_retire(session, &stream));
        try require(c.zicomm_session_begin_close(session));
        try require(c.zicomm_session_finish_close(session));
        try require(c.zicomm_session_release(session));
    }
    return measurement;
}

pub fn main(init: std.process.Init) !void {
    const version = c.zicomm_abi_version();
    std.debug.print("ABI {d}.{d}.{d} {s} {s}-{s} 64 B samples={d} iterations={d}\n", .{
        version >> 24,          (version >> 16) & 0xff,     version & 0xffff,
        @tagName(builtin.mode), @tagName(builtin.cpu.arch), @tagName(builtin.os.tag),
        sample_count,           iterations,
    });
    var samples: [8][sample_count]f64 = undefined;
    for (0..sample_count + 1) |sample| {
        const count: usize = if (sample == 0) 2000 else iterations;
        const rows = [_]Measurement{
            try encode(init.io, false, count),            try encode(init.io, true, count),
            try decode(init.io, false, count),            try decode(init.io, true, count),
            try session_lifecycle(init.io, false, count), try session_lifecycle(init.io, true, count),
            try zig_pipeline(init.io, count),             try abi_pipeline(init.io, count),
        };
        for (0..rows.len / 2) |i| {
            if (rows[i * 2].checksum != rows[i * 2 + 1].checksum) return error.Checksum;
        }
        if (sample != 0) for (rows, 0..) |value, i| {
            samples[i][sample - 1] = value.ns;
        };
    }
    const names = [_][]const u8{
        "Zig encode",         "C ABI encode",         "Zig decode",         "C ABI decode",
        "Zig session/stream", "C ABI session/stream", "Zig ingress/egress", "C ABI ingress/egress",
    };
    for (&samples, names) |*values, name| {
        std.mem.sort(f64, values, {}, comptime std.sort.asc(f64));
        std.debug.print("{s}: median {d:.1} ns/op (min {d:.1}, max {d:.1})\n", .{
            name, values[sample_count / 2], values[0], values[sample_count - 1],
        });
    }
}
