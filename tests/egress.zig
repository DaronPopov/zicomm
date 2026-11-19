const std = @import("std");
const z = @import("zicomm");
const testing = std.testing;
const Metadata = @import("session_slot").Metadata;
const StreamData = @import("stream_data").Data;
const data = @intFromEnum(z.protocol.Kind.data);
const fixtures = @import("harness/fixtures.zig");

fn stream_data(slot: *z.session.Slot) *StreamData {
    const meta: *Metadata = @ptrCast(&slot.metadata);
    return @ptrCast(@alignCast(meta.authority.?));
}

test "prepare publishes no sequence and copies the producer payload once" {
    var backing: z.session.Storage = .{};
    var slots: [2]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    const a = try session.admit_stream(1);
    const b = try session.admit_stream(2);
    var output: [32]u8 = @splat(0xcc);
    var storage: z.egress.Storage = .{};
    const egress = z.egress.Egress.init(&storage, session, &output);
    var payload = [_]u8{ 'a', 'b', 'c' };

    try testing.expectEqual(.idle, egress.state());
    try testing.expectError(error.NoPreparedFrame, egress.commit_prepared());
    try testing.expectError(error.NoCommittedFrame, egress.settle_handoff());
    try egress.prepare(a, data, 0, &payload);
    try testing.expectEqualStrings("abc", &payload);
    try testing.expectEqual(.prepared, egress.state());
    try testing.expectError(error.FramePrepared, egress.prepare(b, data, 0, "wrong"));
    try testing.expectError(error.NoCommittedFrame, egress.settle_handoff());
    try testing.expectError(error.NoCommittedFrame, egress.fail_committed());
    try testing.expectEqual(@as(?u64, 0), stream_data(&slots[0]).send);
    @memset(&payload, 'z');

    // Another operation can take the next position while a frame is staged.
    try testing.expectEqual(@as(u64, 0), try session.commit(a));
    const committed = try egress.commit_prepared();
    try testing.expectEqual(@as(u64, 1), committed.sequence);
    try testing.expectEqual(@as(?u64, 2), stream_data(&slots[0]).send);
    try testing.expectEqual(@as(?u64, 0), stream_data(&slots[1]).send);
    try testing.expectEqualStrings("abc", (try z.codec.decode(committed.bytes)).payload);
    try testing.expectEqual(fixtures.header(1, 1, 3), (try z.codec.decode(committed.bytes)).header);
    try testing.expect(std.mem.allEqual(u8, output[committed.bytes.len..], 0xcc));
    try testing.expectEqual(.committed, egress.state());
    try testing.expectError(error.FrameCommitted, egress.commit_prepared());
    try testing.expectError(error.FrameCommitted, egress.cancel_prepared());
    try testing.expectError(error.FrameCommitted, egress.prepare(b, data, 0, "wrong"));
    try testing.expectEqualStrings("abc", (try z.codec.decode(committed.bytes)).payload);
    try egress.settle_handoff();
    try testing.expectEqual(.idle, egress.state());
    try testing.expectError(error.NoCommittedFrame, egress.settle_handoff());

    try egress.prepare(b, data, 0, "");
    try egress.cancel_prepared();
    try testing.expectEqual(@as(?u64, 0), stream_data(&slots[1]).send);
    try egress.prepare(b, data, 0, "");
    const second = try egress.commit_prepared();
    try testing.expectEqual(fixtures.header(2, 0, 0), (try z.codec.decode(second.bytes)).header);
    try egress.settle_handoff();
}

