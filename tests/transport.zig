const std = @import("std");
const z = @import("zicomm");
const t = z.transport;
const testing = std.testing;
const kind = @intFromEnum(z.protocol.Kind.data);

const BadAdapter = struct {
    read_count: usize,
    write_count: usize,
    calls: usize = 0,
    closes: usize = 0,

    const ops: t.Ops = .{ .read = read, .write = write, .close = close };

    fn read(context: *anyopaque, _: []u8) t.ReadResult {
        const self: *BadAdapter = @ptrCast(@alignCast(context));
        self.calls += 1;
        return .{ .progress = self.read_count };
    }

    fn write(context: *anyopaque, _: []const u8) t.WriteResult {
        const self: *BadAdapter = @ptrCast(@alignCast(context));
        self.calls += 1;
        return .{ .progress = self.write_count };
    }

    fn close(context: *anyopaque) void {
        const self: *BadAdapter = @ptrCast(@alignCast(context));
        self.closes += 1;
    }
};

test "adapter validates progress and retains terminal errors until close" {
    var dest: [1]u8 = undefined;
    var context: BadAdapter = .{ .read_count = 0, .write_count = 2 };
    var adapter = t.Adapter.init(&context, &BadAdapter.ops);
    try testing.expect(!adapter.supports_shutdown_write());
    try testing.expectEqual(.unsupported, std.meta.activeTag(adapter.shutdown_write()));
    try testing.expectEqual(@as(usize, 0), adapter.read(&.{}).progress);
    try testing.expectEqual(@as(usize, 0), adapter.write("").progress);
    try testing.expectEqual(@as(usize, 0), context.calls);
    try testing.expectEqual(error.InvalidProgress, adapter.read(&dest).failed);
    try testing.expectEqual(error.InvalidProgress, adapter.write("x").failed);
    try testing.expectEqual(error.InvalidProgress, adapter.state().status.failed);
    try testing.expectEqual(@as(usize, 1), context.calls);
    adapter.close();
    adapter.close();
    try testing.expectEqual(@as(usize, 1), context.closes);
    try testing.expectEqual(error.AdapterClosed, adapter.read(&dest).failed);

    context.read_count = 2;
    adapter = .init(&context, &BadAdapter.ops);
    try testing.expectEqual(error.InvalidProgress, adapter.read(&dest).failed);
    adapter.close();
    adapter = .init(&context, &BadAdapter.ops);
    try testing.expectEqual(error.InvalidProgress, adapter.write("x").failed);
    adapter.close();
}

test "bounded memory link preserves duplex order, wrap and independent EOF" {
    var forward: [3]u8 = undefined;
    var reverse: [3]u8 = undefined;
    var ab = t.memory.Pipe.init(&forward);
    var ba = t.memory.Pipe.init(&reverse);
    var left = t.memory.Endpoint.init(&ba, &ab, .{ .write_blocks = 1 });
    var right = t.memory.Endpoint.init(&ab, &ba, .{ .read_blocks = 1 });
    var a = left.adapter();
    var b = right.adapter();
    var src = [_]u8{ 'a', 'b', 'c', 'd' };
    var out = [_]u8{0xcc} ** 4;
    try testing.expect(a.supports_shutdown_write());
    try testing.expectEqual(.would_block, std.meta.activeTag(a.write(&src)));
    try testing.expectEqual(@as(usize, 3), a.write(&src).progress);
    @memset(src[0..3], 0);
    try testing.expectEqual(.would_block, std.meta.activeTag(a.write(src[3..])));
    try testing.expectEqual(.would_block, std.meta.activeTag(b.read(&out)));
    try testing.expectEqual(@as(usize, 2), b.read(out[0..2]).progress);
    try testing.expectEqualStrings("ab", out[0..2]);
    try testing.expectEqual(@as(u8, 0xcc), out[2]);
    try testing.expectEqual(@as(usize, 1), a.write(src[3..]).progress);
    try testing.expectEqual(.success, std.meta.activeTag(a.shutdown_write()));
    try testing.expectEqual(.success, std.meta.activeTag(a.shutdown_write()));
    try testing.expectEqual(error.WriteShutdown, a.write("e").failed);
    try testing.expectEqual(@as(usize, 1), b.read(out[2..]).progress);
    try testing.expectEqual(@as(usize, 1), b.read(out[3..]).progress);
    try testing.expectEqualStrings("abcd", &out);
    try testing.expectEqual(.end_of_stream, std.meta.activeTag(b.read(&out)));
    try testing.expectEqual(.end_of_stream, std.meta.activeTag(b.read(&.{})));
    try testing.expect(b.state().read_ended);
    try testing.expect(!b.state().write_shutdown);
    try testing.expectEqual(@as(usize, 1), b.write("z").progress);
    try testing.expectEqual(@as(usize, 1), a.read(&out).progress);
    try testing.expectEqualStrings("z", out[0..1]);
    try testing.expectEqual(.success, std.meta.activeTag(b.shutdown_write()));
    try testing.expectEqual(.end_of_stream, std.meta.activeTag(a.read(&out)));
    try testing.expect(a.state().read_ended and a.state().write_shutdown);
    a.close();
    try testing.expect(!a.supports_shutdown_write());
    b.close();
}

