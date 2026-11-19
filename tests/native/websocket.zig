const std = @import("std");
const z = @import("zicomm");
const ws = @import("engine");
const fixture = @import("websocket_fixture.zig");
const testing = std.testing;

test "trusted local WS carries interleaved frames over fragmented messages in both directions" {
    try exchange(false);
}

test "verified TLS 1.3 WSS carries interleaved frames over fragmented messages in both directions" {
    try exchange(true);
}

fn exchange(comptime secure: bool) !void {
    var f: fixture.Fixture(secure, true) = undefined;
    try f.init();
    defer f.close();
    const expected: z.transport.PeerSecurity = if (secure) .authenticated_integrity else .unverified;
    try testing.expectEqual(expected, f.client.security());
    try testing.expectEqual(expected, f.server.security());
    try testing.expect(f.send.shutdown_write() == .unsupported);
    try one_direction(&f, &f.send, &f.recv, f.client, f.server);
    try one_direction(&f, &f.recv, &f.send, f.server, f.client);
    try f.client.begin_close();
    for (0..5000) |_| {
        try f.step();
        var out: [1]u8 = undefined;
        const local = f.send.read(&out);
        if (local == .failed and f.recv.read(&out) == .end_of_stream) {
            try testing.expectEqual(error.WebSocketLocalClose, local.failed);
            return;
        }
    }
    return error.WebSocketCloseStalled;
}

fn one_direction(f: anytype, writer: *z.transport.Adapter, reader: *z.transport.Adapter, sender: *ws.Connection, receiver: *ws.Connection) !void {
    var ts: z.session.Storage = .{};
    var rs: z.session.Storage = .{};
    var tx_slots: [2]z.session.Slot = undefined;
    var rx_slots: [2]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&ts, &tx_slots, 1);
    const rx = try z.session.Session.init(&rs, &rx_slots, 1);
    const keys = [_]z.session.StreamHandle{ try tx.admit_stream(1), try tx.admit_stream(2) };
    _ = try rx.admit_stream(1);
    _ = try rx.admit_stream(2);
    var es: z.egress.Storage = .{};
    var ins: z.ingress.Storage = .{};
    var wire: [z.frame.header_len + z.frame.max_payload_len]u8 = undefined;
    var backed: [z.frame.max_payload_len]u8 = undefined;
    const egress = z.egress.Egress.init(&es, tx, &wire);
    const ingress = z.ingress.Ingress.init(&ins, rx, &backed);
    const small = [_]u8{0x17} ** 64;
    const big = [_]u8{0xff} ** z.frame.max_payload_len;

    var input: [997]u8 = undefined;
    var read = z.transport.ReadCursor.init(&input);
    for ([_][]const u8{ "", &small, &big, "tail" }, 0..) |payload, i| {
        try egress.prepare(keys[i % 2], @intFromEnum(z.protocol.Kind.data), 0, payload);
        const view = try egress.commit_prepared();
        var write = z.transport.WriteCursor.init(view.bytes);
        try testing.expect(write.step(writer) == .would_block);
        try testing.expectEqual(@as(usize, 0), write.offset);
        var ping_queued = false;
        var accepted = false;
        for (0..5000) |_| {
            try f.step();
            if (!write.complete()) {
                const result = write.step(writer);
                if (result == .failed) return result.failed;
            }
            if (!accepted) {
                if (read.remaining().len == 0) {
                    const result = try read.fill(reader);
                    if (result == .failed) return result.failed;
                }
                if (read.remaining().len != 0) {
                    const fed = ingress.feed(read.remaining());
                    try read.consume(fed.consumed);
                    switch (fed.event) {
                        .incomplete => {
                            if (i == 1 and !ping_queued) {
                                try sender.ping();
                                ping_queued = true;
                            }
                            try receiver.credit(fed.consumed);
                        },
                        .pending => {
                            try testing.expectEqual(@as(usize, 0), ingress.feed(read.remaining()).consumed);
                            const frame = try ingress.accept_pending();
                            try testing.expectEqual(i / 2, frame.header.sequence);
                            try testing.expectEqual(@as(u32, @intCast(i % 2 + 1)), frame.header.stream_id);
                            try testing.expectEqualSlices(u8, payload, frame.payload);
                            try ingress.settle();
                            try receiver.credit(fed.consumed);
                            accepted = true;
                        },
                        else => return error.ExpectedFrame,
                    }
                }
            }
            if (accepted and write.complete() and (i != 1 or sender.pong_received())) break;
        }
        try testing.expect(accepted and write.complete());
        if (i == 1) try testing.expect(sender.pong_received());
        try egress.settle_handoff();
    }
}

