const std = @import("std");
const z = @import("zicomm");
const fixtures = @import("harness/fixtures.zig");
const Metadata = @import("session_slot").Metadata;
const StreamData = @import("stream_data").Data;
const testing = std.testing;

fn encode(buf: []u8, id: u32, seq: u64, payload: []const u8) ![]const u8 {
    return z.codec.encode(buf, .{ .header = fixtures.header(id, seq, payload.len), .payload = payload });
}

fn recv(slot: *z.session.Slot) *StreamData {
    const meta: *Metadata = @ptrCast(&slot.metadata);
    return @ptrCast(@alignCast(meta.authority.?));
}

fn expect_feed(result: z.ingress.Result, used: usize, event: std.meta.Tag(@FieldType(z.ingress.Result, "event"))) !void {
    try testing.expectEqual(used, result.consumed);
    try testing.expectEqual(event, std.meta.activeTag(result.event));
}

test "pending and accepted ingress backpressure retain a coalesced suffix" {
    var backing: z.session.Storage = .{};
    var slots: [2]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    _ = try session.admit_stream(1);
    _ = try session.admit_stream(2);
    var storage: [3]u8 = undefined;
    var ingress_storage: z.ingress.Storage = .{};
    const ingress = z.ingress.Ingress.init(&ingress_storage, session, &storage);
    var input: [3 * (z.frame.header_len + 3)]u8 = undefined;
    var len: usize = 0;
    for ([_]u32{ 1, 2, 1 }, [_]u64{ 0, 0, 1 }, [_][]const u8{ "abc", "", "xyz" }) |id, seq, payload| {
        len += (try encode(input[len..], id, seq, payload)).len;
    }
    var remaining: []const u8 = input[0..len];
    try expect_feed(ingress.feed(""), 0, .incomplete);
    for ([_]u32{ 1, 2, 1 }, [_]u64{ 0, 0, 1 }, [_][]const u8{ "abc", "", "xyz" }) |id, seq, payload| {
        const result = ingress.feed(remaining);
        try expect_feed(result, z.frame.header_len + payload.len, .pending);
        remaining = remaining[result.consumed..];
        try testing.expectEqual(fixtures.header(id, seq, payload.len), ingress.inspect_pending().?);
        try expect_feed(ingress.feed(remaining), 0, .pending);
        try testing.expectError(error.FramePending, ingress.finish());
        try testing.expectError(error.NoAcceptedFrame, ingress.settle());
        try testing.expectEqual(@as(?u64, seq), recv(&slots[id - 1]).recv);
        const accepted = try ingress.accept_pending();
        try testing.expectEqual(@as(?u64, seq + 1), recv(&slots[id - 1]).recv);
        try testing.expectEqual(fixtures.header(id, seq, payload.len), accepted.header);
        try testing.expectEqualSlices(u8, payload, accepted.payload);
        try testing.expectEqual(@as(?z.frame.Header, null), ingress.inspect_pending());
        try testing.expectError(error.NoPendingFrame, ingress.accept_pending());
        try expect_feed(ingress.feed(remaining), 0, .awaiting_settlement);
        try testing.expectError(error.FramePending, ingress.finish());
        try testing.expectEqualSlices(u8, payload, accepted.payload);
        try ingress.settle();
    }
    try testing.expectEqual(@as(usize, 0), remaining.len);
    try ingress.finish();
    try ingress.finish();
    try expect_feed(ingress.feed(&input), 0, .ended);
}

test "every ingress split and bytewise input preserve validated content" {
    var wire: [z.frame.header_len + 5]u8 = undefined;
    const input = try encode(&wire, 1, 0, "hello");
    const expected = try z.codec.decode(input);
    for (0..input.len + 2) |split| {
        var backing: z.session.Storage = .{};
        var slots: [1]z.session.Slot = undefined;
        const session = try z.session.Session.init(&backing, &slots, 1);
        _ = try session.admit_stream(1);
        var storage: [5]u8 = undefined;
        var ingress_storage: z.ingress.Storage = .{};
        const ingress = z.ingress.Ingress.init(&ingress_storage, session, &storage);
        if (split <= input.len) {
            const first = ingress.feed(input[0..split]);
            if (split == input.len) {
                try expect_feed(first, input.len, .pending);
            } else {
                try expect_feed(first, split, .incomplete);
                try expect_feed(ingress.feed(input[split..]), input.len - split, .pending);
            }
        } else {
            for (input, 0..) |_, i| {
                try expect_feed(ingress.feed(input[i..][0..1]), 1, if (i + 1 == input.len) .pending else .incomplete);
            }
        }
        const view = try ingress.accept_pending();
        try testing.expectEqual(expected.header, view.header);
        try testing.expectEqualSlices(u8, expected.payload, view.payload);
        try testing.expectEqual(@as([*]const u8, &storage), view.payload.ptr);
        try ingress.settle();
        try ingress.finish();
    }
}