test "read cursor guards unconsumed bytes and writes resume at the exact offset" {
    var ab_buf: [3]u8 = undefined;
    var ab = t.memory.Pipe.init(&ab_buf);
    var ba = t.memory.Pipe.init(&.{});
    var left = t.memory.Endpoint.init(&ba, &ab, .{});
    var right = t.memory.Endpoint.init(&ab, &ba, .{});
    var a = left.adapter();
    var b = right.adapter();
    var write = t.WriteCursor.init("abcdef");
    var read_buf: [3]u8 = undefined;
    var read = t.ReadCursor.init(&read_buf);

    try testing.expectEqual(@as(usize, 3), write.step(&a).progress);
    try testing.expectEqual(.would_block, std.meta.activeTag(write.step(&a)));
    try testing.expectEqualStrings("def", write.remaining());
    try testing.expectEqual(@as(usize, 3), (try read.fill(&b)).progress);
    try read.consume(1);
    try testing.expectError(error.UnconsumedBytes, read.fill(&b));
    try testing.expectError(error.InvalidConsumption, read.consume(3));
    try testing.expectEqualStrings("bc", read.remaining());
    try testing.expectEqual(@as(usize, 3), write.step(&a).progress);
    try testing.expect(write.complete());
    try testing.expectEqual(@as(usize, 0), write.step(&a).progress);
    try read.consume(2);
    try testing.expectEqual(@as(usize, 3), (try read.fill(&b)).progress);
    try testing.expectEqualStrings("def", read.remaining());
    a.close();
    b.close();
}

fn handoff(egress: *z.egress.Egress, adapter: *t.Adapter, bytes: []const u8) !void {
    var cursor = t.WriteCursor.init(bytes);
    while (!cursor.complete()) {
        if (cursor.step(adapter) != .progress) return error.UnexpectedWrite;
    }
    try egress.settle_handoff();
}

test "coalesced transport frames retain the unread suffix during ingress backpressure" {
    var tx_store: z.session.Storage = .{};
    var tx_slots: [2]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_store, &tx_slots, 1);
    const keys = [_]z.session.StreamHandle{ try tx.admit_stream(1), try tx.admit_stream(2) };
    var rx_store: z.session.Storage = .{};
    var rx_slots: [2]z.session.Slot = undefined;
    const rx = try z.session.Session.init(&rx_store, &rx_slots, 1);
    _ = try rx.admit_stream(1);
    _ = try rx.admit_stream(2);
    var ab_buf: [128]u8 = undefined;
    var ab = t.memory.Pipe.init(&ab_buf);
    var ba = t.memory.Pipe.init(&.{});
    var left = t.memory.Endpoint.init(&ba, &ab, .{});
    var right = t.memory.Endpoint.init(&ab, &ba, .{});
    var a = left.adapter();
    var b = right.adapter();
    var outbound: z.egress.Storage = .{};
    var wire: [32]u8 = undefined;
    const egress = z.egress.Egress.init(&outbound, tx, &wire);
    const payloads = [_][]const u8{ "one", "", "two" };
    const ids = [_]usize{ 0, 1, 0 };
    const sequences = [_]u64{ 0, 0, 1 };
    for (ids, sequences, payloads) |index, seq, payload| {
        try egress.prepare(keys[index], kind, 0, payload);
        const committed = try egress.commit_prepared();
        try testing.expectEqual(seq, committed.sequence);
        try handoff(egress, &a, committed.bytes);
    }
    try testing.expectEqual(.success, std.meta.activeTag(a.shutdown_write()));

    var input: [128]u8 = undefined;
    var read = t.ReadCursor.init(&input);
    try testing.expectEqual(@as(usize, 3 * z.frame.header_len + 6), (try read.fill(&b)).progress);
    var inbound: z.ingress.Storage = .{};
    var payload_buf: [3]u8 = undefined;
    const ingress = z.ingress.Ingress.init(&inbound, rx, &payload_buf);
    for (ids, sequences, payloads, 0..) |id, seq, payload, i| {
        const fed = ingress.feed(read.remaining());
        try testing.expectEqual(.pending, std.meta.activeTag(fed.event));
        try testing.expectEqual(z.frame.header_len + payload.len, fed.consumed);
        try read.consume(fed.consumed);
        try testing.expectEqual(@as(usize, 0), ingress.feed(read.remaining()).consumed);
        const accepted = try ingress.accept_pending();
        try testing.expectEqual(@as(u32, @intCast(id + 1)), accepted.header.stream_id);
        try testing.expectEqual(seq, accepted.header.sequence);
        if (i < 2) try testing.expectError(error.UnconsumedBytes, read.fill(&b));
        try testing.expectEqual(@as(usize, 0), ingress.feed(read.remaining()).consumed);
        try testing.expectEqualSlices(u8, payload, accepted.payload);
        try ingress.settle();
        try testing.expectError(error.NoAcceptedFrame, ingress.settle());
    }
    try testing.expectEqual(@as(usize, 0), read.remaining().len);
    try testing.expectEqual(.end_of_stream, std.meta.activeTag(try read.fill(&b)));
    try ingress.finish();
    a.close();
    b.close();
}

