const std = @import("std");
const z = @import("zicomm");
const t = z.transport;
const transport = @import("../harness/transport.zig");
const egress = @import("../harness/egress.zig");
const fixtures = @import("../harness/fixtures.zig");
const metrics = @import("../harness/metrics.zig");
const independent = @import("../stress/independent.zig");
const reporting = @import("../harness/report.zig");

const batch = 64;
const raw_capacity = batch * transport.frame_len;

fn copy_sample(io: std.Io, frames: usize, reading: bool, chunk: usize) !transport.Measurement {
    var storage: [raw_capacity]u8 = undefined;
    var forward = t.memory.Pipe.init(&storage);
    var reverse = t.memory.Pipe.init(&.{});
    var send_endpoint = t.memory.Endpoint.init(&reverse, &forward, .{ .max_write = if (reading) transport.frame_len else chunk });
    var recv_endpoint = t.memory.Endpoint.init(&forward, &reverse, .{ .max_read = if (reading) chunk else transport.frame_len });
    var sender = send_endpoint.adapter();
    var receiver = recv_endpoint.adapter();
    defer sender.close();
    defer receiver.close();
    const src = [_]u8{0xa3} ** transport.frame_len;
    var dest: [batch][transport.frame_len]u8 = undefined;
    var total: u64 = 0;
    var offset: usize = 0;
    while (offset < frames) {
        const count: usize = @min(batch, frames - offset);
        var start = std.Io.Timestamp.zero;
        var end = std.Io.Timestamp.zero;
        if (!reading) start = std.Io.Clock.awake.now(io);
        for (0..count) |_| {
            var cursor = t.WriteCursor.init(&src);
            while (!cursor.complete()) {
                if (cursor.step(&sender) != .progress) return error.BadWrite;
            }
        }
        if (!reading) end = std.Io.Clock.awake.now(io);
        if (reading) start = std.Io.Clock.awake.now(io);
        for (dest[0..count]) |*frame| {
            var used: usize = 0;
            while (used != frame.len) {
                const got = receiver.read(frame[used..]);
                if (got != .progress) return error.BadRead;
                used += got.progress;
            }
        }
        if (reading) end = std.Io.Clock.awake.now(io);
        for (dest[0..count]) |*frame| {
            std.mem.doNotOptimizeAway(frame);
            if (!std.mem.eql(u8, frame, &src)) return error.BadCopy;
        }
        total = try std.math.add(u64, total, try metrics.interval(start, end));
        offset += count;
    }
    return .{ .elapsed_ns = total, .result = .{
        .counts = .{ .ops = frames, .payload_bytes = frames * transport.payload_len },
        .checksum = @as(u64, frames) * src[src.len - 1],
    } };
}

pub fn run(io: std.Io, scale: usize, count: usize, output: reporting.Output) !void {
    const Work = struct {
        name: []const u8,
        config: transport.Config = .{},
        reading: ?bool = null,
        chunk: usize = transport.frame_len,
        frames: usize = 16_384,
    };
    const cases = [_]Work{
        .{ .name = "transport_write", .reading = false },
        .{ .name = "transport_read", .reading = true },
        .{ .name = "transport_partial_write", .reading = false, .chunk = 17 },
        .{ .name = "transport_partial_read", .reading = true, .chunk = 11 },
        .{ .name = "transport_round_trip" },
        .{ .name = "transport_fragmented", .config = .{ .write = 17, .read = 11 } },
        .{ .name = "transport_multistream", .config = .{ .active = egress.occupancy, .streams = egress.streams } },
        .{ .name = "transport_backpressure", .config = transport.stress_config },
    };
    for (cases) |work| {
        const frames = work.frames * scale;
        const warm_count = frames / 10;
        const warmup = if (work.reading) |reading|
            try copy_sample(io, warm_count, reading, work.chunk)
        else
            try transport.run(null, fixtures.seed, warm_count, work.config);
        std.mem.doNotOptimizeAway(warmup.result.checksum);
        const expected: independent.Result = if (work.reading != null)
            .{ .counts = .{ .ops = frames, .payload_bytes = frames * transport.payload_len }, .checksum = @as(u64, frames) * 0xa3 }
        else
            transport.expected(fixtures.seed, frames, work.config);
        var samples: [metrics.max_samples]reporting.Sample = undefined;
        for (samples[0..count]) |*sample| {
            const measured = if (work.reading) |reading|
                try copy_sample(io, frames, reading, work.chunk)
            else
                try transport.run(io, fixtures.seed, frames, work.config);
            if (!std.meta.eql(expected, measured.result)) return error.BenchmarkMismatch;
            sample.* = .{ .elapsed_ns = measured.elapsed_ns };
        }
        _ = try output.write(.{
            .workload = work.name,
            .iterations = frames,
            .counts = expected.counts,
            .checksum = expected.checksum,
            .samples = samples[0..count],
            .payload_bytes_per_op = transport.payload_len,
            .framed_bytes_per_op = transport.frame_len,
            .capacity = if (work.reading == null) egress.capacity else 0,
            .occupancy = if (work.reading == null) work.config.active else 0,
            .chunk_bytes = if (work.reading) |reading| (if (reading) work.chunk else transport.frame_len) else work.config.read,
            .write_chunk_bytes = if (work.reading == null) work.config.write else if (work.reading.?) transport.frame_len else work.chunk,
            .adapter_capacity = if (work.reading == null) transport.adapter_capacity else raw_capacity,
        }, null);
    }
}
