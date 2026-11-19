const std = @import("std");
const z = @import("zicomm");
const tls = @import("engine");
const common = @import("common.zig");
const c = common.c;
const cert_dir = @import("tls_fixtures").cert_dir;
const testing = std.testing;

const fixture = @import("tls_fixture.zig");
const config = fixture.config;
const handshake = fixture.handshake;
const Driver = fixture.Driver;

fn authenticated_exchange() !void {
    const pair = try common.tcp();
    try common.small_send_buffer(pair.client);
    var left_storage: tls.Storage = .{};
    var right_storage: tls.Storage = .{};
    const left = try tls.Connection.adopt(&left_storage, pair.client, config(.client));
    const right = try tls.Connection.adopt(&right_storage, pair.server, config(.server));
    try testing.expectEqual(.handshaking, left.security());
    try testing.expectError(error.TlsNotAuthenticated, left.adapter());
    try testing.expectError(error.TlsNotAuthenticated, right.adapter());
    try handshake(left, right);
    try testing.expectEqual(.authenticated_integrity, left.security());
    try testing.expectEqual(.authenticated_integrity, right.security());
    var sender = try left.adapter();
    defer sender.close();
    var receiver = try right.adapter();
    defer receiver.close();
    try testing.expectError(error.AlreadyBound, left.adapter());
    var driver: Driver = .{ .left = left, .right = right };
    try common.exchange(&sender, &receiver, .{ .context = &driver, .step = Driver.drive }, pair.client, pair.server);
    try testing.expect(sender.state().write_shutdown);
    try testing.expect(receiver.state().read_ended);
}

test "mutually authenticated TLS 1.3 carries full Zicomm frames and clean shutdown" {
    try authenticated_exchange();
}

fn worker(result: *anyerror!void) void {
    result.* = authenticated_exchange();
}

test "independent TLS contexts progress on joined workers" {
    var a: anyerror!void = undefined;
    var b: anyerror!void = undefined;
    {
        const first = try std.Thread.spawn(.{}, worker, .{&a});
        defer first.join();
        const second = try std.Thread.spawn(.{}, worker, .{&b});
        defer second.join();
    }
    try a;
    try b;
}

test "TLS rejects hostname mismatch and certificates from the wrong CA" {
    for (0..4) |case| {
        var client = config(.client);
        var server = config(.server);
        switch (case) {
            0 => client.peer_dns_name = "wrong.test",
            1 => client.trust_file = cert_dir ++ "/foreign.pem",
            2 => {
                client.certificate_file = cert_dir ++ "/foreign-client.pem";
                client.key_file = cert_dir ++ "/foreign-client.key";
            },
            3 => server.peer_dns_name = "other-client.test",
            else => unreachable,
        }
        const pair = try common.tcp();
        var left_storage: tls.Storage = .{};
        var right_storage: tls.Storage = .{};
        const left = try tls.Connection.adopt(&left_storage, pair.client, client);
        defer left.deinit() catch unreachable;
        const right = try tls.Connection.adopt(&right_storage, pair.server, server);
        defer right.deinit() catch unreachable;
        try testing.expectError(error.PeerVerificationFailed, handshake(left, right));
        const rejected = if (case >= 2) right else left;
        try testing.expectEqual(.failed, rejected.security());
        try testing.expectError(error.TlsNotAuthenticated, rejected.adapter());
    }
}

test "TLS does not expose plaintext on a non-TLS handshake" {
    const pair = try common.tcp();
    defer common.close(pair.server);
    var storage: tls.Storage = .{};
    const client = try tls.Connection.adopt(&storage, pair.client, config(.client));
    defer client.deinit() catch unreachable;
    const junk = "this is not TLS";
    try testing.expectEqual(@as(isize, junk.len), c.send(pair.server, junk, junk.len, c.MSG_NOSIGNAL));
    try common.wait(pair.client, c.POLLIN);
    try testing.expectError(error.TlsProtocol, client.handshake());
    try testing.expectError(error.TlsNotAuthenticated, client.adapter());
}

test "TLS reports underlying TCP EOF without close_notify as truncation" {
    const pair = try common.tcp();
    var left_storage: tls.Storage = .{};
    var right_storage: tls.Storage = .{};
    const left = try tls.Connection.adopt(&left_storage, pair.client, config(.client));
    const right = try tls.Connection.adopt(&right_storage, pair.server, config(.server));
    try handshake(left, right);
    var sender = try left.adapter();
    defer sender.close();
    var receiver = try right.adapter();
    defer receiver.close();
    sender.close();
    try common.wait(pair.server, c.POLLIN);
    var output: [32]u8 = undefined;
    try testing.expectEqual(error.TlsTruncated, receiver.read(&output).failed);
    try testing.expectEqual(.failed, right.security());
}

test "TLS configuration requires a trust anchor and an expected identity" {
    const pair = try common.tcp();
    defer common.close(pair.client);
    defer common.close(pair.server);
    var storage: tls.Storage = .{};
    var cfg = config(.client);
    cfg.peer_dns_name = "";
    try testing.expectError(error.InvalidPeerIdentity, tls.Connection.adopt(&storage, pair.client, cfg));
    cfg.peer_dns_name = "server.test";
    cfg.trust_file = "/dev/null/zicomm";
    try testing.expectError(error.TrustAnchor, tls.Connection.adopt(&storage, pair.client, cfg));
}

test "TLS duplex backpressure preserves both large byte streams" {
    const pair = try common.tcp();
    try common.small_send_buffer(pair.client);
    try common.small_send_buffer(pair.server);
    var left_storage: tls.Storage = .{};
    var right_storage: tls.Storage = .{};
    const left = try tls.Connection.adopt(&left_storage, pair.client, config(.client));
    const right = try tls.Connection.adopt(&right_storage, pair.server, config(.server));
    try handshake(left, right);
    var sender = try left.adapter();
    defer sender.close();
    var receiver = try right.adapter();
    defer receiver.close();
    const a = [_]u8{0x57} ** (128 * 1024);
    const b = [_]u8{0x6b} ** (128 * 1024);
    var a_send = z.transport.WriteCursor.init(&a);
    var b_send = z.transport.WriteCursor.init(&b);
    var a_recv: usize = 0;
    var b_recv: usize = 0;
    var temp: [1009]u8 = undefined;
    for (0..3000) |_| {
        if (!a_send.complete()) {
            const result = a_send.step(&sender);
            if (result == .failed) return result.failed;
        }
        if (!b_send.complete()) {
            const result = b_send.step(&receiver);
            if (result == .failed) return result.failed;
        }
        _ = try left.flush();
        _ = try right.flush();
        if (a_recv < b.len) a_recv += try receive_bytes(&sender, &temp, b.len - a_recv, 0x6b);
        if (b_recv < a.len) b_recv += try receive_bytes(&receiver, &temp, a.len - b_recv, 0x57);
        if (a_recv == b.len and b_recv == a.len) {
            try testing.expect(a_send.complete() and b_send.complete());
            return;
        }
    }
    return error.DuplexStalled;
}

fn receive_bytes(adapter: *z.transport.Adapter, temp: []u8, remaining: usize, value: u8) !usize {
    switch (adapter.read(temp[0..@min(temp.len, remaining)])) {
        .progress => |n| {
            try testing.expect(std.mem.allEqual(u8, temp[0..n], value));
            return n;
        },
        .would_block => return 0,
        .failed => |err| return err,
        .end_of_stream => return error.UnexpectedEOF,
    }
}
