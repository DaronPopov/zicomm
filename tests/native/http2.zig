const std = @import("std");
const z = @import("zicomm");
const h2 = @import("engine");
const F = @import("http2_fixture.zig").Fixture;
const testing = std.testing;

test "authenticated CONNECT transfers interleaved full frames with held receive credit" {
    var f: F = undefined;
    try f.init();
    defer f.close();
    var tx_storage: z.session.Storage = .{};
    var rx_storage: z.session.Storage = .{};
    var tx_slots: [2]z.session.Slot = undefined;
    var rx_slots: [2]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_storage, &tx_slots, 1);
    const rx = try z.session.Session.init(&rx_storage, &rx_slots, 1);
    const keys = [_]z.session.StreamHandle{ try tx.admit_stream(1), try tx.admit_stream(2) };
    _ = try rx.admit_stream(1);
    _ = try rx.admit_stream(2);
    var es: z.egress.Storage = .{};
    var rs: z.ingress.Storage = .{};
    var wire: [z.frame.header_len + z.frame.max_payload_len]u8 = undefined;
    var output: [z.frame.max_payload_len]u8 = undefined;
    const e = z.egress.Egress.init(&es, tx, &wire);
    const r = z.ingress.Ingress.init(&rs, rx, &output);
    const large = [_]u8{0xc3} ** z.frame.max_payload_len;
    const small = [_]u8{0x53} ** 64;
    var input: [997]u8 = undefined;
    var read = z.transport.ReadCursor.init(&input);
    for ([_][]const u8{ "", &small, &large, "tail" }, 0..) |payload, i| {
        try e.prepare(keys[i % 2], @intFromEnum(z.protocol.Kind.data), 0, payload);
        const committed = try e.commit_prepared();
        var write = z.transport.WriteCursor.init(committed.bytes);
        var held: usize = 0;
        var delivered = false;
        for (0..4000) |_| {
            if (!write.complete()) {
                const outcome = write.step(&f.send);
                if (outcome == .failed) return outcome.failed;
            }
            try f.step();
            if (read.remaining().len == 0) {
                const result = try read.fill(&f.receive);
                if (result == .failed) return result.failed;
            }
            if (read.remaining().len == 0) continue;
            const got = r.feed(read.remaining());
            try read.consume(got.consumed);
            held += got.consumed;
            if (got.event == .pending) {
                try testing.expectEqual(committed.bytes.len, held);
                try testing.expectEqual(@as(usize, 0), r.feed(read.remaining()).consumed);
                const accepted = try r.accept_pending();
                try testing.expectEqual(@as(u32, @intCast(i % 2 + 1)), accepted.header.stream_id);
                try testing.expectEqual(i / 2, accepted.header.sequence);
                try testing.expectEqualSlices(u8, payload, accepted.payload);
                try r.settle();
                try f.b.credit(held);
                delivered = true;
                break;
            }
            try testing.expect(got.event == .incomplete);
        }
        try testing.expect(delivered and write.complete());
        try e.settle_handoff();
    }
    for (0..1000) |_| {
        const stopped = f.send.shutdown_write();
        if (stopped == .failed) return stopped.failed;
        try f.step();
        const got = f.receive.read(&input);
        if (got == .failed) return got.failed;
        if (got == .end_of_stream and stopped == .success) {
            try r.finish();
            try testing.expectEqual(@as(usize, 1), f.receive.write("r").progress);
            for (0..1000) |_| {
                try f.step();
                const back = f.send.read(&input);
                if (back == .failed) return back.failed;
                if (back == .progress) {
                    try testing.expectEqualSlices(u8, "r", input[0..back.progress]);
                    try f.a.credit(back.progress);
                    return;
                }
            }
        }
    }
    return error.ShutdownStalled;
}

test "CONNECT requires h2 ALPN and an admitted authority" {
    var f: F = undefined;
    try testing.expectError(error.TlsAlpn, f.connect(.{ .client_h2 = false }));
    try testing.expectError(error.PeerVerificationFailed, f.connect(.{ .server_identity = "wrong.test" }));
    try testing.expectError(error.H2EndpointRejected, f.connect(.{ .client_endpoint = "denied.test:443" }));
}

test "withheld HTTP/2 credit stalls the sender until the host retires bytes" {
    var f: F = undefined;
    try f.init();
    defer f.close();
    const piece = [_]u8{0x42} ** h2.send_capacity;
    var input: [4096]u8 = undefined;
    var read: usize = 0;
    var offered: usize = 0;
    for (0..2000) |_| {
        if (offered < h2.receive_window + piece.len) {
            const result = f.send.write(&piece);
            if (result == .failed) return result.failed;
            if (result == .progress) offered += result.progress;
        }
        try f.step();
        const result = f.receive.read(&input);
        if (result == .failed) return result.failed;
        if (result == .progress) {
            read += result.progress;
            try testing.expect(std.mem.allEqual(u8, input[0..result.progress], 0x42));
        }
        if (read == h2.receive_window and offered == h2.receive_window + piece.len) break;
    }
    try testing.expectEqual(@as(usize, h2.receive_window), read);
    try testing.expectEqual(@as(usize, h2.receive_window + piece.len), offered);
    try testing.expectError(error.H2InvalidCredit, f.b.credit(read + 1));
    for (0..20) |_| {
        try f.step();
        try testing.expect(f.receive.read(&input) == .would_block);
        try testing.expect(f.send.write(&piece) == .would_block);
    }
    try f.b.credit(read);
    for (0..1000) |_| {
        try f.step();
        const result = f.receive.read(&input);
        if (result == .failed) return result.failed;
        if (result == .progress) return;
    }
    return error.WindowStalled;
}