test "maximum ingress payload is borrowed intact" {
    var wire = [_]u8{0x9b} ** (z.frame.header_len + z.frame.max_payload_len);
    try z.frame.encode_header(&wire, fixtures.header(1, 0, z.frame.max_payload_len));
    var backing: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    _ = try session.admit_stream(1);
    var storage: [z.frame.max_payload_len]u8 = undefined;
    var ingress_storage: z.ingress.Storage = .{};
    const ingress = z.ingress.Ingress.init(&ingress_storage, session, &storage);
    try expect_feed(ingress.feed(wire[0..11]), 11, .incomplete);
    try expect_feed(ingress.feed(wire[11 .. wire.len - 1]), wire.len - 12, .incomplete);
    try expect_feed(ingress.feed(wire[wire.len - 1 ..]), 1, .pending);
    const value = try ingress.accept_pending();
    try testing.expectEqualSlices(u8, wire[z.frame.header_len..], value.payload);
    try ingress.settle();
    try ingress.finish();
}

test "structural errors and unknown streams are terminal with exact accounting" {
    var wire: [z.frame.header_len + 1]u8 = undefined;
    _ = try encode(&wire, 7, 0, "x");
    const Case = struct { offset: usize, byte: u8, used: usize, err: z.ingress.Error };
    const cases = [_]Case{
        .{ .offset = 0, .byte = 'X', .used = 24, .err = error.BadMagic },
        .{ .offset = 5, .byte = 2, .used = 24, .err = error.UnsupportedVersion },
        .{ .offset = 6, .byte = 255, .used = 24, .err = error.UnknownKind },
        .{ .offset = 7, .byte = 1, .used = 24, .err = error.UnsupportedFlags },
        .{ .offset = 11, .byte = 0, .used = 24, .err = error.ReservedStreamId },
        .{ .offset = 20, .byte = 255, .used = 24, .err = error.PayloadTooLarge },
        .{ .offset = 11, .byte = 7, .used = 25, .err = error.StreamNotFound },
    };
    var backing: z.session.Storage = .{};
    var slots: [2]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    _ = try session.admit_stream(1);
    for (cases) |case| {
        var invalid = wire;
        invalid[case.offset] = case.byte;
        var storage: [1]u8 = undefined;
        var ingress_storage: z.ingress.Storage = .{};
        const ingress = z.ingress.Ingress.init(&ingress_storage, session, &storage);
        const result = ingress.feed(&(invalid ++ wire));
        try expect_feed(result, case.used, .failed);
        try testing.expectEqual(case.err, result.event.failed);
        try expect_feed(ingress.feed(&wire), 0, .failed);
        try testing.expectError(case.err, ingress.accept_pending());
        try testing.expectError(case.err, ingress.finish());
        try testing.expectEqual(@as(usize, 1), session.active_count());
        try testing.expectEqual(@as(?u64, 0), recv(&slots[0]).recv);
    }
    var ingress_storage: z.ingress.Storage = .{};
    const ingress = z.ingress.Ingress.init(&ingress_storage, session, &.{});
    const result = ingress.feed(&wire);
    try expect_feed(result, z.frame.header_len, .failed);
    try testing.expectEqual(error.InsufficientStorage, result.event.failed);
}

test "EOF distinguishes header and payload truncation" {
    var wire: [z.frame.header_len + 3]u8 = undefined;
    const input = try encode(&wire, 1, 0, "abc");
    var backing: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    _ = try session.admit_stream(1);
    for (1..input.len) |cut| {
        var storage: [3]u8 = undefined;
        var ingress_storage: z.ingress.Storage = .{};
        const ingress = z.ingress.Ingress.init(&ingress_storage, session, &storage);
        try expect_feed(ingress.feed(input[0..cut]), cut, .incomplete);
        const err = if (cut < z.frame.header_len) error.TruncatedHeader else error.TruncatedPayload;
        try testing.expectError(err, ingress.finish());
        const result = ingress.feed(input[cut..]);
        try expect_feed(result, 0, .failed);
        try testing.expectEqual(err, result.event.failed);
    }
}

