const std = @import("std");
const z = @import("zicomm");
const fixtures = @import("../harness/fixtures.zig");
const independent = @import("independent.zig");

const ingress = @import("../harness/ingress.zig");

const egress = @import("../harness/egress.zig");

const transport = @import("../harness/transport.zig");

pub const Work = enum { pipeline, startup, integer, memory, wire, ingress, egress, transport };
pub const memory_bytes = 64 * 1024;
pub const max_payload = z.frame.max_payload_len;

pub fn run(work: Work, seed: u64, cycles: u32, payload_len: usize) !independent.Result {
    switch (work) {
        .pipeline => unreachable,
        .startup => return .{ .counts = .{ .ops = 1, .payload_bytes = 0 }, .checksum = seed },
        .integer => {
            var sum = seed;
            for (0..cycles) |_| {
                std.mem.doNotOptimizeAway(sum);
                sum +%= 1;
            }
            return result(cycles, 0, sum);
        },
        .memory => {
            var buf = [_]u64{seed} ** (memory_bytes / @sizeOf(u64));
            var checksum: u64 = 0;
            for (0..cycles) |i| {
                const cell = &buf[i % buf.len];
                cell.* +%= 1;
                std.mem.doNotOptimizeAway(cell);
                checksum +%= cell.*;
            }
            return result(cycles, 0, checksum);
        },
        .wire => return wire(seed, cycles, payload_len),
        .ingress => return (try ingress.run(null, seed, cycles, .{})).result,
        .egress => return (try egress.run(null, seed, cycles, egress.small_payload, egress.occupancy, egress.streams, true)).result,
        .transport => return (try transport.run(null, seed, cycles, transport.stress_config)).result,
    }
}

fn wire(seed: u64, cycles: u32, len: usize) !independent.Result {
    var payload: [max_payload]u8 = undefined;
    var output: [z.frame.header_len + max_payload]u8 = undefined;
    var storage: [max_payload]u8 = undefined;
    @memset(payload[0..len], @truncate(seed));
    var receiver = z.frame.Receiver.init(storage[0..len]);
    var checksum: u64 = 0;
    for (0..cycles) |i| {
        payload[len - 1] = @truncate(seed +% i);
        const encoded = try z.codec.encode(&output, .{
            .header = fixtures.header(1, i, len),
            .payload = payload[0..len],
        });
        std.mem.doNotOptimizeAway(encoded.ptr);
        const decoded = try z.codec.decode(encoded);
        const received = receiver.feed(encoded);
        if (received.event != .complete or received.consumed != encoded.len) return error.BadFrame;
        const value = received.event.complete;
        std.mem.doNotOptimizeAway(value.payload.ptr);
        if (!std.meta.eql(value.header, decoded.header) or
            !std.mem.eql(u8, payload[0..len], decoded.payload) or
            !std.mem.eql(u8, decoded.payload, value.payload)) return error.BadFrame;
        checksum +%= value.header.sequence +% value.payload[len - 1];
        try receiver.settle();
    }
    try receiver.finish();
    return result(cycles, len, checksum);
}

pub fn expected(work: Work, seed: u64, cycles: u32, len: usize) independent.Result {
    switch (work) {
        .pipeline => return independent.expected(seed, cycles),
        .ingress => return ingress.expected(seed, cycles, .{}),
        .egress => return egress.expected(seed, cycles, egress.small_payload, egress.occupancy, egress.streams),
        .transport => return transport.expected(seed, cycles, transport.stress_config),
        .startup => return .{ .counts = .{ .ops = 1, .payload_bytes = 0 }, .checksum = seed },
        .integer => return result(cycles, 0, seed +% cycles),
        .memory, .wire => {
            var sum: u64 = 0;
            for (0..cycles) |i| {
                sum +%= if (work == .memory)
                    seed +% @as(u64, i / (memory_bytes / @sizeOf(u64))) +% 1
                else
                    i +% @as(u8, @truncate(seed +% i));
            }
            return result(cycles, if (work == .wire) len else 0, sum);
        },
    }
}

fn result(cycles: u32, len: usize, checksum: u64) independent.Result {
    return .{ .counts = .{ .ops = cycles, .payload_bytes = @as(u64, cycles) * len }, .checksum = checksum };
}

test "control fixture outputs match their seeded references" {
    for ([_]Work{ .startup, .integer, .memory, .wire, .ingress, .egress, .transport }) |work| {
        const expected_result = expected(work, fixtures.seed, 33, 64);
        try std.testing.expectEqual(expected_result, try run(work, fixtures.seed, 33, 64));
        try std.testing.expectEqual(expected_result, try run(work, fixtures.seed, 33, 64));
    }
}
