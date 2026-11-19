const std = @import("std");
const independent = @import("../stress/independent.zig");
const fixtures = @import("fixtures.zig");
const metrics = @import("metrics.zig");
const controls = @import("../stress/controls.zig");

pub const max_workers = 16;
pub const max_cycles = 250_000;

pub const Fault = struct { spawn_at: ?usize = null, worker_at: ?usize = null };

pub const Config = struct {
    work: controls.Work = .pipeline,
    payload_len: usize = independent.payload_len,
    wait_ready: bool = false,
};

pub const Job = struct {
    fixture: independent.Fixture = .{},
    seed: u64 = 0,
    ready: std.Io.Event = .unset,
    began: std.Io.Timestamp = .zero,
    ended: std.Io.Timestamp = .zero,
    result: anyerror!independent.Result = error.NotStarted,
};

const Start = struct {
    io: std.Io,
    event: std.Io.Event = .unset,
    cancelled: bool = false,
};

pub fn worker_seed(index: usize) u64 {
    return fixtures.seed + @as(u64, @intCast(index));
}

fn worker(job: *Job, start: *Start, cycles: u32, config: Config, inject: bool) void {
    if (config.wait_ready) job.ready.set(start.io);
    start.event.waitUncancelable(start.io);
    if (start.cancelled) {
        job.result = error.StartCancelled;
        return;
    }
    job.began = std.Io.Clock.awake.now(start.io);
    job.result = if (inject)
        error.InjectedWorker
    else if (config.work == .pipeline)
        job.fixture.run(job.seed, cycles)
    else
        controls.run(config.work, job.seed, cycles, config.payload_len);
    job.ended = std.Io.Clock.awake.now(start.io);
}

pub const Timing = struct {
    spawning: std.Io.Timestamp,
    spawned: std.Io.Timestamp,
    began: std.Io.Timestamp,
    ended: std.Io.Timestamp,
};

pub fn execute(io: std.Io, jobs: []Job, cycles: u32, fault: Fault) !Timing {
    if (jobs.len == 0 or jobs.len > max_workers) return error.InvalidWorkerCount;
    var pointers: [max_workers]*Job = undefined;
    for (jobs, pointers[0..jobs.len]) |*job, *ptr| ptr.* = job;
    return execute_jobs(io, pointers[0..jobs.len], cycles, fault, .{});
}

/// Release and join every successfully spawned thread on both exit paths.
pub fn execute_jobs(io: std.Io, jobs: []const *Job, cycles: u32, fault: Fault, config: Config) !Timing {
    if (jobs.len == 0 or jobs.len > max_workers) return error.InvalidWorkerCount;
    if (cycles == 0 or cycles > max_cycles) return error.InvalidCycles;
    if (config.work == .wire and (config.payload_len == 0 or config.payload_len > controls.max_payload))
        return error.InvalidPayload;

    var start: Start = .{ .io = io };
    var threads: [max_workers]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer {
        if (spawned != 0) {
            start.cancelled = true;
            start.event.set(io);
            for (threads[0..spawned]) |thread| thread.join();
        }
    }
    for (jobs, 0..) |job, i| job.* = .{ .seed = worker_seed(i) };
    const spawning = std.Io.Clock.awake.now(io);
    for (jobs, 0..) |job, i| {
        if (fault.spawn_at == i) return error.InjectedSpawn;
        threads[i] = try std.Thread.spawn(.{}, worker, .{ job, &start, cycles, config, fault.worker_at == i });
        spawned += 1;
    }

    const all_spawned = std.Io.Clock.awake.now(io);
    if (config.wait_ready) for (jobs) |job| job.ready.waitUncancelable(io);
    const began = std.Io.Clock.awake.now(io);
    start.event.set(io);
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    const ended = std.Io.Clock.awake.now(io);
    for (jobs) |job| _ = try job.result;
    return .{ .spawning = spawning, .spawned = all_spawned, .began = began, .ended = ended };
}