test "stream reset fences a committed frame and explicit failure retires the obligation" {
    var f: F = undefined;
    try f.init();
    defer f.close();
    var tx_storage: z.session.Storage = .{};
    var tx_slots: [1]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_storage, &tx_slots, 1);
    const key = try tx.admit_stream(1);
    var es: z.egress.Storage = .{};
    var wire: [z.frame.header_len + 3]u8 = undefined;
    const e = z.egress.Egress.init(&es, tx, &wire);
    try e.prepare(key, @intFromEnum(z.protocol.Kind.data), 0, "abc");
    const view = try e.commit_prepared();
    var cursor = z.transport.WriteCursor.init(view.bytes);
    try f.b.abort();
    for (0..1000) |_| {
        _ = f.b.step() catch |err| if (err != error.H2StreamReset) return err else false;
        _ = f.a.step() catch |err| {
            try testing.expectEqual(error.H2StreamReset, err);
            try testing.expectEqual(error.H2StreamReset, cursor.step(&f.send).failed);
            try testing.expectEqual(.committed, e.state());
            try testing.expectEqual(@as(usize, 0), cursor.offset);
            try e.fail_committed();
            try testing.expectEqual(.failed, tx.state());
            return;
        };
    }
    return error.ResetStalled;
}

test "TCP closure before HTTP/2 END_STREAM is a terminal failure" {
    const c = @import("common.zig").c;
    var f: F = undefined;
    try f.init();
    defer f.close();
    try testing.expectEqual(@as(c_int, 0), c.shutdown(f.pair.server, c.SHUT_RDWR));
    for (0..1000) |_| {
        _ = f.a.step() catch |err| {
            try testing.expectEqual(error.TlsTruncated, err);
            var byte: [1]u8 = undefined;
            try testing.expectEqual(err, f.send.read(&byte).failed);
            try testing.expectEqual(err, f.send.write("x").failed);
            return;
        };
    }
    return error.ConnectionClosureStalled;
}

test "one HTTP/2 write carries two Zicomm frames without losing the ingress suffix" {
    var f: F = undefined;
    try f.init();
    defer f.close();
    var tx_storage: z.session.Storage = .{};
    var rx_storage: z.session.Storage = .{};
    var tx_slots: [1]z.session.Slot = undefined;
    var rx_slots: [1]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_storage, &tx_slots, 1);
    const rx = try z.session.Session.init(&rx_storage, &rx_slots, 1);
    const key = try tx.admit_stream(1);
    _ = try rx.admit_stream(1);
    var first_storage: z.egress.Storage = .{};
    var second_storage: z.egress.Storage = .{};
    const size = z.frame.header_len + 1;
    var bytes: [size * 2]u8 = undefined;
    const first = z.egress.Egress.init(&first_storage, tx, bytes[0..size]);
    const second = z.egress.Egress.init(&second_storage, tx, bytes[size..]);
    for ([_]*z.egress.Egress{ first, second }, [_][]const u8{ "a", "b" }) |out, payload| {
        try out.prepare(key, @intFromEnum(z.protocol.Kind.data), 0, payload);
        _ = try out.commit_prepared();
    }
    try testing.expectEqual(bytes.len, f.send.write(&bytes).progress);
    try first.settle_handoff();
    try second.settle_handoff();

    var rs: z.ingress.Storage = .{};
    var output: [1]u8 = undefined;
    const r = z.ingress.Ingress.init(&rs, rx, &output);
    var input: [bytes.len]u8 = undefined;
    var read = z.transport.ReadCursor.init(&input);
    for (0..1000) |_| {
        try f.step();
        const outcome = try read.fill(&f.receive);
        if (outcome == .failed) return outcome.failed;
        if (outcome != .progress) continue;
        try testing.expectEqual(bytes.len, outcome.progress);
        for ([_][]const u8{ "a", "b" }, 0..) |payload, seq| {
            const got = r.feed(read.remaining());
            try testing.expectEqual(.pending, got.event);
            try testing.expectEqual(size, got.consumed);
            try read.consume(got.consumed);
            try testing.expectEqual(@as(usize, 0), r.feed(read.remaining()).consumed);
            const view = try r.accept_pending();
            try testing.expectEqual(seq, view.header.sequence);
            try testing.expectEqualSlices(u8, payload, view.payload);
            try r.settle();
            try f.b.credit(got.consumed);
        }
        try testing.expectEqual(@as(usize, 0), read.remaining().len);
        return;
    }
    return error.CoalescedWriteStalled;
}
