const std = @import("std");
const z = @import("zicomm");
const h2 = @import("engine");
const tls = @import("zicomm_tls");
const dir = @import("tls_fixtures").cert_dir;
const common = @import("common.zig");

pub const Settings = struct {
    client_endpoint: []const u8 = "zicomm.test:443",
    server_endpoint: []const u8 = "zicomm.test:443",
    client_h2: bool = true,
    server_identity: [:0]const u8 = "server.test",
};

pub fn config(role: tls.Role) tls.Config {
    return .{
        .role = role,
        .trust_file = dir ++ "/trusted.pem",
        .certificate_file = if (role == .client) dir ++ "/client.pem" else dir ++ "/server.pem",
        .key_file = if (role == .client) dir ++ "/client.key" else dir ++ "/server.key",
        .peer_dns_name = if (role == .client) "server.test" else "client.test",
        .require_h2 = true,
    };
}

pub const Fixture = struct {
    pair: common.Pair,
    left_storage: tls.Storage,
    right_storage: tls.Storage,
    a_storage: h2.Storage,
    b_storage: h2.Storage,
    a: *h2.Tunnel,
    b: *h2.Tunnel,
    send: z.transport.Adapter,
    receive: z.transport.Adapter,

    pub fn init(self: *Fixture) !void {
        try self.connect(.{});
    }

    pub fn connect(self: *Fixture, settings: Settings) !void {
        self.pair = try common.tcp();
        var own_a = true;
        var own_b = true;
        errdefer if (own_a) common.close(self.pair.client);
        errdefer if (own_b) common.close(self.pair.server);
        const enabled: c_int = 1;
        for ([_]c_int{ self.pair.client, self.pair.server }) |fd| {
            if (common.c.setsockopt(fd, common.c.IPPROTO_TCP, common.c.TCP_NODELAY, &enabled, @sizeOf(c_int)) != 0)
                return error.SocketOption;
        }
        var cfg = config(.client);
        cfg.require_h2 = settings.client_h2;
        cfg.peer_dns_name = settings.server_identity;
        const a_tls = try tls.Connection.adopt(&self.left_storage, self.pair.client, cfg);
        own_a = false;
        errdefer a_tls.deinit() catch {};
        const b_tls = try tls.Connection.adopt(&self.right_storage, self.pair.server, config(.server));
        own_b = false;
        errdefer b_tls.deinit() catch {};
        var established = false;
        for (0..500) |_| {
            const a = try a_tls.handshake();
            const b = try b_tls.handshake();
            if (a == .ready) _ = try a_tls.flush();
            if (b == .ready) _ = try b_tls.flush();
            if (a == .ready and b == .ready) {
                established = true;
                break;
            }
        }
        if (!established) return error.HandshakeStalled;
        self.a = try h2.Tunnel.init(&self.a_storage, a_tls, .client, settings.client_endpoint);
        errdefer self.a.deinit() catch {};
        self.b = try h2.Tunnel.init(&self.b_storage, b_tls, .server, settings.server_endpoint);
        errdefer self.b.deinit() catch {};
        if (self.a.adapter()) |_| return error.PrematureReady else |err| {
            if (err != error.H2NotReady) return err;
        }
        for (0..1000) |_| {
            _ = try self.a.step();
            _ = try self.b.step();
            if (self.a.is_ready() and self.b.is_ready()) {
                self.send = try self.a.adapter();
                self.receive = try self.b.adapter();
                return;
            }
        }
        return error.ConnectStalled;
    }

    pub fn close(self: *Fixture) void {
        self.send.close();
        self.receive.close();
    }

    pub fn sender(self: *Fixture) *z.transport.Adapter {
        return &self.send;
    }

    pub fn receiver(self: *Fixture) *z.transport.Adapter {
        return &self.receive;
    }

    pub fn step(self: *Fixture) !void {
        _ = try self.a.step();
        _ = try self.b.step();
    }

    pub fn driver(self: *Fixture) ?common.Driver {
        return .{ .context = self, .step = drive };
    }

    fn drive(ctx: *anyopaque) anyerror!void {
        try @as(*Fixture, @ptrCast(@alignCast(ctx))).step();
    }

    pub fn credit(self: *Fixture, count: usize) !void {
        try self.b.credit(count);
    }
};