test "invalid preparation leaves output unchanged and consumes no sequence" {
    var backing: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    const key = try session.admit_stream(1);
    var storage: z.egress.Storage = .{};
    var output: [z.frame.header_len + 1]u8 = @splat(0xa5);
    const egress = z.egress.Egress.init(&storage, session, &output);
    var bad = key;
    bad.slot = 1;
    try testing.expectError(error.InvalidSlot, egress.prepare(bad, data, 0, ""));
    bad = key;
    bad.lifetime += 1;
    try testing.expectError(error.ForeignHandle, egress.prepare(bad, data, 0, ""));
    bad = key;
    bad.generation += 1;
    try testing.expectError(error.StaleHandle, egress.prepare(bad, data, 0, ""));
    try testing.expectError(error.UnknownKind, egress.prepare(key, 0, 0, "a"));
    try testing.expectError(error.UnknownKind, egress.prepare(key, 255, 0, "a"));
    try testing.expectError(error.UnsupportedFlags, egress.prepare(key, data, 128, "a"));
    try testing.expectError(error.OutputTooSmall, egress.prepare(key, data, 0, "ab"));
    try testing.expectError(error.OverlappingBuffers, egress.prepare(key, data, 0, output[0..1]));
    try testing.expectError(error.OverlappingBuffers, egress.prepare(key, data, 0, output[24..25]));
    const oversized = [_]u8{7} ** (z.frame.max_payload_len + 1);
    try testing.expectError(error.PayloadTooLarge, egress.prepare(key, data, 0, &oversized));
    try testing.expectEqual(.idle, egress.state());
    try testing.expect(std.mem.allEqual(u8, &output, 0xa5));
    try testing.expectEqual(@as(?u64, 0), stream_data(&slots[0]).send);
    try egress.prepare(key, data, 0, "q");
    try testing.expectEqual(@as(u64, 0), (try egress.commit_prepared()).sequence);
    try egress.settle_handoff();
}

test "commit rechecks handles and lifecycle after preparation" {
    const Action = enum { stream_closing, stream_closed, stream_failed, session_closing, session_failed, slot_reused, lifetime_replaced };
    for (std.enums.values(Action)) |action| {
        var backing: z.session.Storage = .{};
        var slots: [1]z.session.Slot = undefined;
        const session = try z.session.Session.init(&backing, &slots, 1);
        const key = try session.admit_stream(1);
        var storage: z.egress.Storage = .{};
        var output: [z.frame.header_len]u8 = undefined;
        const egress = z.egress.Egress.init(&storage, session, &output);
        try egress.prepare(key, data, 0, "");
        const expected: z.egress.Error = switch (action) {
            .stream_closing => blk: {
                try session.begin_stream_close(key);
                break :blk error.Closing;
            },
            .stream_closed => blk: {
                try session.begin_stream_close(key);
                try session.finish_stream_close(key);
                break :blk error.Closed;
            },
            .stream_failed => blk: {
                try session.fail_stream(key);
                break :blk error.Failed;
            },
            .session_closing => blk: {
                try session.begin_close();
                break :blk error.Closing;
            },
            .session_failed => blk: {
                try session.fail();
                break :blk error.Failed;
            },
            .slot_reused => blk: {
                try fixtures.close_stream(session, key);
                _ = try session.admit_stream(2);
                break :blk error.StaleHandle;
            },
            .lifetime_replaced => blk: {
                // Force a replacement in place to verify lifetime rejection.
                try fixtures.close_stream(session, key);
                try session.begin_close();
                try session.finish_close();
                const next = try z.session.Session.init(&backing, &slots, 2);
                _ = try next.admit_stream(1);
                break :blk error.ForeignHandle;
            },
        };
        try testing.expectError(expected, egress.commit_prepared());
        try testing.expectEqual(.prepared, egress.state());
        try testing.expectEqual(@as(?u64, 0), stream_data(&slots[0]).send);
        try egress.cancel_prepared();
        try testing.expectEqual(.idle, egress.state());
    }
}

test "final outbound sequence is encoded exactly and exhaustion does not wrap" {
    var backing: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    const key = try session.admit_stream(1);
    const counter = stream_data(&slots[0]);
    const last = std.math.maxInt(u64);
    counter.send = last;
    var storage: z.egress.Storage = .{};
    var output: [z.frame.header_len]u8 = undefined;
    const egress = z.egress.Egress.init(&storage, session, &output);
    try egress.prepare(key, data, 0, "");
    try testing.expectEqual(@as(?u64, last), counter.send);
    const committed = try egress.commit_prepared();
    try testing.expectEqual(last, committed.sequence);
    try testing.expectEqual(last, (try z.codec.decode(committed.bytes)).header.sequence);
    try testing.expectEqual(@as(?u64, null), counter.send);
    try egress.settle_handoff();
    try egress.prepare(key, data, 0, "");
    try testing.expectError(error.SequenceExhausted, egress.commit_prepared());
    try testing.expectEqual(@as(?u64, null), counter.send);
    try testing.expectEqual(.failed, (try session.lookup(key)).state);
    try testing.expectEqual(.open, session.state());
    try egress.cancel_prepared();
}

