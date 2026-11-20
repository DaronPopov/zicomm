const std = @import("std");
const builtin = @import("builtin");
const z = @import("zicomm");
const bench = @import("bench/root.zig");
const transport = @import("harness/transport.zig");
const egress = @import("harness/egress.zig");
const ingress = @import("harness/ingress.zig");
const independent = @import("stress/independent.zig");
const controls = @import("stress/controls.zig");
const runner = @import("harness/runner.zig");
const fixtures = @import("harness/fixtures.zig");
const metrics = @import("harness/metrics.zig");
const reporting = @import("harness/report.zig");

pub const main = if (@import("qualification_options").active_set)
    @import("active_set/root.zig").bench.main
else
    legacyMain;

fn legacyMain(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return error.MissingMode;
    const serial = std.mem.eql(u8, mode, "bench");
    if (!serial and !std.mem.eql(u8, mode, "stress")) return error.InvalidMode;

    var extended = false;
    var workers: ?usize = null;
    var cycles: ?u32 = null;
    var count: usize = 5;
    var json = false;
    var config: runner.Config = .{};
    var specified_payload = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--extended")) {
            extended = true;
        } else if (std.mem.eql(u8, arg, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, arg, "--samples")) {
            count = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
        } else if (!serial and std.mem.eql(u8, arg, "--workers")) {
            workers = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
        } else if (!serial and std.mem.eql(u8, arg, "--cycles")) {
            cycles = try std.fmt.parseInt(u32, args.next() orelse return error.MissingValue, 10);
        } else if (!serial and std.mem.eql(u8, arg, "--work")) {
            config.work = std.meta.stringToEnum(controls.Work, args.next() orelse return error.MissingValue) orelse
                return error.InvalidWorkload;
        } else if (!serial and std.mem.eql(u8, arg, "--payload")) {
            config.payload_len = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
            specified_payload = true;
        } else if (!serial and std.mem.eql(u8, arg, "--ready")) {
            config.wait_ready = true;
        } else return error.InvalidArgument;
    }
    if (workers) |n| if (n == 0 or n > runner.max_workers) return error.InvalidWorkerCount;
    if (count == 0 or count > metrics.max_samples or count % 2 == 0) return error.InvalidSampleCount;
    if (specified_payload and config.work != .wire) return error.InvalidPayload;
    const chosen_cycles = cycles orelse if (extended) @as(u32, 150_000) else 15_000;
    if (chosen_cycles == 0 or chosen_cycles > runner.max_cycles) return error.InvalidCycles;

    var buffer: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const output: reporting.Output = .{
        .writer = &stdout.interface,
        .json = json,
        .logical_cpus = std.Thread.getCpuCount() catch 0,
        .clock_resolution_ns = (try std.Io.Clock.awake.resolution(init.io)).nanoseconds,
    };
    if (!json) try output.writer.print("Zig {s} {s} {s}-{s} logical_cpus={d} seed=0x{x} clock=awake resolution_ns={d}\n", .{
        builtin.zig_version_string, @tagName(builtin.mode), @tagName(builtin.os.tag),   @tagName(builtin.cpu.arch),
        output.logical_cpus,        fixtures.seed,          output.clock_resolution_ns,
    });
    if (serial) {
        try bench.run(init.io, extended, count, output);
    } else if (workers) |n| {
        _ = try stress(init.io, n, chosen_cycles, count, config, output, null);
    } else {
        var baseline: ?f64 = null;
        for ([_]usize{ 1, 2, 4, 8 }) |n| {
            const rate = try stress(init.io, n, chosen_cycles, count, config, output, baseline);
            if (baseline == null) baseline = rate;
        }
    }
    try output.writer.flush();
}