test "maximum frame survives partial reads, partial writes and a one-byte schedule" {
    var tx_store: z.session.Storage = .{};
    var tx_slots: [1]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_store, &tx_slots, 1);
    const key = try tx.admit_stream(1);
    var rx_store: z.session.Storage = .{};
    var rx_slots: [1]z.session.Slot = undefined;
    const rx = try z.session.Session.init(&rx_store, &rx_slots, 1);
    _ = try rx.admit_stream(1);
    var ab_buf: [7]u8 = undefined;
    var ab = t.memory.Pipe.init(&ab_buf);
    var ba = t.memory.Pipe.init(&.{});
    var left = t.memory.Endpoint.init(&ba, &ab, .{ .max_write = 1, .write_blocks = 1 });
    var right = t.memory.Endpoint.init(&ab, &ba, .{ .max_read = 1, .read_blocks = 1 });
    var a = left.adapter();
    var b = right.adapter();
    var outbound: z.egress.Storage = .{};
    var wire: [z.frame.header_len + z.frame.max_payload_len]u8 = undefined;
    const egress = z.egress.Egress.init(&outbound, tx, &wire);
    var inbound: z.ingress.Storage = .{};
    var workspace: [z.frame.max_payload_len]u8 = undefined;
    const ingress = z.ingress.Ingress.init(&inbound, rx, &workspace);
    var payload: [z.frame.max_payload_len]u8 = undefined;
    var prng = std.Random.DefaultPrng.init(0x1301);
    prng.random().bytes(&payload);
    try egress.prepare(key, kind, 0, &payload);
    const committed = try egress.commit_prepared();
    var write = t.WriteCursor.init(committed.bytes);
    var input: [5]u8 = undefined;
    var read = t.ReadCursor.init(&input);
    var total: usize = 0;
    try testing.expectEqual(.would_block, std.meta.activeTag(write.step(&a)));
    try testing.expectEqual(.would_block, std.meta.activeTag(try read.fill(&b)));
    while (total < wire.len) {
        if (!write.complete()) {
            const result = write.step(&a);
            try testing.expectEqual(@as(usize, 1), result.progress);
            try testing.expectError(error.FrameCommitted, egress.commit_prepared());
        }
        try testing.expectEqual(@as(usize, 1), (try read.fill(&b)).progress);
        const result = ingress.feed(read.remaining());
        try read.consume(result.consumed);
        total += result.consumed;
        try testing.expectEqual(if (total == wire.len) @as(std.meta.Tag(@FieldType(z.ingress.Result, "event")), .pending) else .incomplete, std.meta.activeTag(result.event));
    }
    try testing.expect(write.complete());
    try testing.expectEqualSlices(u8, &payload, (try z.codec.decode(committed.bytes)).payload);
    const accepted = try ingress.accept_pending();
    try testing.expectEqual(@as(u64, 0), accepted.header.sequence);
    try testing.expectEqualSlices(u8, &payload, accepted.payload);
    try ingress.settle();
    try egress.settle_handoff();
    try testing.expectError(error.NoCommittedFrame, egress.settle_handoff());
    try testing.expectEqual(.success, std.meta.activeTag(a.shutdown_write()));
    try testing.expectEqual(.end_of_stream, std.meta.activeTag(try read.fill(&b)));
    try ingress.finish();
    a.close();
    b.close();
}

