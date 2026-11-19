const std = @import("std");
const builtin = @import("builtin");
const bench = @import("bench/root.zig");
const independent = @import("stress/independent.zig");
const runner = @import("harness/runner.zig");
const fixtures = @import("harness/fixtures.zig");
const metrics = @import("harness/metrics.zig");

pub fn main(init: std.process.Init) !void {
    var args = try init.minimal.args.iterateAllocator(init.arena.allocator());
    defer args.deinit();
    _ = args.next();
    const mode = args.next() orelse return error.MissingMode;
    const serial = std.mem.eql(u8, mode, "bench");
    if (!serial and !std.mem.eql(u8, mode, "stress")) return error.InvalidMode;
    var extended = false;
    var workers: ?usize = null;
    var cycles: ?u32 = null;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--extended")) {
            extended = true;
        } else if (!serial and std.mem.eql(u8, arg, "--workers")) {
            workers = try std.fmt.parseInt(usize, args.next() orelse return error.MissingValue, 10);
        } else if (!serial and std.mem.eql(u8, arg, "--cycles")) {
            cycles = try std.fmt.parseInt(u32, args.next() orelse return error.MissingValue, 10);
        } else return error.InvalidArgument;
    }
    if (workers) |count| if (count == 0 or count > runner.max_workers) return error.InvalidWorkerCount;
    const chosen_cycles = cycles orelse if (extended) @as(u32, 150_000) else 15_000;
    if (chosen_cycles == 0 or chosen_cycles > runner.max_cycles) return error.InvalidCycles;

    const resolution = try std.Io.Clock.awake.resolution(init.io);
    std.debug.print("Zig {s} {s} {s}-{s} logical_cpus={d} seed=0x{x} clock=awake resolution_ns={d}\n", .{
        builtin.zig_version_string,       @tagName(builtin.mode), @tagName(builtin.os.tag), @tagName(builtin.cpu.arch),
        std.Thread.getCpuCount() catch 0, fixtures.seed,          resolution.nanoseconds,
    });
    if (serial) return bench.run(init.io, extended);
    if (workers) |count| return stress(init.io, count, chosen_cycles);
    for ([_]usize{ 1, 2, 4, 8 }) |count| try stress(init.io, count, chosen_cycles);
}

fn stress(io: std.Io, workers: usize, cycles: u32) !void {
    var jobs: [runner.max_workers]runner.Job = undefined;
    const selected = jobs[0..workers];
    const timing = try runner.execute(io, selected, cycles, .{});
    const result = try runner.aggregate(selected, cycles);
    const elapsed = try metrics.elapsed(timing.began, timing.ended);
    const rates = try metrics.Rates.calculate(result.counts, elapsed);
    std.debug.print("stress workers={d} cycles/worker={d} payload_B={d} capacity/worker={d} ops={d} payload_bytes={d} elapsed_ns={d} ops/s={d:.0} payload_MiB/s={d:.1} checksum=0x{x}\n", .{
        workers, cycles,          independent.payload_len, independent.capacity, result.counts.ops, result.counts.payload_bytes,
        elapsed, rates.ops_per_s, rates.mib_per_s,         result.checksum,
    });
}
