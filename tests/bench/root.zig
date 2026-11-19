const std = @import("std");
const z = @import("zicomm");
const metrics = @import("../harness/metrics.zig");
const fixtures = @import("../harness/fixtures.zig");

const sample_count = 5;
const registry_capacity = 32;
const lookup_occupancy = 24;

const Work = enum {
    encode,
    decode,
    receive_complete,
    receive_fragmented,
    receive_bytewise,
    receive_coalesced,
    stream_commit,
    stream_admit,
    stream_independent,
    registry_admit,
    registry_handle,
    registry_wire,
    registry_commit,
    registry_retire_reuse,
};

const Sample = struct { ns: u64, checksum: u64 };

fn validate(iterations: usize, payload_len: usize) !void {
    if (iterations == 0 or iterations > 4_000_000 or payload_len > z.frame.max_payload_len)
        return error.InvalidBenchmarkConfig;
}

fn wire_sample(comptime work: Work, io: std.Io, iterations: usize, len: usize) !Sample {
    var payload: [z.frame.max_payload_len]u8 = undefined;
    var rng = std.Random.DefaultPrng.init(fixtures.seed);
    rng.random().bytes(payload[0..len]);
    const value: z.frame.Frame = .{ .header = fixtures.header(1, 7, len), .payload = payload[0..len] };
    var wire: [2 * (z.frame.header_len + z.frame.max_payload_len)]u8 = undefined;
    const input = try z.codec.encode(&wire, value);
    const input_len = input.len;
    var receive_buf: [z.frame.max_payload_len]u8 = undefined;
    var receiver = z.frame.Receiver.init(&receive_buf);
    if (work == .receive_coalesced) @memcpy(wire[input_len..][0..input_len], input);

    var checksum: u64 = 0;
    const began = std.Io.Clock.awake.now(io);
    for (0..iterations) |_| {
        switch (work) {
            .encode => {
                const encoded = try z.codec.encode(&wire, value);
                std.mem.doNotOptimizeAway(encoded.ptr);
                checksum +%= encoded[encoded.len - 1];
            },
            .decode => {
                std.mem.doNotOptimizeAway(input.ptr);
                const decoded = try z.codec.decode(input);
                checksum +%= decoded.header.sequence +% decoded.header.len;
            },
            .receive_complete => checksum +%= try fixtures.receive(&receiver, input, input_len, 1),
            .receive_fragmented => checksum +%= try fixtures.receive(&receiver, input, 17, 1),
            .receive_bytewise => checksum +%= try fixtures.receive(&receiver, input, 1, 1),
            .receive_coalesced => checksum +%= try fixtures.receive(&receiver, wire[0 .. input_len * 2], input_len * 2, 2),
            else => unreachable,
        }
    }
    return .{ .ns = try metrics.elapsed(began, std.Io.Clock.awake.now(io)), .checksum = checksum };
}

fn stream_sample(comptime work: Work, io: std.Io, iterations: usize) !Sample {
    var storage_a: z.stream.Storage = .{};
    var storage_b: z.stream.Storage = .{};
    const a = try z.stream.Stream.init(&storage_a, 1);
    const b = try z.stream.Stream.init(&storage_b, 2);
    var checksum: u64 = 0;
    const began = std.Io.Clock.awake.now(io);
    for (0..iterations) |i| {
        switch (work) {
            .stream_commit => {
                checksum +%= try a.commit(1);
                std.mem.doNotOptimizeAway(a);
            },
            .stream_admit => {
                try a.admit(fixtures.header(1, i, 0));
                std.mem.doNotOptimizeAway(a);
            },
            .stream_independent => {
                checksum +%= try a.commit(1);
                checksum +%= try b.commit(2);
                std.mem.doNotOptimizeAway(a);
                std.mem.doNotOptimizeAway(b);
            },
            else => unreachable,
        }
    }
    const ended = std.Io.Clock.awake.now(io);
    try a.begin_close();
    try a.finish_close();
    try b.begin_close();
    try b.finish_close();
    return .{ .ns = try metrics.elapsed(began, ended), .checksum = checksum };
}

fn registry_sample(comptime work: Work, io: std.Io, iterations: usize) !Sample {
    var backing: z.session.Storage = .{};
    var slots: [registry_capacity]z.session.Slot = undefined;
    var checksum: u64 = 0;
    if (work == .registry_admit) {
        var ns: u64 = 0;
        var done: usize = 0;
        while (done < iterations) {
            const session = try z.session.Session.init(&backing, &slots, done + 1);
            var keys: [registry_capacity]z.session.StreamHandle = undefined;
            const batch = @min(iterations - done, keys.len);
            const began = std.Io.Clock.awake.now(io);
            for (keys[0..batch], 1..) |*key, id| {
                key.* = try session.admit_stream(@intCast(id));
                std.mem.doNotOptimizeAway(session);
                checksum +%= key.generation +% key.slot;
            }
            const difference = began.durationTo(std.Io.Clock.awake.now(io)).nanoseconds;
            ns = try std.math.add(u64, ns, std.math.cast(u64, difference) orelse return error.Overflow);
            for (keys[0..batch]) |key| try fixtures.close_stream(session, key);
            try session.begin_close();
            try session.finish_close();
            done += batch;
        }
        if (ns == 0) return error.ZeroElapsed;
        return .{ .ns = ns, .checksum = checksum };
    }

    const session = try z.session.Session.init(&backing, &slots, 1);
    var key: z.session.StreamHandle = undefined;
    for (1..lookup_occupancy + 1) |id| key = try session.admit_stream(@intCast(id));
    const began = std.Io.Clock.awake.now(io);
    for (0..iterations) |i| {
        switch (work) {
            .registry_handle => checksum +%= (try session.lookup(key)).id,
            .registry_wire => checksum +%= (try session.find(lookup_occupancy)).slot,
            .registry_commit => checksum +%= try session.commit(key),
            .registry_retire_reuse => {
                try fixtures.close_stream(session, key);
                key = try session.admit_stream(@intCast(lookup_occupancy + i + 1));
                checksum +%= key.generation;
            },
            else => unreachable,
        }
        std.mem.doNotOptimizeAway(session);
    }
    const ended = std.Io.Clock.awake.now(io);
    for (1..lookup_occupancy) |id| try fixtures.close_stream(session, try session.find(@intCast(id)));
    try fixtures.close_stream(session, key);
    try session.begin_close();
    try session.finish_close();
    return .{ .ns = try metrics.elapsed(began, ended), .checksum = checksum };
}