test "sequence rejection fails only its stream and subsequent feeds stop" {
    for ([_]u64{ 4, 0, 1 }) |seq| {
        var backing: z.session.Storage = .{};
        var slots: [2]z.session.Slot = undefined;
        const session = try z.session.Session.init(&backing, &slots, 1);
        const key = try session.admit_stream(1);
        const other = try session.admit_stream(2);
        try session.admit_frame(key, fixtures.header(1, 0, 0));
        try session.admit_frame(key, fixtures.header(1, 1, 0));
        var wire: [z.frame.header_len]u8 = undefined;
        const bytes = try encode(&wire, 1, seq, "");
        var ingress_storage: z.ingress.Storage = .{};
        const ingress = z.ingress.Ingress.init(&ingress_storage, session, &.{});
        try expect_feed(ingress.feed(bytes), bytes.len, .pending);
        const err = if (seq > 2) error.SequenceGap else error.SequenceBehind;
        try testing.expectError(err, ingress.accept_pending());
        try testing.expectEqual(@as(?u64, 2), recv(&slots[0]).recv);
        try testing.expectEqual(.failed, (try session.lookup(key)).state);
        try testing.expectEqual(.open, session.state());
        try testing.expectEqual(.open, (try session.lookup(other)).state);
        try session.admit_frame(other, fixtures.header(2, 0, 0));
        try expect_feed(ingress.feed(bytes), 0, .failed);
    }
}

test "pending handle rechecks stream and session lifecycle and generation at acceptance" {
    const actions = enum { closing_stream, closed_stream, failed_stream, closing_session, failed_session, reused_slot, new_lifetime };
    for (std.enums.values(actions)) |action| {
        var backing: z.session.Storage = .{};
        var slots: [1]z.session.Slot = undefined;
        const session = try z.session.Session.init(&backing, &slots, 1);
        const key = try session.admit_stream(1);
        var wire: [z.frame.header_len]u8 = undefined;
        const bytes = try encode(&wire, 1, 0, "");
        var ingress_storage: z.ingress.Storage = .{};
        const ingress = z.ingress.Ingress.init(&ingress_storage, session, &.{});
        try expect_feed(ingress.feed(bytes), bytes.len, .pending);
        const err: z.ingress.Error = switch (action) {
            .closing_stream => blk: {
                try session.begin_stream_close(key);
                break :blk error.Closing;
            },
            .closed_stream => blk: {
                try session.begin_stream_close(key);
                try session.finish_stream_close(key);
                break :blk error.Closed;
            },
            .failed_stream => blk: {
                try session.fail_stream(key);
                break :blk error.Failed;
            },
            .closing_session => blk: {
                try session.begin_close();
                break :blk error.Closing;
            },
            .failed_session => blk: {
                try session.fail();
                break :blk error.Failed;
            },
            .reused_slot => blk: {
                // Deliberately violate the host's pending-handle retirement
                // contract to verify replacement state still cannot be used.
                try fixtures.close_stream(session, key);
                _ = try session.admit_stream(2);
                break :blk error.StaleHandle;
            },
            .new_lifetime => blk: {
                try fixtures.close_stream(session, key);
                try session.begin_close();
                try session.finish_close();
                const replacement = try z.session.Session.init(&backing, &slots, 2);
                _ = try replacement.admit_stream(1);
                break :blk error.ForeignHandle;
            },
        };
        try testing.expectError(err, ingress.accept_pending());
        try testing.expectError(err, ingress.accept_pending());
        try testing.expectEqual(@as(?u64, 0), recv(&slots[0]).recv);
        try expect_feed(ingress.feed(bytes), 0, .failed);
    }
}

