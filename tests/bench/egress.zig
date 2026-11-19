const std = @import("std");
const z = @import("zicomm");
const egress = @import("../harness/egress.zig");
const fixtures = @import("../harness/fixtures.zig");
const metrics = @import("../harness/metrics.zig");
const reporting = @import("../harness/report.zig");

const Phase = enum { prepare, commit, settle };

fn phase_sample(io: std.Io, seed: u64, frames: usize, phase: Phase) !egress.Measurement {
    const batch = 64;
    const len = egress.small_payload;
    var backing: z.session.Storage = .{};
    var slots: [egress.capacity]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    const key = try session.admit_stream(1);
    var storage: [batch]z.egress.Storage = undefined;
    var wire: [batch][z.frame.header_len + len]u8 = undefined;
    var coords: [batch]*z.egress.Egress = undefined;
    for (&coords, &storage, &wire) |*coord, *slot, *buf| coord.* = z.egress.Egress.init(slot, session, buf);

    var elapsed: u64 = 0;
    var checksum: u64 = 0;
    var offset: usize = 0;
    while (offset < frames) {
        const count: usize = @min(batch, frames - offset);
        const selected = coords[0..count];
        var committed: [batch]z.egress.Committed = undefined;
        var began = std.Io.Timestamp.zero;
        var ended = std.Io.Timestamp.zero;
        if (phase == .prepare) began = std.Io.Clock.awake.now(io);
        for (selected, 0..) |coord, i| {
            const payload = [_]u8{@truncate(seed +% offset +% i)} ** len;
            try coord.prepare(key, egress.kind, 0, &payload);
        }
        if (phase == .prepare) ended = std.Io.Clock.awake.now(io);
        if (phase == .commit) began = std.Io.Clock.awake.now(io);
        for (selected, committed[0..count]) |coord, *view| view.* = try coord.commit_prepared();
        if (phase == .commit) ended = std.Io.Clock.awake.now(io);
        for (committed[0..count], 0..) |view, i| {
            const expected: u8 = @truncate(seed +% offset +% i);
            std.mem.doNotOptimizeAway(view.bytes.ptr);
            const decoded = try z.codec.decode(view.bytes);
            if (view.sequence != offset + i or decoded.header.sequence != view.sequence or
                !std.mem.allEqual(u8, decoded.payload, expected)) return error.BadOutbound;
            checksum +%= 1 +% view.sequence +% expected;
        }
        // The immutable byte views are released before settlement.
        if (phase == .settle) began = std.Io.Clock.awake.now(io);
        for (selected) |coord| try coord.settle_handoff();
        if (phase == .settle) ended = std.Io.Clock.awake.now(io);
        elapsed = try std.math.add(u64, elapsed, try metrics.interval(began, ended));
        offset += count;
    }
    try fixtures.close_stream(session, key);
    try session.begin_close();
    try session.finish_close();
    return .{ .elapsed_ns = elapsed, .result = .{
        .counts = .{ .ops = frames, .payload_bytes = frames * len },
        .checksum = checksum,
    } };
}

pub fn run(io: std.Io, scale: usize, count: usize, output: reporting.Output) !void {
    const Work = struct {
        name: []const u8,
        len: usize = egress.small_payload,
        active: usize = 1,
        mix: usize = 1,
        round_trip: bool = false,
        phase: ?Phase = null,
        frames: usize = 32_768,
    };
    const cases = [_]Work{
        .{ .name = "egress_prepare", .phase = .prepare },
        .{ .name = "egress_commit", .phase = .commit },
        .{ .name = "egress_settle", .phase = .settle },
        .{ .name = "egress_complete" },
        .{ .name = "egress_max_payload", .len = z.frame.max_payload_len, .frames = 8_192 },
        .{ .name = "egress_interleaved", .active = egress.occupancy, .mix = egress.streams },
        .{ .name = "egress_round_trip", .active = egress.occupancy, .mix = egress.streams, .round_trip = true, .frames = 16_384 },
    };
    for (cases) |work| {
        const frames = work.frames * scale;
        const warm_count = frames / 10;
        const warm = if (work.phase) |phase|
            try phase_sample(io, fixtures.seed, warm_count, phase)
        else
            try egress.run(null, fixtures.seed, warm_count, work.len, work.active, work.mix, work.round_trip);
        if (!std.meta.eql(egress.expected(fixtures.seed, warm_count, work.len, work.active, work.mix), warm.result))
            return error.BenchmarkMismatch;
        const expected = egress.expected(fixtures.seed, frames, work.len, work.active, work.mix);
        var samples: [metrics.max_samples]reporting.Sample = undefined;
        for (samples[0..count]) |*sample| {
            const measured = if (work.phase) |phase|
                try phase_sample(io, fixtures.seed, frames, phase)
            else
                try egress.run(io, fixtures.seed, frames, work.len, work.active, work.mix, work.round_trip);
            if (!std.meta.eql(expected, measured.result)) return error.BenchmarkMismatch;
            sample.* = .{ .elapsed_ns = measured.elapsed_ns };
        }
        _ = try output.write(.{
            .workload = work.name,
            .iterations = frames,
            .counts = expected.counts,
            .checksum = expected.checksum,
            .samples = samples[0..count],
            .payload_bytes_per_op = work.len,
            .framed_bytes_per_op = z.frame.header_len + work.len,
            .capacity = egress.capacity,
            .occupancy = work.active,
            .chunk_bytes = if (work.round_trip) egress.round_trip_chunk else 0,
        }, null);
    }
}