fn stress(io: std.Io, workers: usize, cycles: u32, count: usize, config: runner.Config, output: reporting.Output, baseline: ?f64) !f64 {
    var packed_jobs: [runner.max_workers]runner.Job = undefined;
    var pointers: [runner.max_workers]*runner.Job = undefined;
    const jobs = pointers[0..workers];
    for (jobs, 0..) |*job, i| job.* = &packed_jobs[i];
    var samples: [metrics.max_samples]reporting.Sample = undefined;
    var durations: [metrics.max_samples][runner.max_workers]u64 = undefined;
    var rates: [metrics.max_samples][runner.max_workers]?f64 = undefined;
    const warm = @max(1, cycles / 10);
    _ = try runner.execute_jobs(io, jobs, warm, .{}, config);
    _ = try runner.aggregate_jobs(jobs, warm, config);

    var result: ?independent.Result = null;
    for (samples[0..count], 0..) |*sample, i| {
        const timing = try runner.execute_jobs(io, jobs, cycles, .{}, config);
        const checked = try runner.aggregate_jobs(jobs, cycles, config);
        if (result) |previous| if (!std.meta.eql(previous, checked)) return error.WorkerMismatch;
        result = checked;
        const clock = std.Io.Timestamp.fromNanoseconds;
        var first_start = timing.ended.nanoseconds;
        var last_start = timing.began.nanoseconds;
        var first_end = first_start;
        var last_end = last_start;
        for (jobs, 0..) |job, j| {
            first_start = @min(first_start, job.began.nanoseconds);
            last_start = @max(last_start, job.began.nanoseconds);
            first_end = @min(first_end, job.ended.nanoseconds);
            last_end = @max(last_end, job.ended.nanoseconds);
            const ns = try metrics.interval(job.began, job.ended);
            durations[i][j] = ns;
            rates[i][j] = if (ns == 0) null else (try metrics.Rates.calculate((try job.result).counts, ns)).ops_per_s;
        }
        sample.* = .{
            .elapsed_ns = try metrics.elapsed(timing.began, timing.ended),
            .spawn_ns = try metrics.interval(timing.spawning, timing.spawned),
            .ready_wait_ns = try metrics.interval(timing.spawned, timing.began),
            .start_spread_ns = try metrics.interval(clock(first_start), clock(last_start)),
            .completion_spread_ns = try metrics.interval(clock(first_end), clock(last_end)),
            .join_tail_ns = try metrics.interval(clock(last_end), timing.ended),
            .worker_ns = durations[i][0..workers],
            .worker_ops_per_s = rates[i][0..workers],
        };
    }
    const payload_len = switch (config.work) {
        .pipeline => independent.payload_len,
        .ingress => ingress.payload_len,
        .egress => egress.small_payload,
        .transport => transport.payload_len,
        .wire => config.payload_len,
        else => 0,
    };
    return output.write(.{
        .workload = @tagName(config.work),
        .workers = workers,
        .payload_bytes_per_op = payload_len,
        .capacity = switch (config.work) {
            .pipeline => independent.capacity,
            .ingress => ingress.capacity,
            .egress, .transport => egress.capacity,
            else => 0,
        },
        .occupancy = switch (config.work) {
            .ingress => ingress.occupancy,
            .egress, .transport => egress.occupancy,
            else => 0,
        },
        .chunk_bytes = switch (config.work) {
            .ingress => (ingress.Config{}).chunk,
            .egress => egress.round_trip_chunk,
            .transport => transport.stress_config.read,
            else => 0,
        },
        .framed_bytes_per_op = switch (config.work) {
            .ingress => ingress.frame_len,
            .egress => z.frame.header_len + egress.small_payload,
            .transport => transport.frame_len,
            else => 0,
        },
        .write_chunk_bytes = if (config.work == .transport) transport.stress_config.write else 0,
        .adapter_capacity = if (config.work == .transport) transport.adapter_capacity else 0,
        .working_set_bytes_per_worker = switch (config.work) {
            .pipeline => @sizeOf(independent.Fixture),
            .ingress => ingress.batch_len * ingress.frame_len + ingress.payload_len + ingress.capacity * @sizeOf(z.session.Slot),
            .egress => z.frame.header_len + 3 * egress.small_payload + 2 * egress.capacity * @sizeOf(z.session.Slot),
            .transport => transport.adapter_capacity + 2 * transport.frame_len + 2 * transport.payload_len + 2 * egress.capacity * @sizeOf(z.session.Slot),
            .wire => 3 * payload_len + z.frame.header_len,
            .memory => controls.memory_bytes,
            else => 0,
        },
        .iterations = if (config.work == .startup) 1 else cycles,
        .counts = result.?.counts,
        .checksum = result.?.checksum,
        .samples = samples[0..count],
        .start = if (config.wait_ready) "ready-event" else "event",
        .layout = "packed",
        .job_stride = @sizeOf(runner.Job),
    }, baseline);
}