test "receive sequence exhaustion returns the final view once and never wraps" {
    var backing: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    const key = try session.admit_stream(1);
    const counter = recv(&slots[0]);
    const final = std.math.maxInt(u64);
    counter.recv = final;
    var wire: [z.frame.header_len]u8 = undefined;
    var ingress_storage: z.ingress.Storage = .{};
    const ingress = z.ingress.Ingress.init(&ingress_storage, session, &.{});
    try expect_feed(ingress.feed(try encode(&wire, 1, final, "")), wire.len, .pending);
    try testing.expectEqual(@as(?u64, final), counter.recv);
    try testing.expectEqual(final, (try ingress.accept_pending()).header.sequence);
    try testing.expectEqual(@as(?u64, null), counter.recv);
    try ingress.settle();
    try expect_feed(ingress.feed(try encode(&wire, 1, 0, "")), wire.len, .pending);
    try testing.expectError(error.SequenceExhausted, ingress.accept_pending());
    try testing.expectEqual(@as(?u64, null), counter.recv);
    try testing.expectEqual(.failed, (try session.lookup(key)).state);
    try testing.expectEqual(.open, session.state());
}

test "seeded interleaving preserves consumed bytes and per-stream acceptance" {
    const seeds = [_]u64{ 0x1101, 0x1102, 0x1103, 0x1104, 0x1105, 0x1106, 0x1107, 0x1108 };
    for (seeds) |seed| run_schedule(seed) catch |err| {
        std.debug.print("ingress seed 0x{x}\n", .{seed});
        return err;
    };
}

fn run_schedule(seed: u64) !void {
    const count = 96;
    const max_len = 31;
    var rng = std.Random.DefaultPrng.init(seed);
    const random = rng.random();
    var bytes: [count * (z.frame.header_len + max_len)]u8 = undefined;
    var ends: [count + 1]usize = undefined;
    var generated = [_]u64{0} ** 3;
    ends[0] = 0;
    for (0..count) |i| {
        const slot = random.uintLessThan(usize, generated.len);
        var data: [max_len]u8 = undefined;
        const payload = data[0..random.intRangeAtMost(usize, 0, max_len)];
        random.bytes(payload);
        const frame = try encode(bytes[ends[i]..], @intCast(slot + 1), generated[slot], payload);
        ends[i + 1] = ends[i] + frame.len;
        generated[slot] += 1;
    }
    var backing: z.session.Storage = .{};
    var slots: [generated.len]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    for (1..slots.len + 1) |id| _ = try session.admit_stream(@intCast(id));
    var storage: [max_len]u8 = undefined;
    var ingress_storage: z.ingress.Storage = .{};
    const ingress = z.ingress.Ingress.init(&ingress_storage, session, &storage);
    var accepted = [_]u64{0} ** generated.len;
    var cursor: usize = 0;
    var seen: usize = 0;
    while (cursor < ends[count]) {
        const end = @min(ends[count], cursor + random.intRangeAtMost(usize, 1, 137));
        while (cursor < end) {
            const result = ingress.feed(bytes[cursor..end]);
            try testing.expect(result.consumed > 0 and result.consumed <= end - cursor);
            cursor += result.consumed;
            for (&slots, accepted) |*slot, seq| try testing.expectEqual(@as(?u64, seq), recv(slot).recv);
            switch (result.event) {
                .incomplete => try testing.expectEqual(end, cursor),
                .pending => {
                    try testing.expect(seen < count);
                    try testing.expectEqual(ends[seen + 1], cursor);
                    const reference = try z.codec.decode(bytes[ends[seen]..ends[seen + 1]]);
                    try testing.expectEqual(reference.header, ingress.inspect_pending().?);
                    for (0..random.uintLessThan(usize, 5)) |_| try expect_feed(ingress.feed(bytes[cursor..end]), 0, .pending);
                    try testing.expectEqual(@as(?u64, reference.header.sequence), recv(&slots[reference.header.stream_id - 1]).recv);
                    const outcome = try ingress.accept_pending();
                    try testing.expectEqual(accepted[outcome.header.stream_id - 1], outcome.header.sequence);
                    accepted[outcome.header.stream_id - 1] += 1;
                    try testing.expectEqual(reference.header, outcome.header);
                    for (0..random.intRangeAtMost(usize, 1, 5)) |_| {
                        try expect_feed(ingress.feed(bytes[cursor..end]), 0, .awaiting_settlement);
                        try testing.expectEqualSlices(u8, reference.payload, outcome.payload);
                    }
                    try ingress.settle();
                    seen += 1;
                },
                else => return error.UnexpectedIngressEvent,
            }
        }
    }
    try testing.expectEqual(count, seen);
    try testing.expectEqual(generated, accepted);
    for (&slots, accepted) |*slot, seq| try testing.expectEqual(@as(?u64, seq), recv(slot).recv);
    try ingress.finish();
}
