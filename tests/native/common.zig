const std = @import("std");
const z = @import("zicomm");
pub const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("sys/un.h");
    @cInclude("sys/stat.h");
    @cInclude("netinet/in.h");
    @cInclude("netinet/tcp.h");
    @cInclude("poll.h");
    @cInclude("stdlib.h");
    @cInclude("unistd.h");
});
const t = z.transport;
const testing = std.testing;

pub const Pair = struct { client: c_int, server: c_int };

pub fn close(fd: c_int) void {
    _ = c.close(fd);
}

pub fn wait(fd: c_int, events: c_short) !void {
    var p: c.struct_pollfd = .{ .fd = fd, .events = events, .revents = 0 };
    if (c.poll(&p, 1, 1000) <= 0) return error.PollTimeout;
}

pub fn tcp() !Pair {
    const listener = c.socket(c.AF_INET, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
    if (listener < 0) return error.Socket;
    defer close(listener);
    const window: c_int = 4096;
    if (c.setsockopt(listener, c.SOL_SOCKET, c.SO_RCVBUF, &window, @sizeOf(c_int)) != 0) return error.SocketOption;
    var address: c.struct_sockaddr_in = std.mem.zeroes(c.struct_sockaddr_in);
    address.sin_family = c.AF_INET;
    address.sin_addr.s_addr = std.mem.nativeToBig(u32, 0x7f000001);
    if (c.bind(listener, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0 or c.listen(listener, 1) != 0)
        return error.Listen;
    var len: c.socklen_t = @sizeOf(@TypeOf(address));
    if (c.getsockname(listener, @ptrCast(&address), &len) != 0) return error.SocketName;
    return connect(listener, c.AF_INET, @ptrCast(&address), len);
}

pub fn unix() !Pair {
    var dir = "/tmp/zicomm-ipc.XXXXXX".*;
    const path = c.mkdtemp(&dir);
    if (path == null) return error.TempDirectory;
    defer _ = c.rmdir(path);
    var address: c.struct_sockaddr_un = std.mem.zeroes(c.struct_sockaddr_un);
    address.sun_family = c.AF_UNIX;
    const env_path = try std.fmt.bufPrintZ(&address.sun_path, "{s}/r", .{std.mem.span(path)});
    const listener = c.socket(c.AF_UNIX, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
    if (listener < 0) return error.Socket;
    defer close(listener);
    if (c.bind(listener, @ptrCast(&address), @sizeOf(@TypeOf(address))) != 0) return error.Listen;
    defer _ = c.unlink(env_path.ptr);
    if (c.listen(listener, 1) != 0) return error.Listen;
    return connect(listener, c.AF_UNIX, @ptrCast(&address), @sizeOf(@TypeOf(address)));
}

fn connect(listener: c_int, family: c_int, addr: *const c.struct_sockaddr, len: c.socklen_t) !Pair {
    const client = c.socket(family, c.SOCK_STREAM | c.SOCK_CLOEXEC | c.SOCK_NONBLOCK, 0);
    if (client < 0) return error.Socket;
    errdefer close(client);
    const rc = c.connect(client, addr, len);
    if (rc != 0 and std.c.errno(rc) != .INPROGRESS) return error.Connect;
    try wait(listener, c.POLLIN);
    const server = c.accept(listener, null, null);
    if (server < 0) return error.Accept;
    errdefer close(server);
    try wait(client, c.POLLOUT);
    var status: c_int = 0;
    var status_len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(client, c.SOL_SOCKET, c.SO_ERROR, &status, &status_len) != 0 or status != 0)
        return error.Connect;
    return .{ .client = client, .server = server };
}

pub fn small_send_buffer(fd: c_int) !void {
    const size: c_int = 4096;
    if (c.setsockopt(fd, c.SOL_SOCKET, c.SO_SNDBUF, &size, @sizeOf(c_int)) != 0)
        return error.SocketOption;
}

pub const Driver = struct {
    context: *anyopaque,
    step: *const fn (*anyopaque) anyerror!void,

    pub fn drive(self: ?Driver) !void {
        if (self) |d| try d.step(d.context);
    }
};

/// Exercises actual sockets with two sessions. Offset advances only on adapter
/// acceptance, and the ingress cursor stops at every complete frame.
pub fn exchange(sender: *t.Adapter, receiver: *t.Adapter, driver: ?Driver, tx_fd: c_int, rx_fd: c_int) !void {
    var tx_storage: z.session.Storage = .{};
    var tx_slots: [2]z.session.Slot = undefined;
    const tx = try z.session.Session.init(&tx_storage, &tx_slots, 1);
    const keys = [_]z.session.StreamHandle{ try tx.admit_stream(1), try tx.admit_stream(2) };
    var rx_storage: z.session.Storage = .{};
    var rx_slots: [2]z.session.Slot = undefined;
    const rx = try z.session.Session.init(&rx_storage, &rx_slots, 1);
    _ = try rx.admit_stream(1);
    _ = try rx.admit_stream(2);
    var out: [z.frame.header_len + z.frame.max_payload_len]u8 = undefined;
    var outbound: z.egress.Storage = .{};
    const egress = z.egress.Egress.init(&outbound, tx, &out);
    var workspace: [z.frame.max_payload_len]u8 = undefined;
    var inbound: z.ingress.Storage = .{};
    const ingress = z.ingress.Ingress.init(&inbound, rx, &workspace);

    var large: [z.frame.max_payload_len]u8 = @splat(0xcc);
    large[large.len - 1] = 0xe9;
    const payloads = [_][]const u8{ "", "coalesced", &large, "tail" };
    const ids = [_]usize{ 0, 1, 0, 1 };
    const seqs = [_]u64{ 0, 0, 1, 1 };
    const kind = @intFromEnum(z.protocol.Kind.data);

    // Submit two short frames before reading, allowing native coalescing.
    for (0..2) |i| {
        try egress.prepare(keys[ids[i]], kind, 0, payloads[i]);
        const committed = try egress.commit_prepared();
        try testing.expectEqual(seqs[i], committed.sequence);
        var cursor = t.WriteCursor.init(committed.bytes);
        var attempts: usize = 0;
        while (!cursor.complete()) : (attempts += 1) {
            if (attempts == 32) return error.WriteStalled;
            switch (cursor.step(sender)) {
                .progress => {},
                .would_block => try wait(tx_fd, c.POLLOUT),
                .failed => |err| return err,
            }
            try Driver.drive(driver);
        }
        try egress.settle_handoff();
    }

    var input: [257]u8 = undefined;
    var read = t.ReadCursor.init(&input);
    var observed: usize = 0;
    while (observed < 2) {
        if (read.remaining().len == 0) {
            switch (try read.fill(receiver)) {
                .progress => {},
                .would_block => {
                    try Driver.drive(driver);
                    if (driver == null) try wait(rx_fd, c.POLLIN);
                    continue;
                },
                else => return error.BadRead,
            }
        }
        try consume(ingress, &read, &observed, &payloads, &ids, &seqs);
    }
    try testing.expectEqual(@as(usize, 0), read.remaining().len);

    for (2..payloads.len) |i| {
        try egress.prepare(keys[ids[i]], kind, 0, payloads[i]);
        const committed = try egress.commit_prepared();
        try testing.expectEqual(seqs[i], committed.sequence);
        var cursor = t.WriteCursor.init(committed.bytes);
        var iterations: usize = 0;
        var saw_partial = false;
        var saw_block = false;
        while (observed <= i or !cursor.complete()) : (iterations += 1) {
            if (iterations == 3000) return error.PumpStalled;
            if (!cursor.complete()) {
                const result = cursor.step(sender);
                switch (result) {
                    .progress => |n| saw_partial = saw_partial or n < committed.bytes.len,
                    .would_block => saw_block = true,
                    .failed => |err| return err,
                }
                if (!cursor.complete()) try testing.expectEqual(.committed, egress.state());
            }
            try Driver.drive(driver);
            // Delay reads until a write blocks on the large frame.
            if (i == 2 and !saw_block and !cursor.complete()) continue;
            if (read.remaining().len == 0) {
                switch (try read.fill(receiver)) {
                    .progress => {},
                    .would_block => {
                        if (cursor.complete() and driver == null) try wait(rx_fd, c.POLLIN);
                        continue;
                    },
                    else => return error.BadRead,
                }
            }
            try consume(ingress, &read, &observed, &payloads, &ids, &seqs);
        }
        if (i == 2) {
            try testing.expect(saw_partial);
            try testing.expect(saw_block);
        }
        try egress.settle_handoff();
    }
    var shutdown_steps: usize = 0;
    while (true) : (shutdown_steps += 1) {
        if (shutdown_steps == 100) return error.ShutdownStalled;
        switch (sender.shutdown_write()) {
            .success => break,
            .would_block => try Driver.drive(driver),
            else => return error.BadShutdown,
        }
    }
    for (0..100) |_| {
        switch (try read.fill(receiver)) {
            .end_of_stream => return ingress.finish(),
            .would_block => {
                try Driver.drive(driver);
                if (driver == null) try wait(rx_fd, c.POLLIN);
            },
            else => return error.BadEOF,
        }
    }
    return error.EOFStalled;
}

fn consume(ingress: *z.ingress.Ingress, read: *t.ReadCursor, observed: *usize, payloads: []const []const u8, ids: []const usize, seqs: []const u64) !void {
    const fed = ingress.feed(read.remaining());
    try read.consume(fed.consumed);
    switch (fed.event) {
        .incomplete => {},
        .pending => {
            if (observed.* >= payloads.len) return error.ExtraFrame;
            const view = try ingress.accept_pending();
            try testing.expectEqual(@as(u32, @intCast(ids[observed.*] + 1)), view.header.stream_id);
            try testing.expectEqual(seqs[observed.*], view.header.sequence);
            try testing.expectEqualSlices(u8, payloads[observed.*], view.payload);
            try ingress.settle();
            observed.* += 1;
        },
        else => return error.BadIngress,
    }
}