test "abandonment explicitly fails the sending session without rewinding" {
    for ([_]z.session.State{ .open, .closing, .failed }) |state| {
        var backing: z.session.Storage = .{};
        var slots: [2]z.session.Slot = undefined;
        const session = try z.session.Session.init(&backing, &slots, 1);
        const key = try session.admit_stream(1);
        const other = try session.admit_stream(2);
        var storage: z.egress.Storage = .{};
        var output: [z.frame.header_len + 1]u8 = undefined;
        const egress = z.egress.Egress.init(&storage, session, &output);
        try egress.prepare(key, data, 0, "z");
        const frame = try egress.commit_prepared();
        try testing.expectEqual(@as(u64, 0), frame.sequence);
        try testing.expectError(error.FrameCommitted, egress.cancel_prepared());
        switch (state) {
            .open => {},
            .closing => try session.begin_close(),
            .failed => try session.fail(),
            .closed => unreachable,
        }
        try egress.fail_committed();
        try testing.expectEqual(.failed, session.state());
        try testing.expectEqual(.failed, egress.state());
        try testing.expectEqual(@as(?u64, 1), stream_data(&slots[0]).send);
        try testing.expectEqual(@as(?u64, 0), stream_data(&slots[1]).send);
        try testing.expectError(error.Failed, session.commit(other));
        try testing.expectError(error.Failed, egress.prepare(key, data, 0, "z"));
        try testing.expectError(error.NoCommittedFrame, egress.settle_handoff());
    }
}

test "in-memory round trip preserves maximum and empty payloads across separate sessions" {
    var tx_store: z.session.Storage = .{};
    var tx_slots: [2]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_store, &tx_slots, 1);
    const keys = [_]z.session.StreamHandle{ try tx.admit_stream(1), try tx.admit_stream(2) };
    var rx_store: z.session.Storage = .{};
    var rx_slots: [2]z.session.Slot = undefined;
    const rx = try z.session.Session.init(&rx_store, &rx_slots, 1);
    _ = try rx.admit_stream(1);
    _ = try rx.admit_stream(2);
    var outbound: z.egress.Storage = .{};
    var wire: [z.frame.header_len + z.frame.max_payload_len]u8 = undefined;
    const egress = z.egress.Egress.init(&outbound, tx, &wire);
    var inbound: z.ingress.Storage = .{};
    var workspace: [z.frame.max_payload_len]u8 = undefined;
    const ingress = z.ingress.Ingress.init(&inbound, rx, &workspace);
    var large: [z.frame.max_payload_len]u8 = @splat(0x9c);
    large[large.len - 1] = 0x37;

    for ([_]usize{ 0, 1, 0, 1 }, [_]u64{ 0, 0, 1, 1 }, [_][]const u8{ &large, "", "hello", "again" }) |slot, seq, payload| {
        try egress.prepare(keys[slot], data, 0, payload);
        const committed = try egress.commit_prepared();
        try testing.expectEqual(seq, committed.sequence);
        const snapshot = std.hash.Wyhash.hash(0, committed.bytes);
        var offset: usize = 0;
        while (offset < committed.bytes.len) {
            const end = @min(offset + 97, committed.bytes.len);
            const result = ingress.feed(committed.bytes[offset..end]);
            try testing.expectEqual(end - offset, result.consumed);
            offset += result.consumed;
            if (offset < committed.bytes.len) {
                try testing.expectEqual(.incomplete, std.meta.activeTag(result.event));
                try testing.expectError(error.FrameCommitted, egress.prepare(keys[slot], data, 0, "overwrite"));
            } else try testing.expectEqual(.pending, std.meta.activeTag(result.event));
        }
        try testing.expectEqual(@as(usize, 0), ingress.feed(committed.bytes).consumed);
        const accepted = try ingress.accept_pending();
        try testing.expectEqual(fixtures.header(@intCast(slot + 1), seq, payload.len), accepted.header);
        try testing.expectEqualSlices(u8, payload, accepted.payload);
        try testing.expectEqual(@as(usize, 0), ingress.feed(committed.bytes).consumed);
        try testing.expectEqual(snapshot, std.hash.Wyhash.hash(0, committed.bytes));
        try ingress.settle();
        try egress.settle_handoff();
    }
    try ingress.finish();
    for (&tx_slots, &rx_slots) |*tx_slot, *rx_slot| {
        try testing.expectEqual(@as(?u64, 2), stream_data(tx_slot).send);
        try testing.expectEqual(@as(?u64, 2), stream_data(rx_slot).recv);
        try testing.expectEqual(@as(?u64, 0), stream_data(tx_slot).recv);
        try testing.expectEqual(@as(?u64, 0), stream_data(rx_slot).send);
    }
}

