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