pub fn aggregate(jobs: []const Job, cycles: u32) !independent.Result {
    if (jobs.len == 0 or jobs.len > max_workers) return error.InvalidWorkerCount;
    var pointers: [max_workers]*const Job = undefined;
    for (jobs, pointers[0..jobs.len]) |*job, *ptr| ptr.* = job;
    return aggregate_jobs(pointers[0..jobs.len], cycles, .{});
}

pub fn aggregate_jobs(jobs: []const *const Job, cycles: u32, config: Config) !independent.Result {
    var total: independent.Result = .{ .counts = .{ .ops = 0, .payload_bytes = 0 }, .checksum = 0 };
    for (jobs, 0..) |job, i| {
        const result = try job.result;
        if (job.seed != worker_seed(i) or
            !std.meta.eql(controls.expected(config.work, job.seed, cycles, config.payload_len), result))
            return error.WorkerMismatch;
        total.counts = try total.counts.add(result.counts);
        total.checksum +%= result.checksum;
    }
    return total;
}

test "bounded execution validates worker count and cycles" {
    try std.testing.expectError(error.InvalidWorkerCount, execute(std.testing.io, &.{}, 1, .{}));
    var jobs: [max_workers + 1]Job = undefined;
    try std.testing.expectError(error.InvalidWorkerCount, execute(std.testing.io, &jobs, 1, .{}));
    try std.testing.expectError(error.InvalidCycles, execute(std.testing.io, jobs[0..1], 0, .{}));
}

test "workers release, join and publish deterministic independent results" {
    var jobs: [3]Job = undefined;
    for ([_]usize{ 1, 3 }) |count| {
        _ = try execute(std.testing.io, jobs[0..count], 7, .{});
        const total = try aggregate(jobs[0..count], 7);
        try std.testing.expectEqual(@as(u64, count) * 14, total.counts.ops);
        for (jobs[0..count], 0..) |job, i| {
            try std.testing.expectEqual(fixtures.seed + i, job.seed);
            const expected = independent.expected(fixtures.seed + i, 7);
            try std.testing.expectEqual(expected, try job.result);
        }
    }
}

test "spawn failure releases and joins the started prefix" {
    var jobs: [3]Job = undefined;
    try std.testing.expectError(error.InjectedSpawn, execute(std.testing.io, &jobs, 7, .{ .spawn_at = 2 }));
    try std.testing.expectError(error.StartCancelled, jobs[0].result);
    try std.testing.expectError(error.StartCancelled, jobs[1].result);
    try std.testing.expectError(error.NotStarted, jobs[2].result);
}

test "worker failure propagates after every worker joins" {
    var jobs: [3]Job = undefined;
    try std.testing.expectError(error.InjectedWorker, execute(std.testing.io, &jobs, 7, .{ .worker_at = 1 }));
    try std.testing.expectEqual(independent.expected(jobs[0].seed, 7), try jobs[0].result);
    try std.testing.expectError(error.InjectedWorker, jobs[1].result);
    try std.testing.expectEqual(independent.expected(jobs[2].seed, 7), try jobs[2].result);
}

test "ready-gated jobs can recover from partial spawn and repeat with isolated results" {
    var left: Job = undefined;
    var right: Job = undefined;
    const jobs = [_]*Job{ &left, &right };
    const config: Config = .{ .wait_ready = true, .work = .integer };
    try std.testing.expectError(error.InjectedSpawn, execute_jobs(std.testing.io, &jobs, 9, .{ .spawn_at = 1 }, config));
    try std.testing.expectError(error.StartCancelled, left.result);
    try std.testing.expectError(error.NotStarted, right.result);
    for (0..3) |_| {
        _ = try execute_jobs(std.testing.io, &jobs, 9, .{}, config);
        const total = try aggregate_jobs(&jobs, 9, config);
        try std.testing.expectEqual(@as(u64, 18), total.counts.ops);
        try std.testing.expectEqual(worker_seed(0) + worker_seed(1) + 18, total.checksum);
    }
    right.seed = left.seed;
    try std.testing.expectError(error.WorkerMismatch, aggregate_jobs(&jobs, 9, config));
}