fn sample(comptime work: Work, io: std.Io, iterations: usize, len: usize) !Sample {
    return switch (work) {
        .encode, .decode, .receive_complete, .receive_fragmented, .receive_bytewise, .receive_coalesced => wire_sample(work, io, iterations, len),
        .stream_commit, .stream_admit, .stream_independent => stream_sample(work, io, iterations),
        else => registry_sample(work, io, iterations),
    };
}

fn report(comptime work: Work, io: std.Io, iterations: usize, len: usize) !void {
    try validate(iterations, len);
    const warmup = @max(1, iterations / 10);
    const warmed = try sample(work, io, warmup, len);
    std.mem.doNotOptimizeAway(warmed.checksum);
    var times: [sample_count]u64 = undefined;
    var checksum: u64 = 0;
    for (&times) |*time| {
        const measured = try sample(work, io, iterations, len);
        time.* = measured.ns;
        checksum +%= measured.checksum;
    }
    const factor: u64 = switch (work) {
        .receive_coalesced, .stream_independent => 2,
        else => 1,
    };
    const ops = iterations * factor;
    const bytes = ops * len;
    const ns = try metrics.median_ns(&times);
    const rates = try metrics.Rates.calculate(.{ .ops = ops, .payload_bytes = bytes }, ns);
    std.debug.print("{s} | {d} | {d} | {d} | {d} | {d:.0} | {d:.1} | {d:.1} | 0x{x}\n", .{
        @tagName(work), len, iterations, ops, ns, rates.ops_per_s, rates.mib_per_s, rates.ns_per_op, checksum,
    });
}

pub fn run(io: std.Io, extended: bool) !void {
    const scale: usize = if (extended) 8 else 1;
    std.debug.print("serial workers=1 samples={d} scale={d} registry_capacity={d} registry_occupancy=24 (admit: 0..32, retire/reuse: 23..24)\n", .{
        sample_count, scale, registry_capacity,
    });
    std.debug.print("workload | payload B/op | iterations/sample | ops/sample | median ns/sample | ops/s | payload MiB/s | ns/op | checksum\n", .{});
    for ([_]usize{ 0, 64, 4096, z.frame.max_payload_len }) |len| {
        try report(.encode, io, scale * (if (len >= 4096) @as(usize, 8192) else 200_000), len);
        try report(.decode, io, scale * 200_000, len);
    }
    try report(.receive_complete, io, scale * 100_000, 64);
    try report(.receive_fragmented, io, scale * 50_000, 64);
    try report(.receive_bytewise, io, scale * 10_000, 64);
    try report(.receive_coalesced, io, scale * 50_000, 64);
    try report(.stream_commit, io, scale * 200_000, 0);
    try report(.stream_admit, io, scale * 200_000, 0);
    try report(.stream_independent, io, scale * 100_000, 0);
    try report(.registry_admit, io, scale * 32_000, 0);
    try report(.registry_handle, io, scale * 200_000, 0);
    try report(.registry_wire, io, scale * 200_000, 0);
    try report(.registry_commit, io, scale * 200_000, 0);
    try report(.registry_retire_reuse, io, scale * 50_000, 0);
}

test "invalid benchmark configuration rejects zero, oversized payload and iteration count" {
    try std.testing.expectError(error.InvalidBenchmarkConfig, validate(0, 0));
    try std.testing.expectError(error.InvalidBenchmarkConfig, validate(1, z.frame.max_payload_len + 1));
    try std.testing.expectError(error.InvalidBenchmarkConfig, validate(4_000_001, 0));
    try validate(1, z.frame.max_payload_len);
}

test "receive fixtures retain separate workspace and handle coalesced suffixes" {
    var wire: [2 * (z.frame.header_len + 1)]u8 = undefined;
    const frame = try z.codec.encode(&wire, .{ .header = fixtures.header(1, 0, 1), .payload = "x" });
    @memcpy(wire[frame.len..], frame);
    var one: [1]u8 = undefined;
    var two: [1]u8 = undefined;
    var a = z.frame.Receiver.init(&one);
    var b = z.frame.Receiver.init(&two);
    const expected = @as(u64, 2) * (1 + 'x');
    try std.testing.expectEqual(expected, try fixtures.receive(&a, &wire, wire.len, 2));
    try std.testing.expectEqual(expected, try fixtures.receive(&b, &wire, 1, 2));
    try a.finish();
    try b.finish();
}
