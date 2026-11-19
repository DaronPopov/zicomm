const std = @import("std");
const zicomm = @import("zicomm");
const stream = zicomm.stream;
const Data = @import("stream_data").Data;
const testing = std.testing;
const max_sequence = std.math.maxInt(u64);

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

fn fixture(authority: *stream.Stream) *Data {
    return @ptrCast(@alignCast(authority));
}

test "streams open at zero and reject reserved IDs" {
    var storage: stream.Storage = .{};
    try testing.expectError(error.ReservedStreamId, stream.Stream.init(&storage, 0));
    const authority = try stream.Stream.init(&storage, std.math.maxInt(u32));

    try testing.expectEqual(std.math.maxInt(u32), authority.id());
    try testing.expectEqual(.open, authority.state());
    try testing.expectEqual(@as(u64, 0), try authority.next_send());
    try testing.expectEqual(@as(u64, 0), try authority.next_recv());
    try testing.expectEqual(@sizeOf(Data), @sizeOf(stream.Storage));
}

test "outbound commit assigns sequences and a wrong target takes no position" {
    var storage: stream.Storage = .{};
    const authority = try stream.Stream.init(&storage, 7);

    try testing.expectError(error.WrongStream, authority.commit(8));
    for (0..8) |position| {
        try testing.expectEqual(position, try authority.next_send());
        try testing.expectEqual(position, try authority.commit(7));
        try testing.expectEqual(@as(u64, 0), try authority.next_recv());
    }
}

test "inbound accepts the next sequence only for its own stream" {
    var storage: stream.Storage = .{};
    const authority = try stream.Stream.init(&storage, 7);

    try testing.expectError(error.WrongStream, authority.admit(header(8, 0)));
    for (0..8) |position| {
        try testing.expectEqual(position, try authority.next_recv());
        try authority.admit(header(7, position));
        try testing.expectEqual(@as(u64, 0), try authority.next_send());
    }
}

test "duplicate, stale and ahead sequences fail without advancing" {
    const cases = .{
        .{ 1, error.SequenceBehind },
        .{ 0, error.SequenceBehind },
        .{ 3, error.SequenceGap },
    };
    inline for (cases) |case| {
        var storage: stream.Storage = .{};
        const authority = try stream.Stream.init(&storage, 7);
        try authority.admit(header(7, 0));
        try authority.admit(header(7, 1));
        try testing.expectError(case[1], authority.admit(header(7, case[0])));
        try testing.expectEqual(@as(?u64, 2), fixture(authority).recv);
        try testing.expectEqual(.failed, authority.state());
        try testing.expectError(error.Failed, authority.admit(header(7, 2)));
        try testing.expectError(error.Failed, authority.commit(7));
    }
}

test "closing fences new work and owner settlement closes" {
    var storage: stream.Storage = .{};
    const authority = try stream.Stream.init(&storage, 1);
    _ = try authority.commit(1);
    try authority.admit(header(1, 0));
    try testing.expectError(error.InvalidTransition, authority.finish_close());

    try authority.begin_close();
    try testing.expectEqual(.closing, authority.state());
    try testing.expectError(error.Closing, authority.commit(1));
    try testing.expectError(error.Closing, authority.admit(header(1, 1)));
    try testing.expectError(error.Closing, authority.next_send());
    try testing.expectError(error.Closing, authority.next_recv());
    try testing.expectError(error.InvalidTransition, authority.begin_close());
    try testing.expectEqual(@as(?u64, 1), fixture(authority).send);
    try testing.expectEqual(@as(?u64, 1), fixture(authority).recv);

    try authority.finish_close();
    try testing.expectEqual(.closed, authority.state());
    try testing.expectError(error.Closed, authority.commit(1));
    try testing.expectError(error.Closed, authority.admit(header(1, 1)));
    try testing.expectError(error.InvalidTransition, authority.begin_close());
    try testing.expectError(error.InvalidTransition, authority.finish_close());
    try testing.expectError(error.InvalidTransition, authority.fail());
    try testing.expectEqual(.closed, authority.state());
}

test "owner can fail open or closing streams and failure is terminal" {
    for ([_]bool{ false, true }) |closing| {
        var storage: stream.Storage = .{};
        const authority = try stream.Stream.init(&storage, 1);
        if (closing) try authority.begin_close();
        try authority.fail();

        try testing.expectEqual(.failed, authority.state());
        try testing.expectError(error.Failed, authority.commit(1));
        try testing.expectError(error.Failed, authority.admit(header(1, 0)));
        try testing.expectError(error.Failed, authority.next_send());
        try testing.expectError(error.Failed, authority.next_recv());
        try testing.expectError(error.InvalidTransition, authority.begin_close());
        try testing.expectError(error.InvalidTransition, authority.finish_close());
        try testing.expectError(error.InvalidTransition, authority.fail());
        try testing.expectEqual(.failed, authority.state());
    }
}

