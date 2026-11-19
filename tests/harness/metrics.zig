const std = @import("std");

pub const Counts = struct {
    ops: u64,
    payload_bytes: u64,

    pub fn add(a: Counts, b: Counts) error{Overflow}!Counts {
        return .{
            .ops = try std.math.add(u64, a.ops, b.ops),
            .payload_bytes = try std.math.add(u64, a.payload_bytes, b.payload_bytes),
        };
    }
};

pub const Rates = struct {
    ops_per_s: f64,
    mib_per_s: f64,
    ns_per_op: f64,

    pub fn calculate(counts: Counts, ns: u64) !Rates {
        if (ns == 0) return error.ZeroElapsed;
        if (counts.ops == 0) return error.ZeroOperations;
        const time: f64 = @floatFromInt(ns);
        const ops: f64 = @floatFromInt(counts.ops);
        const bytes: f64 = @floatFromInt(counts.payload_bytes);
        return .{
            .ops_per_s = ops * std.time.ns_per_s / time,
            .mib_per_s = bytes * std.time.ns_per_s / (time * 1_048_576),
            .ns_per_op = time / ops,
        };
    }
};

pub fn elapsed(start: std.Io.Timestamp, end: std.Io.Timestamp) !u64 {
    const ns = @as(i128, end.nanoseconds) - start.nanoseconds;
    if (ns <= 0) return error.ZeroElapsed;
    return std.math.cast(u64, ns) orelse error.Overflow;
}

pub fn median_ns(samples: []u64) !u64 {
    if (samples.len == 0) return error.NoSamples;
    std.mem.sort(u64, samples, {}, comptime std.sort.asc(u64));
    const mid = samples.len / 2;
    if (samples.len % 2 != 0) return samples[mid];
    return samples[mid - 1] + (samples[mid] - samples[mid - 1]) / 2;
}

test "metrics reject zero elapsed and detect overflow" {
    const max = std.math.maxInt(u64);
    const counts: Counts = .{ .ops = max, .payload_bytes = max };
    try std.testing.expectError(error.ZeroElapsed, Rates.calculate(counts, 0));
    try std.testing.expectError(error.ZeroOperations, Rates.calculate(.{ .ops = 0, .payload_bytes = 0 }, 1));
    try std.testing.expectError(error.Overflow, counts.add(.{ .ops = 1, .payload_bytes = 0 }));
    try std.testing.expectError(error.Overflow, counts.add(.{ .ops = 0, .payload_bytes = 1 }));
    try std.testing.expectError(error.Overflow, elapsed(.zero, .fromNanoseconds(@as(i96, max) + 1)));
    try std.testing.expect((try Rates.calculate(counts, 1)).mib_per_s > 0);
}

test "median handles odd and even samples without overflow" {
    var odd = [_]u64{ 10, 3, 9, 1, 5 };
    try std.testing.expectEqual(@as(u64, 5), try median_ns(&odd));
    const max = std.math.maxInt(u64);
    var even = [_]u64{ max, max - 2 };
    try std.testing.expectEqual(max - 1, try median_ns(&even));
    try std.testing.expectError(error.NoSamples, median_ns(&.{}));
}

pub const max_samples = 15;

pub const Summary = struct {
    median_ns: u64,
    min_ns: u64,
    max_ns: u64,
    mad_ns: u64,
};

pub fn summarize(samples: []const u64) !Summary {
    if (samples.len == 0 or samples.len > max_samples) return error.InvalidSampleCount;
    var storage: [max_samples]u64 = undefined;
    const sorted = storage[0..samples.len];
    @memcpy(sorted, samples);
    const midpoint = try median_ns(sorted);
    if (sorted[0] == 0) return error.ZeroElapsed;
    const min = sorted[0];
    const max = sorted[sorted.len - 1];
    for (sorted) |*value| value.* = if (value.* > midpoint) value.* - midpoint else midpoint - value.*;
    return .{ .median_ns = midpoint, .min_ns = min, .max_ns = max, .mad_ns = try median_ns(sorted) };
}

pub fn scaling(rate: f64, baseline: f64) !f64 {
    if (!(baseline > 0) or !std.math.isFinite(baseline) or !std.math.isFinite(rate) or rate < 0)
        return error.InvalidBaseline;
    const ratio = rate / baseline;
    if (!std.math.isFinite(ratio)) return error.Overflow;
    return ratio;
}

pub fn interval(start: std.Io.Timestamp, end: std.Io.Timestamp) !u64 {
    return std.math.cast(u64, @as(i128, end.nanoseconds) - start.nanoseconds) orelse error.Overflow;
}

test "summary preserves sample order and measures median absolute deviation" {
    const raw = [_]u64{ 30, 11, 12, 10, 11 };
    const summary = try summarize(&raw);
    try std.testing.expectEqual(Summary{ .median_ns = 11, .min_ns = 10, .max_ns = 30, .mad_ns = 1 }, summary);
    try std.testing.expectEqual(@as(u64, 30), raw[0]);
    try std.testing.expectError(error.ZeroElapsed, summarize(&.{ 0, 1 }));
    try std.testing.expectError(error.InvalidSampleCount, summarize(&.{}));
}

test "scaling validates baseline and detects non-finite ratios" {
    try std.testing.expectEqual(@as(f64, 2.5), try scaling(25, 10));
    try std.testing.expectError(error.InvalidBaseline, scaling(25, 0));
    try std.testing.expectError(error.Overflow, scaling(std.math.floatMax(f64), 0.01));
}
