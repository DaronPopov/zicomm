const std = @import("std");
const z = @import("zicomm");
const ws = @import("engine");
const common = @import("common.zig");
const dir = @import("tls_fixtures").cert_dir;

pub fn tls(server: bool) ws.Tls {
    return .{
        .trust_file = dir ++ "/trusted.pem",
        .certificate_file = if (server) dir ++ "/server.pem" else dir ++ "/client.pem",
        .key_file = if (server) dir ++ "/server.key" else dir ++ "/client.key",
        .peer_dns_name = if (server) "client.test" else "server.test",
    };
}

pub fn Fixture(comptime secure: bool, comptime fragmented: bool) type {
    return struct {
        const Self = @This();
        s_storage: ws.Storage,
        c_storage: ws.Storage,
        server: *ws.Connection,
        client: *ws.Connection,
        send: z.transport.Adapter,
        recv: z.transport.Adapter,

        pub fn init(self: *Self) !void {
            try self.open(
                .{ .tls = if (secure) tls(true) else null, .fragment = fragmented },
                .{ .tls = if (secure) tls(false) else null, .fragment = fragmented },
                ws.subprotocol,
            );
        }

        pub fn open(self: *Self, server: ws.Config, client: ws.Config, protocol: [:0]const u8) !void {
            self.server = try ws.Connection.listen(&self.s_storage, server, 0);
            errdefer self.server.deinit() catch unreachable;
            self.client = try ws.Connection.connect(&self.c_storage, client, .{
                .port = try self.server.port(),
                .protocol = protocol,
            });
            errdefer self.client.deinit() catch unreachable;
            if (self.client.is_ready() or self.server.is_ready()) return error.PrematureReady;
            for (0..5000) |_| {
                self.step() catch |err| {
                    if (self.server.is_ready()) return error.UnexpectedServerAdmission;
                    return err;
                };
                if (self.server.is_ready() and self.client.is_ready()) {
                    self.send = try self.client.adapter();
                    self.recv = try self.server.adapter();
                    return;
                }
            }
            return error.WebSocketHandshakeStalled;
        }

        pub fn step(self: *Self) !void {
            try self.client.step();
            try self.server.step();
        }

        pub fn close(self: *Self) void {
            self.send.close();
            self.recv.close();
        }

        pub fn sender(self: *Self) *z.transport.Adapter {
            return &self.send;
        }

        pub fn receiver(self: *Self) *z.transport.Adapter {
            return &self.recv;
        }

        pub fn driver(self: *Self) ?common.Driver {
            return .{ .context = self, .step = drive };
        }

        fn drive(ctx: *anyopaque) !void {
            try @as(*Self, @ptrCast(@alignCast(ctx))).step();
        }

        pub fn credit_chunk(self: *Self, count: usize) !void {
            try self.server.credit(count);
        }
    };
}
