const std = @import("std");
const z = @import("zicomm");
const common = @import("common.zig");
const c = common.c;
const clock = std.Io.Clock.awake;

pub const Work = enum { raw_small, frame_small, frame_fragmented, frame_max, frame_pressure };

pub fn run(io: std.Io, comptime name: []const u8, comptime Fixture: type) !void {
    var setup: [5]u64 = undefined;
    for (&setup) |*sample| {
        var fixture: Fixture = undefined;
        const before = clock.now(io);
        try fixture.init();
        sample.* = try elapsed(before, clock.now(io));
        fixture.close();
    }
    std.debug.print("{s} setup samples=5 median_us={d:.1}\n", .{ name, as_float(median(&setup)) / 1000 });
    for (std.enums.values(Work)) |work| {
        const max = work == .frame_max or work == .frame_pressure;
        const len: usize = if (max) z.frame.max_payload_len else 64;
        const count: usize = if (max) 128 else 4096;
        var samples: [5]u64 = undefined;
        var checksum: u64 = 0;
        var blocked: usize = 0;
        for (0..samples.len + 1) |i| {
            var fixture: Fixture = undefined;
            try fixture.init();
            defer fixture.close();
            if (work == .frame_pressure and @hasField(Fixture, "pair")) try common.small_send_buffer(fixture.pair.client);
            const result = try exchange(Fixture, &fixture, io, fixture.sender(), fixture.receiver(), fixture.driver(), if (@hasField(Fixture, "pair")) fixture.pair else null, work, len, if (i == 0) 16 else count);
            if (i != 0) {
                samples[i - 1] = result.ns;
                checksum +%= result.checksum;
                blocked += result.blocked;
            }
        }
        const duration = as_float(median(&samples));
        const rate = as_float(count) * 1_000_000_000 / duration;
        std.debug.print("{s} {s} samples=5 ops/sample={d} payload_B={d} median_ms={d:.3} ops/s={d:.0} payload_MiB/s={d:.2} ns/op={d:.1} min_ms={d:.3} max_ms={d:.3} write_blocks={d} checksum=0x{x}\n", .{
            name, @tagName(work), count, len, duration / 1_000_000, rate, rate * as_float(len) / 1048576, duration / as_float(count), as_float(samples[0]) / 1_000_000, as_float(samples[4]) / 1_000_000, blocked, checksum,
        });
    }
}

fn as_float(n: u64) f64 {
    return @floatFromInt(n);
}

fn elapsed(a: std.Io.Timestamp, b: std.Io.Timestamp) !u64 {
    const ns = std.math.cast(u64, a.durationTo(b).nanoseconds) orelse return error.BadDuration;
    if (ns == 0) return error.BadDuration;
    return ns;
}

fn median(samples: *[5]u64) u64 {
    std.mem.sort(u64, samples, {}, comptime std.sort.asc(u64));
    return samples[2];
}

fn exchange(comptime Fixture: type, fixture: *Fixture, io: std.Io, sender: *z.transport.Adapter, receiver: *z.transport.Adapter, driver: ?common.Driver, pair: ?common.Pair, work: Work, len: usize, count: usize) !struct { ns: u64, checksum: u64, blocked: usize } {
    var tx_storage: z.session.Storage = .{};
    var rx_storage: z.session.Storage = .{};
    var tx_slots: [2]z.session.Slot = undefined;
    var rx_slots: [2]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_storage, &tx_slots, 1);
    const rx = try z.session.Session.init(&rx_storage, &rx_slots, 1);
    const keys = [_]z.session.StreamHandle{ try tx.admit_stream(1), try tx.admit_stream(2) };
    _ = try rx.admit_stream(1);
    _ = try rx.admit_stream(2);
    var tx_coord: z.egress.Storage = .{};
    var rx_coord: z.ingress.Storage = .{};
    var backing: [z.frame.header_len + z.frame.max_payload_len]u8 = undefined;
    var workspace: [z.frame.max_payload_len]u8 = undefined;
    const egress = z.egress.Egress.init(&tx_coord, tx, &backing);
    const ingress = z.ingress.Ingress.init(&rx_coord, rx, &workspace);
    var payload: [z.frame.max_payload_len]u8 = @splat(0x5a);
    var input: [4096]u8 = undefined;
    const raw = work == .raw_small;
    const chunk: usize = if (work == .frame_fragmented) 17 else input.len;
    var checksum: u64 = 0;
    var blocked: usize = 0;
    const began = clock.now(io);
    for (0..count) |i| {
        payload[len - 1] = @truncate(i);
        const key = keys[i % keys.len];
        const bytes = if (raw) payload[0..len] else frame: {
            try egress.prepare(key, @intFromEnum(z.protocol.Kind.data), 0, payload[0..len]);
            const frame = try egress.commit_prepared();
            if (frame.sequence != i / keys.len) return error.Sequence;
            break :frame frame.bytes;
        };
        var write = z.transport.WriteCursor.init(bytes);
        var received: usize = 0;
        var idle: usize = 0;
        var allow_read = work != .frame_pressure;
        while (received < bytes.len or !write.complete()) {
            var progress = false;
            if (!write.complete()) switch (write.step(sender)) {
                .progress => progress = true,
                .would_block => {
                    blocked += 1;
                    allow_read = true;
                },
                .failed => |err| return err,
            };
            try common.Driver.drive(driver);
            if (!allow_read and !write.complete()) continue;
            switch (receiver.read(input[0..chunk])) {
                .progress => |n| {
                    if (n > bytes.len - received) return error.ExtraData;
                    if (raw) {
                        if (!std.mem.eql(u8, input[0..n], bytes[received..][0..n])) return error.Payload;
                    } else {
                        const fed = ingress.feed(input[0..n]);
                        if (fed.consumed != n or (fed.event != .pending and fed.event != .incomplete)) return error.Frame;
                        if (fed.event == .pending) {
                            const view = try ingress.accept_pending();
                            if (view.header.sequence != i / keys.len or view.header.stream_id != i % keys.len + 1 or
                                !std.mem.eql(u8, view.payload, payload[0..len])) return error.Payload;
                            try ingress.settle();
                        }
                    }
                    if (@hasDecl(Fixture, "credit_chunk")) {
                        if (work == .frame_pressure) {
                            // Deliberately retain one callback across extra service turns.
                            for (0..4) |_| try common.Driver.drive(driver);
                        }
                        try fixture.credit_chunk(n);
                    } else if (@hasDecl(Fixture, "credit")) {
                        if (raw) {
                            try fixture.credit(n);
                        } else if (received + n == bytes.len) {
                            try fixture.credit(bytes.len);
                        }
                    }
                    received += n;
                    progress = true;
                },
                .would_block => {},
                .failed => |err| return err,
                .end_of_stream => return error.UnexpectedEOF,
            }
            if (progress) {
                idle = 0;
            } else {
                idle += 1;
                if (idle == 100) return error.BenchmarkStalled;
                if (pair) |fds| {
                    var poll = [_]c.struct_pollfd{
                        .{ .fd = fds.client, .events = @intCast(c.POLLIN | (if (write.complete()) @as(c_int, 0) else c.POLLOUT)), .revents = 0 },
                        .{ .fd = fds.server, .events = c.POLLIN, .revents = 0 },
                    };
                    if (c.poll(&poll, poll.len, 1000) <= 0) return error.PollTimeout;
                }
            }
        }
        if (!raw) try egress.settle_handoff();
        checksum +%= payload[len - 1];
    }
    return .{ .ns = try elapsed(began, clock.now(io)), .checksum = checksum, .blocked = blocked };
}