test "server rejects wrong path, wrong subprotocol, and plain traffic on a WSS listener" {
    var f: fixture.Fixture(false, false) = undefined;
    try testing.expectError(error.WebSocketConnect, f.open(.{}, .{ .path = "/denied" }, ws.subprotocol));
    try testing.expectError(error.WebSocketConnect, f.open(.{}, .{}, "unknown"));
    try testing.expectError(error.WebSocketConnect, f.open(.{}, .{}, ""));
    try testing.expectError(error.WebSocketConnect, f.open(.{ .tls = fixture.tls(true) }, .{}, ws.subprotocol));
}

test "WSS rejects invalid chain, wrong identities, and missing client certificate" {
    var f: fixture.Fixture(true, false) = undefined;
    const dir = @import("tls_fixtures").cert_dir;
    const server: ws.Config = .{ .tls = fixture.tls(true) };
    var client = fixture.tls(false);
    client.trust_file = dir ++ "/foreign.pem";
    try testing.expectError(error.WebSocketConnect, f.open(server, .{ .tls = client }, ws.subprotocol));
    client = fixture.tls(false);
    client.peer_dns_name = "wrong.test";
    try testing.expectError(error.WebSocketConnect, f.open(server, .{ .tls = client }, ws.subprotocol));
    client = fixture.tls(false);
    var wrong_server = fixture.tls(true);
    wrong_server.peer_dns_name = "wrong.test";
    try testing.expectError(error.WebSocketConnect, f.open(.{ .tls = wrong_server }, .{ .tls = client }, ws.subprotocol));
    client.certificate_file = null;
    client.key_file = null;
    try testing.expectError(error.WebSocketConnect, f.open(server, .{ .tls = client }, ws.subprotocol));
}

test "coalesced frames retain their suffix while receive is paused and resume after settlement" {
    var f: fixture.Fixture(false, false) = undefined;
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
    const size = z.frame.header_len + 1;
    var bytes: [size * 2]u8 = undefined;
    var first: z.egress.Storage = .{};
    var second: z.egress.Storage = .{};
    const a = z.egress.Egress.init(&first, tx, bytes[0..size]);
    const b = z.egress.Egress.init(&second, tx, bytes[size..]);
    for ([_]*z.egress.Egress{ a, b }, [_][]const u8{ "a", "b" }) |egress, payload| {
        try egress.prepare(key, @intFromEnum(z.protocol.Kind.data), 0, payload);
        _ = try egress.commit_prepared();
    }
    try write_all(&f, &bytes);
    try a.settle_handoff();
    try b.settle_handoff();
    var scratch: [bytes.len]u8 = undefined;
    var cursor = z.transport.ReadCursor.init(&scratch);
    for (0..5000) |_| {
        try f.step();
        const result = try cursor.fill(&f.recv);
        if (result == .failed) return result.failed;
        if (result == .progress) break;
    }
    try testing.expectEqual(bytes.len, cursor.remaining().len);

    var ins: z.ingress.Storage = .{};
    var payload_buf: [1]u8 = undefined;
    const ingress = z.ingress.Ingress.init(&ins, rx, &payload_buf);
    try write_all(&f, "later");
    var extra: [5]u8 = undefined;
    for ([_][]const u8{ "a", "b" }, 0..) |payload, seq| {
        const fed = ingress.feed(cursor.remaining());
        try testing.expectEqual(.pending, fed.event);
        try testing.expectEqual(size, fed.consumed);
        try cursor.consume(fed.consumed);
        const v = try ingress.accept_pending();
        try testing.expectError(error.WebSocketReadPending, f.server.begin_close());
        for (0..5) |_| {
            try f.step();
            try testing.expect(f.recv.read(&extra) == .would_block);
            try testing.expectEqual(@as(usize, 0), ingress.feed(cursor.remaining()).consumed);
            try testing.expectEqualSlices(u8, payload, v.payload);
        }
        try testing.expectEqual(seq, v.header.sequence);
        try ingress.settle();
        try f.server.credit(fed.consumed);
    }
    try testing.expectEqual(@as(usize, 0), cursor.remaining().len);
    try testing.expectError(error.WebSocketCredit, f.server.credit(1));
    for (0..5000) |_| {
        try f.step();
        const got = f.recv.read(&extra);
        if (got == .failed) return got.failed;
        if (got == .progress) {
            try testing.expectEqualSlices(u8, "later", extra[0..got.progress]);
            try f.server.credit(got.progress);
            return;
        }
    }
    return error.WebSocketResumeStalled;
}

