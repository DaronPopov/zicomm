const std = @import("std");
const z = @import("zicomm");
const engine = @import("engine");
const common = @import("common.zig");
const c = common.c;

fn exercise(kind: engine.Kind) !void {
    const pair = switch (kind) {
        .tcp => try common.tcp(),
        .unix => try common.unix(),
    };
    try common.small_send_buffer(pair.client);
    var left = try (if (kind == .tcp) engine.tcp.adopt(pair.client) else engine.ipc.adopt(pair.client));
    var right = try (if (kind == .tcp) engine.tcp.adopt(pair.server) else engine.ipc.adopt(pair.server));
    var sender = try left.adapter();
    defer sender.close();
    var receiver = try right.adapter();
    defer receiver.close();
    try std.testing.expectEqual(.unverified, left.security());
    try std.testing.expectError(error.AlreadyBound, left.adapter());
    try common.exchange(&sender, &receiver, null, pair.client, pair.server);
    try std.testing.expectEqual(@as(usize, 1), receiver.write("x").progress);
    try common.wait(pair.client, c.POLLIN);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 1), sender.read(&byte).progress);
    try std.testing.expectEqualStrings("x", &byte);
}

test "native TCP loopback preserves frames and half-close" {
    try exercise(.tcp);
}

test "filesystem Unix stream socket preserves frames and half-close" {
    try exercise(.unix);
}

test "adoption rejects unconnected and wrong-family descriptors without closing them" {
    const fd = c.socket(c.AF_INET, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return error.Socket;
    defer common.close(fd);
    try std.testing.expectError(error.NotConnected, engine.Socket.adopt(fd, .tcp));
    const pair = try common.unix();
    defer common.close(pair.server);
    try std.testing.expectError(error.WrongSocketFamily, engine.Socket.adopt(pair.client, .tcp));
    var socket = try engine.Socket.adopt(pair.client, .unix);
    try socket.deinit();
}

test "unavailable Unix endpoint fails without an admitted socket" {
    const fd = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (fd < 0) return error.Socket;
    defer common.close(fd);
    var address: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    address.sun_family = c.AF_UNIX;
    const name = "/dev/null/zicomm";
    @memcpy(address.sun_path[0..name.len], name);
    try std.testing.expect(c.connect(fd, @ptrCast(&address), @sizeOf(@TypeOf(address))) < 0);
    try std.testing.expectError(error.NotConnected, engine.Socket.adopt(fd, .unix));
}

test "abortive TCP peer close is a permanent failure" {
    const pair = try common.tcp();
    var socket = try engine.Socket.adopt(pair.client, .tcp);
    var adapter = try socket.adapter();
    defer adapter.close();
    var session_storage: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&session_storage, &slots, 1);
    const key = try session.admit_stream(1);
    var storage: z.egress.Storage = .{};
    var wire: [32]u8 = undefined;
    const egress = z.egress.Egress.init(&storage, session, &wire);
    try egress.prepare(key, @intFromEnum(z.protocol.Kind.data), 0, "pending");
    const committed = try egress.commit_prepared();
    try std.testing.expectEqual(@as(u64, 0), committed.sequence);
    const linger: c.struct_linger = .{ .l_onoff = 1, .l_linger = 0 };
    try std.testing.expectEqual(@as(c_int, 0), c.setsockopt(pair.server, c.SOL_SOCKET, c.SO_LINGER, &linger, @sizeOf(c.struct_linger)));
    common.close(pair.server);
    try common.wait(pair.client, c.POLLIN);
    var byte: [1]u8 = undefined;
    try std.testing.expectEqual(error.ConnectionReset, adapter.read(&byte).failed);
    var cursor = z.transport.WriteCursor.init(committed.bytes);
    try std.testing.expectEqual(error.ConnectionReset, cursor.step(&adapter).failed);
    try std.testing.expectEqual(@as(usize, 0), cursor.offset);
    try std.testing.expectEqual(.committed, egress.state());
    try std.testing.expectEqualSlices(u8, "pending", (try z.codec.decode(committed.bytes)).payload);
    try egress.fail_committed();
    try std.testing.expectEqual(.failed, session.state());
    try std.testing.expectError(error.Failed, session.commit(key));
}

test "Unix socket directory permissions deny an unauthorized connect" {
    if (c.geteuid() == 0) return error.SkipZigTest;
    var dir = "/tmp/zicomm-deny.XXXXXX".*;
    const path = c.mkdtemp(&dir);
    if (path == null) return error.TempDirectory;
    defer _ = c.rmdir(path);
    var addr: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    addr.sun_family = c.AF_UNIX;
    const name = try std.fmt.bufPrintZ(&addr.sun_path, "{s}/r", .{std.mem.span(path)});
    const server = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (server < 0) return error.Socket;
    defer common.close(server);
    if (c.bind(server, @ptrCast(&addr), @sizeOf(@TypeOf(addr))) != 0 or c.listen(server, 1) != 0)
        return error.Listen;
    defer _ = c.unlink(name.ptr);
    if (c.chmod(path, 0) != 0) return error.PermissionSetup;
    defer _ = c.chmod(path, 0o700);
    const client = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC, 0);
    if (client < 0) return error.Socket;
    defer common.close(client);
    try std.testing.expectEqual(.ACCES, std.c.errno(c.connect(client, @ptrCast(&addr), @sizeOf(@TypeOf(addr)))));
    try std.testing.expectError(error.NotConnected, engine.ipc.adopt(client));
}

fn worker(kind: engine.Kind, result: *anyerror!void) void {
    result.* = exercise(kind);
}

test "independent TCP and Unix transports progress on joined workers" {
    var tcp: anyerror!void = undefined;
    var unix: anyerror!void = undefined;
    {
        const first = try std.Thread.spawn(.{}, worker, .{ .tcp, &tcp });
        defer first.join();
        const second = try std.Thread.spawn(.{}, worker, .{ .unix, &unix });
        defer second.join();
    }
    try tcp;
    try unix;
}
