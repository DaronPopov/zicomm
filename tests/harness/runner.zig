const std = @import("std");
const independent = @import("../stress/independent.zig");
const fixtures = @import("fixtures.zig");
const metrics = @import("metrics.zig");

pub const max_workers = 8;
pub const max_cycles = 250_000;

pub const Fault = struct { spawn_at: ?usize = null, worker_at: ?usize = null };

pub const Job = struct {
    fixture: independent.Fixture = .{},
    seed: u64 = 0,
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

fn worker(job: *Job, start: *Start, cycles: u32, inject: bool) void {
    start.event.waitUncancelable(start.io);
    job.result = if (start.cancelled) error.StartCancelled else if (inject) error.InjectedWorker else job.fixture.run(job.seed, cycles);
}

pub const Timing = struct { began: std.Io.Timestamp, ended: std.Io.Timestamp };

/// Release and join every successfully spawned thread on both exit paths.
pub fn execute(io: std.Io, jobs: []Job, cycles: u32, fault: Fault) !Timing {
    if (jobs.len == 0 or jobs.len > max_workers) return error.InvalidWorkerCount;
    if (cycles == 0 or cycles > max_cycles) return error.InvalidCycles;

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
    for (jobs, 0..) |*job, i| job.* = .{ .seed = worker_seed(i) };
    for (jobs, 0..) |*job, i| {
        if (fault.spawn_at == i) return error.InjectedSpawn;
        threads[i] = try std.Thread.spawn(.{}, worker, .{ job, &start, cycles, fault.worker_at == i });
        spawned += 1;
    }

    const began = std.Io.Clock.awake.now(io);
    start.event.set(io);
    for (threads[0..spawned]) |thread| thread.join();
    spawned = 0;
    const ended = std.Io.Clock.awake.now(io);
    for (jobs) |job| _ = try job.result;
    return .{ .began = began, .ended = ended };
}

pub fn aggregate(jobs: []const Job, cycles: u32) !independent.Result {
    var total: independent.Result = .{ .counts = .{ .ops = 0, .payload_bytes = 0 }, .checksum = 0 };
    for (jobs) |job| {
        const result = try job.result;
        if (!std.meta.eql(independent.expected(job.seed, cycles), result)) return error.WorkerMismatch;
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