fn write_all(f: anytype, bytes: []const u8) !void {
    var cursor = z.transport.WriteCursor.init(bytes);
    for (0..5000) |_| {
        const result = cursor.step(&f.send);
        if (result == .failed) return result.failed;
        if (cursor.complete()) return;
        try f.step();
    }
    return error.WebSocketWriteStalled;
}

test "abrupt peer destruction fences partially sent committed bytes on WS and WSS" {
    try transport_failure(false);
    try transport_failure(true);
}

fn transport_failure(comptime secure: bool) !void {
    var f: fixture.Fixture(secure, true) = undefined;
    try f.init();
    defer f.close();
    var ts: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&ts, &slots, 1);
    const key = try tx.admit_stream(1);
    var es: z.egress.Storage = .{};
    var bytes: [z.frame.header_len + ws.capacity]u8 = undefined;
    const egress = z.egress.Egress.init(&es, tx, &bytes);
    const payload = [_]u8{0xaa} ** ws.capacity;
    try egress.prepare(key, @intFromEnum(z.protocol.Kind.data), 0, &payload);
    const view = try egress.commit_prepared();
    var writer = z.transport.WriteCursor.init(view.bytes);
    try testing.expect(writer.step(&f.send) == .would_block);
    try testing.expectError(error.WebSocketWritePending, f.client.begin_close());
    var peer_received = false;
    var out: [ws.capacity]u8 = undefined;
    for (0..5000) |_| {
        try f.step();
        const got = f.recv.read(&out);
        if (got == .failed) return got.failed;
        if (got == .progress) {
            try testing.expect(got.progress < view.bytes.len);
            peer_received = true;
            break;
        }
    }
    try testing.expect(peer_received);
    f.recv.close();
    f.recv.close();
    for (0..5000) |_| {
        f.client.step() catch |err| {
            try testing.expect(writer.step(&f.send) == .failed);
            try testing.expectEqual(@as(usize, 0), writer.offset);
            try testing.expectEqual(@as(u64, 0), view.sequence);
            try testing.expectEqualSlices(u8, &payload, view.bytes[z.frame.header_len..]);
            try testing.expectEqual(.committed, egress.state());
            try egress.fail_committed();
            try testing.expectError(error.NoCommittedFrame, egress.fail_committed());
            try testing.expectEqual(.failed, tx.state());
            try testing.expect(err == error.WebSocketDisconnected or err == error.WebSocketWrite);
            return;
        };
    }
    return error.WebSocketFailureStalled;
}

test "malformed HTTP upgrade cannot bind the byte adapter" {
    const c = @import("common.zig").c;
    var storage: ws.Storage = .{};
    const listener = try ws.Connection.listen(&storage, .{}, 0);
    defer listener.deinit() catch unreachable;
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM, 0);
    if (fd < 0) return error.TestSocket;
    defer _ = c.close(fd);
    var addr = std.mem.zeroes(c.struct_sockaddr_in);
    addr.sin_family = c.AF_INET;
    addr.sin_port = std.mem.nativeToBig(u16, try listener.port());
    addr.sin_addr.s_addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (c.connect(fd, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0) return error.TestConnect;
    const invalid = "GET /zicomm HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Protocol: zicomm.v1\r\n\r\n";
    if (c.send(fd, invalid, invalid.len, 0) != invalid.len) return error.TestSend;
    for (0..5000) |_| {
        try listener.step();
        try testing.expectError(error.WebSocketNotReady, listener.adapter());
        var poll: c.struct_pollfd = .{ .fd = fd, .events = c.POLLIN, .revents = 0 };
        if (c.poll(&poll, 1, 0) > 0) {
            var byte: u8 = undefined;
            const got = c.recv(fd, &byte, 1, 0);
            if (got == 0) return;
            return error.UnexpectedUpgradeReply;
        }
    }
    return error.UpgradeRejectionStalled;
}