test "send maximum is assigned once with no wraparound" {
    var storage: stream.Storage = .{};
    const authority = try stream.Stream.init(&storage, 7);
    fixture(authority).send = max_sequence - 1;
    try testing.expectEqual(max_sequence - 1, try authority.commit(7));
    try testing.expectEqual(max_sequence, try authority.next_send());
    try testing.expectEqual(max_sequence, try authority.commit(7));
    try testing.expectError(error.SequenceExhausted, authority.next_send());
    try testing.expectEqual(.open, authority.state());
    try authority.admit(header(7, 0));

    try testing.expectError(error.SequenceExhausted, authority.commit(7));
    try testing.expectEqual(.failed, authority.state());
    try testing.expectEqual(@as(?u64, null), fixture(authority).send);
    try testing.expectError(error.Failed, authority.commit(7));
}

test "receive maximum is admitted once with no wraparound" {
    var storage: stream.Storage = .{};
    const authority = try stream.Stream.init(&storage, 7);
    fixture(authority).recv = max_sequence - 1;
    try authority.admit(header(7, max_sequence - 1));
    try testing.expectEqual(max_sequence, try authority.next_recv());
    try authority.admit(header(7, max_sequence));
    try testing.expectError(error.SequenceExhausted, authority.next_recv());
    try testing.expectEqual(.open, authority.state());
    try testing.expectEqual(@as(u64, 0), try authority.commit(7));

    try testing.expectError(error.SequenceExhausted, authority.admit(header(7, 0)));
    try testing.expectEqual(.failed, authority.state());
    try testing.expectEqual(@as(?u64, null), fixture(authority).recv);
    try testing.expectError(error.Failed, authority.admit(header(7, 0)));
}

test "seeded schedules maintain independent stream and direction counters" {
    var storage: [3]stream.Storage = .{ .{}, .{}, .{} };
    var authorities: [storage.len]*stream.Stream = undefined;
    for (&storage, &authorities, 1..) |*slot, *authority, id| {
        authority.* = try stream.Stream.init(slot, @intCast(id));
    }

    var prng = std.Random.DefaultPrng.init(0x0707);
    const random = prng.random();
    var send = [_]u64{0} ** storage.len;
    var recv = [_]u64{0} ** storage.len;
    for (0..1024) |_| {
        const i = random.uintLessThan(usize, storage.len);
        const authority = authorities[i];
        if (random.boolean()) {
            try testing.expectEqual(send[i], try authority.commit(authority.id()));
            send[i] += 1;
        } else {
            try authority.admit(header(authority.id(), recv[i]));
            recv[i] += 1;
        }
        for (authorities, send, recv) |item, sent, received| {
            try testing.expectEqual(sent, try item.next_send());
            try testing.expectEqual(received, try item.next_recv());
        }
    }
}

test "codec and receiver provide admission metadata while retaining payload ownership" {
    var storage: stream.Storage = .{};
    const authority = try stream.Stream.init(&storage, 7);
    var payload_buf: [1]u8 = undefined;
    var receiver = zicomm.frame.Receiver.init(&payload_buf);

    for ([_]u8{ 'a', 'b' }) |byte| {
        const sequence = try authority.commit(7);
        var metadata = header(7, sequence);
        metadata.len = 1;
        var wire: [zicomm.frame.header_len + 1]u8 = undefined;
        const encoded = try zicomm.codec.encode(&wire, .{ .header = metadata, .payload = &.{byte} });
        const decoded = try zicomm.codec.decode(encoded);

        const first = receiver.feed(encoded[0..5]);
        try testing.expectEqual(.incomplete, std.meta.activeTag(first.event));
        const result = receiver.feed(encoded[first.consumed..]);
        try testing.expectEqual(.complete, std.meta.activeTag(result.event));
        try testing.expectEqual(decoded.header, result.event.complete.header);
        try testing.expectEqualSlices(u8, decoded.payload, result.event.complete.payload);
        try testing.expectEqual(sequence, try authority.next_recv());
        try authority.admit(result.event.complete.header);
        try receiver.settle();
    }
    try receiver.finish();
    try testing.expectEqual(@as(u64, 2), try authority.next_send());
    try testing.expectEqual(@as(u64, 2), try authority.next_recv());
}

test "stream storage contains only bounded scalar state" {
    comptime {
        const fields = @typeInfo(Data).@"struct".fields;
        const expected = .{ u32, stream.State, ?u64, ?u64 };
        if (fields.len != expected.len) @compileError("unexpected stream storage fields");
        for (fields, expected) |field, Field| {
            if (field.type != Field) @compileError("unexpected stream storage field type");
        }
    }
}
