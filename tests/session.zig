const std = @import("std");
const zicomm = @import("zicomm");
const session = zicomm.session;
const Metadata = @import("session_slot").Metadata;
const testing = std.testing;

fn header(id: u32, sequence: u64) zicomm.frame.Header {
    return .{
        .version = zicomm.protocol.v1,
        .kind = .data,
        .flags = 0,
        .stream_id = id,
        .sequence = sequence,
        .len = 0,
    };
}

fn close_stream(authority: *session.Session, key: session.StreamHandle) !void {
    try authority.begin_stream_close(key);
    try authority.finish_stream_close(key);
    try authority.retire_settled(key);
}

test "empty and zero-capacity sessions start open" {
    var storage: session.Storage = .{};
    try testing.expectError(error.InvalidLifetime, session.Session.init(&storage, &.{}, 0));
    const authority = try session.Session.init(&storage, &.{}, 1);
    try testing.expectEqual(.open, authority.state());
    try testing.expectEqual(@as(usize, 0), authority.capacity());
    try testing.expectEqual(@as(usize, 0), authority.active_count());
    try testing.expectError(error.StreamNotFound, authority.find(1));
    try testing.expectError(error.RegistryFull, authority.admit_stream(1));
    try testing.expectError(error.InvalidTransition, authority.finish_close());
    try testing.expectEqual(.open, authority.state());
    try authority.begin_close();
    try authority.finish_close();
    try testing.expectEqual(.closed, authority.state());
}

test "admission validates IDs, preserves state on failure, and enforces capacity" {
    var storage: session.Storage = .{};
    var slots: [2]session.Slot = undefined;
    const authority = try session.Session.init(&storage, &slots, 1);
    try testing.expectEqual(@as(usize, 2), authority.capacity());
    try testing.expectError(error.ReservedStreamId, authority.admit_stream(0));
    const first = try authority.admit_stream(3);
    try testing.expectEqual(@as(usize, 0), first.slot);
    try testing.expectEqual(@as(u64, 1), first.generation);
    try testing.expectError(error.DuplicateStreamId, authority.admit_stream(3));
    try testing.expectError(error.StreamIdNotIncreasing, authority.admit_stream(2));
    const second = try authority.admit_stream(7);
    try testing.expectEqual(@as(usize, 1), second.slot);
    try testing.expectError(error.RegistryFull, authority.admit_stream(8));
    try testing.expectEqual(@as(usize, 2), authority.active_count());
    try testing.expectEqual(first, try authority.find(3));
    try testing.expectEqual(second, try authority.find(7));
    try testing.expectEqual(session.StreamInfo{ .id = 3, .state = .open }, try authority.lookup(first));
    try testing.expectError(error.StreamNotFound, authority.find(8));

    try close_stream(authority, first);
    const third = try authority.admit_stream(8);
    try testing.expectEqual(first.slot, third.slot);
    try testing.expectEqual(first.generation + 1, third.generation);
}

test "lookup rejects invalid slots, stale generations and foreign sessions" {
    var storage_a: session.Storage = .{};
    var storage_b: session.Storage = .{};
    var a_slots: [1]session.Slot = undefined;
    var b_slots: [1]session.Slot = undefined;
    const a = try session.Session.init(&storage_a, &a_slots, 4);
    const b = try session.Session.init(&storage_b, &b_slots, 4);
    const key = try a.admit_stream(1);
    _ = try b.admit_stream(1);

    var forged = key;
    forged.slot = std.math.maxInt(usize);
    try testing.expectError(error.InvalidSlot, a.lookup(forged));
    forged = key;
    forged.generation += 1;
    try testing.expectError(error.StaleHandle, a.commit(forged));
    try testing.expectError(error.ForeignHandle, b.lookup(key));
    try testing.expectError(error.ForeignHandle, b.retire_settled(key));
    try testing.expectEqual(@as(u64, 0), try a.commit(key));

    try close_stream(a, key);
    try a.begin_close();
    try a.finish_close();
    const replacement = try session.Session.init(&storage_a, &a_slots, 5);
    const fresh = try replacement.admit_stream(1);
    try testing.expectEqual(key.scope, fresh.scope);
    try testing.expectEqual(key.generation, fresh.generation);
    try testing.expectError(error.ForeignHandle, replacement.lookup(key));
}

