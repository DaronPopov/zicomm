const std = @import("std");
const builtin = @import("builtin");
const metrics = @import("metrics.zig");
const fixtures = @import("fixtures.zig");

pub const Sample = struct {
    elapsed_ns: u64,
    spawn_ns: u64 = 0,
    ready_wait_ns: u64 = 0,
    start_spread_ns: u64 = 0,
    completion_spread_ns: u64 = 0,
    join_tail_ns: u64 = 0,
    worker_ns: []const u64 = &.{},
    worker_ops_per_s: []const ?f64 = &.{},
};

pub const ActiveTiming = struct {
    cpu_time_ns: ?u64,
    p50_frame_latency_ns: ?u64,
    p99_frame_latency_ns: ?u64,
};

pub const ActiveSet = struct {
    nominal_payload_capacity: usize,
    allocated_fixture_bytes: usize,
    total_framed_bytes: usize,
    progress: @import("../active_set/scenarios.zig").Counts,
    timing: []const ActiveTiming,
};

pub const Record = struct {
    workload: []const u8,
    workers: usize = 1,
    payload_bytes_per_op: usize = 0,
    capacity: usize = 0,
    occupancy: usize = 0,
    chunk_bytes: usize = 0,
    write_chunk_bytes: usize = 0,
    adapter_capacity: usize = 0,
    framed_bytes_per_op: usize = 0,
    working_set_bytes_per_worker: usize = 0,
    iterations: usize,
    counts: metrics.Counts,
    checksum: u64,
    samples: []const Sample,
    start: []const u8 = "serial",
    layout: []const u8 = "serial",
    job_stride: usize = 0,
};

pub const Output = struct {
    writer: *std.Io.Writer,
    json: bool,
    logical_cpus: usize,
    clock_resolution_ns: i96,

    pub fn write(self: Output, record: Record, baseline: ?f64) !f64 {
        return self.writeRecord(record, baseline, {});
    }

    pub fn writeActive(self: Output, record: Record, active: ActiveSet, baseline: ?f64) !f64 {
        return self.writeRecord(record, baseline, active);
    }

    fn writeRecord(self: Output, record: Record, baseline: ?f64, details: anytype) !f64 {
        const active = @TypeOf(details) != void;
        if (record.samples.len > metrics.max_samples) return error.InvalidSampleCount;
        var durations: [metrics.max_samples]u64 = undefined;
        for (record.samples, durations[0..record.samples.len]) |sample, *ns| ns.* = sample.elapsed_ns;
        const summary = try metrics.summarize(durations[0..record.samples.len]);
        const rates = try metrics.Rates.calculate(record.counts, summary.median_ns);
        const min_rate = (try metrics.Rates.calculate(record.counts, summary.max_ns)).ops_per_s;
        const max_rate = (try metrics.Rates.calculate(record.counts, summary.min_ns)).ops_per_s;
        const ratio: ?f64 = if (baseline) |base| try metrics.scaling(rates.ops_per_s, base) else null;
        const framed_mib_per_s: ?f64 = if (record.framed_bytes_per_op == 0) null else rates.ops_per_s * @as(f64, @floatFromInt(record.framed_bytes_per_op)) / 1_048_576;
        if (self.json) {
            try std.json.Stringify.value(.{
                .zig = builtin.zig_version_string,
                .os = @tagName(builtin.os.tag),
                .arch = @tagName(builtin.cpu.arch),
                .optimize = @tagName(builtin.mode),
                .logical_cpus = self.logical_cpus,
                .clock_resolution_ns = self.clock_resolution_ns,
                .seed = fixtures.seed,
                .sample_count = record.samples.len,
                .data = if (active) .{ .record = record, .active_set = details } else record,
                .duration = summary,
                .median_rates = rates,
                .min_ops_per_s = min_rate,
                .max_ops_per_s = max_rate,
                .scaling = ratio,
                .framed_mib_per_s = framed_mib_per_s,
            }, .{}, self.writer);
            try self.writer.writeByte('\n');
        } else {
            try self.writer.print("{s} workers={d} payload_B={d} capacity={d} working_B/worker={d} iterations={d} ops/sample={d} samples={d} median_ms={d:.3} MAD_ms={d:.3} ops/s={d:.0} min={d:.0} max={d:.0} payload_MiB/s={d:.1} batch_ns/op={d:.1} checksum=0x{x}", .{
                record.workload,                     record.workers,     record.payload_bytes_per_op, record.capacity,
                record.working_set_bytes_per_worker, record.iterations,  record.counts.ops,           record.samples.len,
                ms(summary.median_ns),               ms(summary.mad_ns), rates.ops_per_s,             min_rate,
                max_rate,                            rates.mib_per_s,    rates.ns_per_op,             record.checksum,
            });
            if (framed_mib_per_s) |value| try self.writer.print(" framed_MiB/s={d:.1} occupancy={d} chunk_B={d}", .{
                value, record.occupancy, record.chunk_bytes,
            });
            if (record.adapter_capacity != 0)
                try self.writer.print(" adapter_capacity={d} write_chunk_B={d}", .{ record.adapter_capacity, record.write_chunk_bytes });
            if (active) try self.writer.print(" peak_active={d} peak_active_B={d} peak_carrier_B={d} write_stalls={d} read_stalls={d}", .{
                details.progress.observed_peak_active_frames, details.progress.observed_peak_active_bytes,
                details.progress.peak_buffered_bytes,         details.progress.producer_stall_count,
                details.progress.receiver_stall_count,
            });
            if (ratio) |value| try self.writer.print(" scaling={d:.2}x", .{value});
            try self.writer.writeByte('\n');
        }
        return rates.ops_per_s;
    }
};

fn ms(ns: u64) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000;
}

test "JSON lines preserve durations and counts" {
    var buffer: [4096]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    const output: Output = .{ .writer = &writer, .json = true, .logical_cpus = 8, .clock_resolution_ns = 1 };
    _ = try output.write(.{
        .workload = "fixture",
        .iterations = 2,
        .counts = .{ .ops = 2, .payload_bytes = 128 },
        .checksum = 42,
        .samples = &.{ .{ .elapsed_ns = 10 }, .{ .elapsed_ns = 20 }, .{ .elapsed_ns = 12 } },
    }, null);
    const parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, writer.buffered(), .{});
    defer parsed.deinit();
    const data = parsed.value.object.get("data").?.object;
    try std.testing.expectEqual(@as(i64, 2), data.get("counts").?.object.get("ops").?.integer);
    try std.testing.expectEqual(@as(i64, 20), data.get("samples").?.array.items[1].object.get("elapsed_ns").?.integer);
    try std.testing.expectEqual(@as(i64, 12), parsed.value.object.get("duration").?.object.get("median_ns").?.integer);
}