test "seeded egress schedules match independent stream positions" {
    for ([_]u64{ 0x1201, 0x1202, 0x1203, 0x1204, 0x1205, 0x1206, 0x1207, 0x1208 }) |seed| {
        schedule(seed) catch |err| {
            std.debug.print("egress seed 0x{x}\n", .{seed});
            return err;
        };
    }
}

fn schedule(seed: u64) !void {
    var backing: z.session.Storage = .{};
    var slots: [4]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    var keys: [slots.len]z.session.StreamHandle = undefined;
    for (&keys, 1..) |*key, id| key.* = try session.admit_stream(@intCast(id));
    var storage: z.egress.Storage = .{};
    var output: [z.frame.header_len + 16]u8 = undefined;
    const egress = z.egress.Egress.init(&storage, session, &output);
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    var expected = [_]u64{0} ** slots.len;
    var active = [_]bool{true} ** slots.len;
    for (0..128) |i| {
        const slot = random.uintLessThan(usize, slots.len);
        var bytes: [16]u8 = undefined;
        const payload = bytes[0..random.intRangeAtMost(usize, 0, bytes.len)];
        random.bytes(payload);
        if (random.uintLessThan(u8, 8) == 0) {
            try testing.expectError(error.UnknownKind, egress.prepare(keys[slot], 0, 0, payload));
        } else {
            try egress.prepare(keys[slot], data, 0, payload);
            if (i > 70 and slot != 0 and active[slot] and random.boolean()) {
                try session.begin_stream_close(keys[slot]);
                active[slot] = false;
            }
            if (!active[slot]) {
                try testing.expectError(error.Closing, egress.commit_prepared());
                try egress.cancel_prepared();
            } else if (random.uintLessThan(u8, 4) == 0) {
                try egress.cancel_prepared();
            } else {
                const committed = try egress.commit_prepared();
                try testing.expectEqual(expected[slot], committed.sequence);
                expected[slot] += 1;
                var gathered: [output.len]u8 = undefined;
                var offset: usize = 0;
                while (offset < committed.bytes.len) {
                    const end = @min(committed.bytes.len, offset + random.intRangeAtMost(usize, 1, 9));
                    @memcpy(gathered[offset..end], committed.bytes[offset..end]);
                    offset = end;
                    try testing.expectError(error.FrameCommitted, egress.commit_prepared());
                    try testing.expectError(error.FrameCommitted, egress.prepare(keys[slot], data, 0, "overwrite"));
                }
                try testing.expectEqualSlices(u8, gathered[0..offset], committed.bytes);
                const decoded = try z.codec.decode(gathered[0..offset]);
                try testing.expectEqual(fixtures.header(@intCast(slot + 1), committed.sequence, payload.len), decoded.header);
                try testing.expectEqualSlices(u8, payload, decoded.payload);
                try egress.settle_handoff();
            }
        }
        for (&slots, expected) |*entry, seq| try testing.expectEqual(@as(?u64, seq), stream_data(entry).send);
    }
}

test "failure cannot affect a replacement session at the same address" {
    var backing: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&backing, &slots, 1);
    const key = try session.admit_stream(1);
    var storage: z.egress.Storage = .{};
    var output: [z.frame.header_len + 1]u8 = undefined;
    const egress = z.egress.Egress.init(&storage, session, &output);
    try egress.prepare(key, data, 0, "a");
    const committed = try egress.commit_prepared();
    const snapshot = committed.bytes[0..output.len].*;

    // Intentionally break the owner's lifecycle obligation to verify that
    // failure cannot resolve into a replacement authority.
    try fixtures.close_stream(session, key);
    try session.begin_close();
    try session.finish_close();
    const replacement = try z.session.Session.init(&backing, &slots, 2);
    const fresh = try replacement.admit_stream(1);
    try testing.expectError(error.ForeignHandle, egress.fail_committed());
    try testing.expectEqual(.committed, egress.state());
    try testing.expectEqual(.open, replacement.state());
    try testing.expectEqual(@as(u64, 0), try replacement.commit(fresh));
    try testing.expectEqualSlices(u8, &snapshot, committed.bytes);
}