test "terminal retirement is explicit and slot reuse cannot revive old identities" {
    var storage: session.Storage = .{};
    var slots: [1]session.Slot = undefined;
    const authority = try session.Session.init(&storage, &slots, 1);
    const old = try authority.admit_stream(9);
    try testing.expectError(error.StreamNotTerminal, authority.retire_settled(old));
    try authority.begin_stream_close(old);
    try testing.expectError(error.StreamNotTerminal, authority.retire_settled(old));
    try authority.finish_stream_close(old);
    try testing.expectEqual(.closed, (try authority.lookup(old)).state);
    try authority.retire_settled(old);
    try testing.expectError(error.StaleHandle, authority.lookup(old));
    try testing.expectError(error.StreamNotFound, authority.find(9));
    try testing.expectError(error.StreamIdNotIncreasing, authority.admit_stream(9));
    try testing.expectError(error.StreamIdNotIncreasing, authority.admit_stream(5));
    const fresh = try authority.admit_stream(10);
    try testing.expectEqual(old.slot, fresh.slot);
    try testing.expectEqual(old.generation + 1, fresh.generation);
    try testing.expectError(error.StaleHandle, authority.retire_settled(old));
    try testing.expectError(error.StaleHandle, authority.commit(old));
    try testing.expectEqual(@as(u64, 0), try authority.commit(fresh));
}

test "streams advance independently and protocol failure is local" {
    var storage: session.Storage = .{};
    var slots: [2]session.Slot = undefined;
    const authority = try session.Session.init(&storage, &slots, 1);
    const a = try authority.admit_stream(2);
    const b = try authority.admit_stream(4);
    try testing.expectEqual(@as(u64, 0), try authority.commit(a));
    try testing.expectEqual(@as(u64, 0), try authority.commit(b));
    try testing.expectError(error.WrongStream, authority.admit_frame(a, header(4, 0)));
    try authority.admit_frame(a, header(2, 0));
    try authority.admit_frame(b, header(4, 0));
    try testing.expectError(error.SequenceGap, authority.admit_frame(a, header(2, 2)));
    try testing.expectEqual(.failed, (try authority.lookup(a)).state);
    try testing.expectEqual(.open, authority.state());
    try testing.expectEqual(.open, (try authority.lookup(b)).state);
    try authority.admit_frame(b, header(4, 1));
    try testing.expectEqual(@as(u64, 1), try authority.commit(b));
    try authority.retire_settled(a);
    try close_stream(authority, b);
}

test "closing fences work and requires empty registry before closure" {
    var storage: session.Storage = .{};
    var slots: [1]session.Slot = undefined;
    const authority = try session.Session.init(&storage, &slots, 1);
    const key = try authority.admit_stream(1);
    try testing.expectError(error.InvalidTransition, authority.finish_close());
    try authority.begin_close();
    try testing.expectError(error.InvalidTransition, authority.begin_close());
    try testing.expectError(error.Closing, authority.admit_stream(2));
    try testing.expectError(error.Closing, authority.commit(key));
    try testing.expectError(error.Closing, authority.admit_frame(key, header(1, 0)));
    try testing.expectError(error.StreamsRemain, authority.finish_close());
    try testing.expectEqual(.closing, authority.state());
    try testing.expectEqual(key, try authority.find(1));
    try testing.expectEqual(.open, (try authority.lookup(key)).state);
    try authority.begin_stream_close(key);
    try authority.finish_stream_close(key);
    try testing.expectError(error.StreamsRemain, authority.finish_close());
    try authority.retire_settled(key);
    try authority.finish_close();

    try testing.expectError(error.Closed, authority.admit_stream(2));
    try testing.expectError(error.InvalidTransition, authority.begin_close());
    try testing.expectError(error.InvalidTransition, authority.finish_close());
    try testing.expectError(error.InvalidTransition, authority.fail());
    try testing.expectEqual(.closed, authority.state());
}

