const std = @import("std");
const z = @import("zicomm");
const fixture = @import("fixture.zig");
const scenarios = @import("scenarios.zig");
const metrics = @import("../harness/metrics.zig");
const reporting = @import("../harness/report.zig");

const useful_bytes = 64 * 1024 * 1024;

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args.deinit();
    _ = args.next();
    var count: usize = 5;
    var json = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--samples")) {
            count = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
        } else return error.InvalidArgument;
    }
    if (count < 5 or count > metrics.max_samples or count % 2 == 0) return error.InvalidSampleCount;
    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try run(init.io, init.gpa, count, .{
        .writer = &stdout.interface,
        .json = json,
        .logical_cpus = std.Thread.getCpuCount() catch 0,
        .clock_resolution_ns = (try std.Io.Clock.awake.resolution(init.io)).nanoseconds,
    });
    try stdout.interface.flush();
}

fn run(io: std.Io, allocator: std.mem.Allocator, count: usize, output: reporting.Output) !void {
    // Warm each fixture with the same volume and schedule as the samples.
    for (std.enums.values(fixture.Work)) |work| {
        for (fixture.payload_sizes) |len| {
            const delivered = useful_bytes / len;
            const frames = if (work == .failure) 2 * delivered else delivered;
            const latencies = try allocator.alloc(u64, delivered);
            defer allocator.free(latencies);
            var baseline: ?f64 = null;
            for (fixture.capacities) |capacity| {
                var f = try fixture.Fixture.allocate(allocator, capacity, len);
                defer f.free(allocator);
                try f.reset(work, 1);
                const warm = try scenarios.run(&f, work, frames, io, latencies);
                try f.finish(work);
                var samples: [metrics.max_samples]reporting.Sample = undefined;
                var timings: [metrics.max_samples]reporting.ActiveTiming = undefined;
                for (samples[0..count], timings[0..count], 2..) |*sample, *timing, lifetime| {
                    try f.reset(work, lifetime);
                    const observed = try scenarios.run(&f, work, frames, io, latencies);
                    try f.finish(work);
                    if (!std.meta.eql(warm.counts, observed.counts)) return error.NonDeterministicProgress;
                    sample.* = .{ .elapsed_ns = observed.elapsed_ns };
                    timing.* = .{
                        .cpu_time_ns = observed.cpu_time_ns,
                        .p50_frame_latency_ns = observed.p50_frame_latency_ns,
                        .p99_frame_latency_ns = observed.p99_frame_latency_ns,
                    };
                }
                const wire = len + z.frame.header_len;
                const rate = try output.writeActive(.{
                    .workload = @tagName(work),
                    .payload_bytes_per_op = len,
                    .capacity = capacity,
                    .occupancy = warm.counts.observed_peak_active_frames,
                    .chunk_bytes = if (work == .partial) fixture.short_read else fixture.pipe_bytes,
                    .write_chunk_bytes = if (work == .partial) fixture.short_write else fixture.pipe_bytes,
                    .adapter_capacity = fixture.pipe_bytes,
                    .framed_bytes_per_op = wire,
                    .working_set_bytes_per_worker = f.allocatedBytes() + latencies.len * @sizeOf(u64),
                    .iterations = frames,
                    .counts = .{ .ops = delivered, .payload_bytes = useful_bytes },
                    .checksum = warm.counts.checksum,
                    .samples = samples[0..count],
                }, .{
                    .nominal_payload_capacity = capacity * len,
                    .allocated_fixture_bytes = f.allocatedBytes(),
                    .total_framed_bytes = delivered * wire,
                    .progress = warm.counts,
                    .timing = timings[0..count],
                }, baseline);
                if (baseline == null) baseline = rate;
            }
        }
    }
}
