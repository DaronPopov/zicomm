const std = @import("std");
const ingress = @import("../harness/ingress.zig");
const fixtures = @import("../harness/fixtures.zig");
const metrics = @import("../harness/metrics.zig");
const reporting = @import("../harness/report.zig");

pub fn run(io: std.Io, scale: usize, count: usize, output: reporting.Output) !void {
    const Work = struct { name: []const u8, config: ingress.Config, frames: usize };
    const cases = [_]Work{
        .{ .name = "ingress_complete", .config = .{ .chunk = ingress.frame_len, .streams = 1, .active = 1, .pause = false }, .frames = 32_768 },
        .{ .name = "ingress_fragmented", .config = .{ .chunk = 17, .streams = 1, .active = 1, .pause = false }, .frames = 16_384 },
        .{ .name = "ingress_bytewise", .config = .{ .chunk = 1, .streams = 1, .active = 1, .pause = false }, .frames = 8_192 },
        .{ .name = "ingress_interleaved", .config = .{ .pause = false }, .frames = 32_768 },
        .{ .name = "ingress_backpressure", .config = .{}, .frames = 32_768 },
    };
    for (cases) |work| {
        const frames = work.frames * scale;
        const warmup = try ingress.run(null, fixtures.seed, frames / 10, work.config);
        if (!std.meta.eql(ingress.expected(fixtures.seed, frames / 10, work.config), warmup.result))
            return error.BenchmarkMismatch;
        const expected = ingress.expected(fixtures.seed, frames, work.config);
        var samples: [metrics.max_samples]reporting.Sample = undefined;
        for (samples[0..count]) |*sample| {
            const measured = try ingress.run(io, fixtures.seed, frames, work.config);
            if (!std.meta.eql(expected, measured.result)) return error.BenchmarkMismatch;
            sample.* = .{ .elapsed_ns = measured.elapsed_ns };
        }
        _ = try output.write(.{
            .workload = work.name,
            .iterations = frames,
            .counts = expected.counts,
            .checksum = expected.checksum,
            .samples = samples[0..count],
            .payload_bytes_per_op = ingress.payload_len,
            .framed_bytes_per_op = ingress.frame_len,
            .capacity = ingress.capacity,
            .occupancy = work.config.active,
            .chunk_bytes = work.config.chunk,
        }, null);
    }
}