test "failed sessions preserve handles for explicit drain and remain terminal" {
    for ([_]bool{ false, true }) |closing| {
        var storage: session.Storage = .{};
        var slots: [1]session.Slot = undefined;
        const authority = try session.Session.init(&storage, &slots, 1);
        const key = try authority.admit_stream(1);
        if (closing) try authority.begin_close();
        try authority.fail();
        try testing.expectEqual(.failed, authority.state());
        try testing.expectEqual(key, try authority.find(1));
        try testing.expectEqual(.open, (try authority.lookup(key)).state);
        try testing.expectError(error.Failed, authority.admit_stream(2));
        try testing.expectError(error.Failed, authority.commit(key));
        try testing.expectError(error.Failed, authority.admit_frame(key, header(1, 0)));
        try testing.expectError(error.StreamNotTerminal, authority.retire_settled(key));
        try authority.fail_stream(key);
        try authority.retire_settled(key);
        try testing.expectError(error.StaleHandle, authority.lookup(key));
        try testing.expectEqual(@as(usize, 0), authority.active_count());
        try testing.expectError(error.InvalidTransition, authority.finish_close());
        try testing.expectError(error.InvalidTransition, authority.begin_close());
        try testing.expectError(error.InvalidTransition, authority.fail());
        try testing.expectEqual(.failed, authority.state());
    }
}

test "maximum generation is issued once and the slot never wraps" {
    var storage: session.Storage = .{};
    var slots: [2]session.Slot = undefined;
    const authority = try session.Session.init(&storage, &slots, 1);
    const meta: *Metadata = @ptrCast(&slots[0].metadata);
    meta.generation = std.math.maxInt(u64) - 1;
    const last = try authority.admit_stream(1);
    try testing.expectEqual(std.math.maxInt(u64), last.generation);
    try close_stream(authority, last);
    try testing.expectError(error.StaleHandle, authority.lookup(last));
    const fresh = try authority.admit_stream(2);
    try testing.expectEqual(@as(usize, 1), fresh.slot);
    try testing.expectError(error.GenerationExhausted, authority.admit_stream(3));
    try testing.expectEqual(@as(usize, 1), authority.active_count());
    try close_stream(authority, fresh);
    const next = try authority.admit_stream(3);
    try testing.expectEqual(fresh.slot, next.slot);
    try testing.expectEqual(fresh.generation + 1, next.generation);
    try testing.expectEqual(std.math.maxInt(u64), meta.generation);
}

test "seeded registry operations reuse bounded caller slots" {
    var storage: session.Storage = .{};
    var slots: [4]session.Slot = undefined;
    const authority = try session.Session.init(&storage, &slots, 1);
    var keys = [_]?session.StreamHandle{null} ** slots.len;
    var retired = [_]?session.StreamHandle{null} ** slots.len;
    var prng = std.Random.DefaultPrng.init(0x8038);
    const random = prng.random();
    var next_id: u32 = 1;
    var active: usize = 0;
    for (0..1000) |_| {
        const index = random.uintLessThan(usize, slots.len);
        if (keys[index]) |key| {
            try close_stream(authority, key);
            retired[index] = key;
            keys[index] = null;
            active -= 1;
        } else {
            const key = try authority.admit_stream(next_id);
            try testing.expectEqual(key, try authority.find(next_id));
            next_id += 1;
            keys[index] = key;
            active += 1;
        }
        try testing.expectEqual(active, authority.active_count());
        for (retired) |entry| {
            if (entry) |key| try testing.expectError(error.StaleHandle, authority.lookup(key));
        }
    }
    try authority.begin_close();
    for (keys) |entry| {
        if (entry) |key| try close_stream(authority, key);
    }
    try authority.finish_close();
}

test "session uses assembled frame metadata without retaining receiver storage" {
    var storage: session.Storage = .{};
    var slots: [1]session.Slot = undefined;
    const authority = try session.Session.init(&storage, &slots, 1);
    const key = try authority.admit_stream(3);
    const sequence = try authority.commit(key);
    var metadata = header(3, sequence);
    metadata.len = 1;
    var wire: [zicomm.frame.header_len + 1]u8 = undefined;
    const encoded = try zicomm.codec.encode(&wire, .{ .header = metadata, .payload = "z" });
    var payload: [1]u8 = undefined;
    var receiver = zicomm.frame.Receiver.init(&payload);
    const result = receiver.feed(encoded);
    try testing.expectEqual(.complete, std.meta.activeTag(result.event));
    const assembled = result.event.complete;
    try authority.admit_frame(try authority.find(assembled.header.stream_id), assembled.header);
    try receiver.settle();
    try receiver.finish();
    try authority.admit_frame(key, header(3, 1));
    try close_stream(authority, key);
}
