const std = @import("std");
const t = @import("zicomm").transport;
const c = @cImport({
    @cInclude("sys/socket.h");
    @cInclude("unistd.h");
    @cInclude("netinet/in.h");
});

pub const Kind = enum { tcp, unix };
pub const Security = t.PeerSecurity;

/// Adopts a connected descriptor on success. Use a stable address and bind
/// one Adapter. The host retains the descriptor on an adoption error.
pub const Socket = struct {
    fd: c_int,
    bound: bool = false,

    pub fn adopt(fd: c_int, kind: Kind) !Socket {
        var address: c.struct_sockaddr_storage = undefined;
        var address_len: c.socklen_t = @sizeOf(@TypeOf(address));
        if (c.getpeername(fd, @ptrCast(&address), &address_len) != 0)
            return error.NotConnected;

        if (switch (kind) {
            .tcp => address.ss_family != c.AF_INET and address.ss_family != c.AF_INET6,
            .unix => address.ss_family != c.AF_UNIX,
        }) return error.WrongSocketFamily;

        var value: c_int = 0;
        var len: c.socklen_t = @sizeOf(c_int);
        if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_TYPE, &value, &len) != 0 or value != c.SOCK_STREAM)
            return error.WrongSocketType;
        if (kind == .tcp) {
            if (c.getsockopt(fd, c.SOL_SOCKET, c.SO_PROTOCOL, &value, &len) != 0 or value != c.IPPROTO_TCP)
                return error.WrongSocketProtocol;
        }
        return .{ .fd = fd };
    }

    pub fn security(_: *const Socket) Security {
        return .unverified;
    }

    pub fn adapter(self: *Socket) !t.Adapter {
        if (self.bound or self.fd < 0) return error.AlreadyBound;
        self.bound = true;
        return .init(self, &ops);
    }

    /// Release an adopted socket before binding it to an adapter.
    pub fn deinit(self: *Socket) !void {
        if (self.bound) return error.AlreadyBound;
        release(self);
    }

    const ops: t.Ops = .{ .read = read, .write = write, .shutdown_write = shutdown, .close = close };

    fn read(ctx: *anyopaque, dest: []u8) t.ReadResult {
        const self: *Socket = @ptrCast(@alignCast(ctx));
        const n = c.recv(self.fd, dest.ptr, dest.len, c.MSG_DONTWAIT);
        if (n > 0) return .{ .progress = @intCast(n) };
        if (n == 0) return .end_of_stream;
        return switch (std.c.errno(n)) {
            .AGAIN, .INTR => .would_block,
            .CONNRESET => .{ .failed = error.ConnectionReset },
            else => .{ .failed = error.SocketReadFailed },
        };
    }

    fn write(ctx: *anyopaque, src: []const u8) t.WriteResult {
        const self: *Socket = @ptrCast(@alignCast(ctx));
        const n = c.send(self.fd, src.ptr, src.len, c.MSG_DONTWAIT | c.MSG_NOSIGNAL);
        if (n > 0) return .{ .progress = @intCast(n) };
        if (n == 0) return .{ .failed = error.InvalidProgress };
        return switch (std.c.errno(n)) {
            .AGAIN, .INTR => .would_block,
            .CONNRESET => .{ .failed = error.ConnectionReset },
            .PIPE, .NOTCONN => .{ .failed = error.PeerClosed },
            else => .{ .failed = error.SocketWriteFailed },
        };
    }

    fn shutdown(ctx: *anyopaque) t.ShutdownResult {
        const self: *Socket = @ptrCast(@alignCast(ctx));
        const rc = c.shutdown(self.fd, c.SHUT_WR);
        if (rc == 0) return .success;
        return switch (std.c.errno(rc)) {
            .INTR, .AGAIN => .would_block,
            .NOTCONN => .{ .failed = error.PeerClosed },
            else => .{ .failed = error.SocketShutdownFailed },
        };
    }

    fn close(ctx: *anyopaque) void {
        const self: *Socket = @ptrCast(@alignCast(ctx));
        release(self);
    }

    fn release(self: *Socket) void {
        if (self.fd < 0) return;
        _ = c.close(self.fd);
        self.fd = -1;
    }
};