test "shutdown and close preserve a partial committed obligation and expose truncated EOF" {
    for ([_]bool{ false, true }) |closing| {
        var tx_store: z.session.Storage = .{};
        var tx_slots: [1]z.session.Slot = undefined;
        const tx = try z.session.Session.init(&tx_store, &tx_slots, 1);
        const key = try tx.admit_stream(1);
        var rx_store: z.session.Storage = .{};
        var rx_slots: [1]z.session.Slot = undefined;
        const rx = try z.session.Session.init(&rx_store, &rx_slots, 1);
        _ = try rx.admit_stream(1);
        var ab_buf: [32]u8 = undefined;
        var ab = t.memory.Pipe.init(&ab_buf);
        var ba = t.memory.Pipe.init(&.{});
        var left = t.memory.Endpoint.init(&ba, &ab, .{ .max_write = z.frame.header_len + 1 });
        var right = t.memory.Endpoint.init(&ab, &ba, .{});
        var a = left.adapter();
        var b = right.adapter();
        var outbound: z.egress.Storage = .{};
        var wire: [32]u8 = undefined;
        const egress = z.egress.Egress.init(&outbound, tx, &wire);
        try egress.prepare(key, kind, 0, "more");
        const committed = try egress.commit_prepared();
        var cursor = t.WriteCursor.init(committed.bytes);
        const prefix = cursor.step(&a).progress;
        if (closing) a.close() else try testing.expectEqual(.success, std.meta.activeTag(a.shutdown_write()));
        try testing.expectEqual(if (closing) error.AdapterClosed else error.WriteShutdown, cursor.step(&a).failed);
        try testing.expectEqual(prefix, cursor.offset);
        try testing.expect(!cursor.complete());
        try testing.expectEqual(.committed, egress.state());
        try testing.expectEqual(.open, tx.state());
        var input: [32]u8 = undefined;
        var read = t.ReadCursor.init(&input);
        try testing.expectEqual(prefix, (try read.fill(&b)).progress);
        var inbound: z.ingress.Storage = .{};
        var workspace: [4]u8 = undefined;
        const ingress = z.ingress.Ingress.init(&inbound, rx, &workspace);
        try read.consume(ingress.feed(read.remaining()).consumed);
        try testing.expectEqual(.end_of_stream, std.meta.activeTag(try read.fill(&b)));
        try testing.expectError(error.TruncatedPayload, ingress.finish());
        try egress.fail_committed();
        try testing.expectEqual(.failed, tx.state());
        try testing.expectEqual(.failed, egress.state());
        try testing.expectError(error.NoCommittedFrame, egress.settle_handoff());
        a.close();
        b.close();
    }
}

test "byte-budget faults preserve progress and require explicit protocol failure" {
    for ([_]bool{ false, true }) |fault_on_read| {
        var backing: z.session.Storage = .{};
        var slots: [1]z.session.Slot = undefined;
        const tx = try z.session.Session.init(&backing, &slots, 1);
        const key = try tx.admit_stream(1);
        var ab_buf: [64]u8 = undefined;
        var ab = t.memory.Pipe.init(&ab_buf);
        var ba = t.memory.Pipe.init(&.{});
        var left = t.memory.Endpoint.init(&ba, &ab, .{ .fail_write_after = if (fault_on_read) null else 6 });
        var right = t.memory.Endpoint.init(&ab, &ba, .{ .fail_read_after = if (fault_on_read) 3 else null });
        var a = left.adapter();
        var b = right.adapter();
        var outbound: z.egress.Storage = .{};
        var wire: [32]u8 = undefined;
        const egress = z.egress.Egress.init(&outbound, tx, &wire);
        try egress.prepare(key, kind, 0, "data");
        const committed = try egress.commit_prepared();
        var cursor = t.WriteCursor.init(committed.bytes);
        var input: [16]u8 = undefined;
        if (fault_on_read) {
            // Limit the first host write so an obligation remains when the link fails.
            left.config.max_write = 8;
            try testing.expectEqual(@as(usize, 8), cursor.step(&a).progress);
            try testing.expectEqual(@as(usize, 3), b.read(&input).progress);
            try testing.expectEqual(error.InjectedFailure, b.read(&input).failed);
        } else {
            try testing.expectEqual(@as(usize, 6), cursor.step(&a).progress);
        }
        const offset = cursor.offset;
        try testing.expectEqual(error.InjectedFailure, cursor.step(&a).failed);
        try testing.expectEqual(error.InjectedFailure, cursor.step(&b).failed);
        try testing.expectEqual(offset, cursor.offset);
        try testing.expectEqual(.committed, egress.state());
        try testing.expectEqualStrings("data", (try z.codec.decode(committed.bytes)).payload);
        try egress.fail_committed();
        try testing.expectEqual(.failed, tx.state());
        a.close();
        b.close();
    }
}
