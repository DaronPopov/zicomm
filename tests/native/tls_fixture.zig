const tls = @import("engine");
const cert_dir = @import("tls_fixtures").cert_dir;

pub fn config(role: tls.Role) tls.Config {
    return .{
        .role = role,
        .trust_file = cert_dir ++ "/trusted.pem",
        .certificate_file = switch (role) {
            .client => cert_dir ++ "/client.pem",
            .server => cert_dir ++ "/server.pem",
        },
        .key_file = switch (role) {
            .client => cert_dir ++ "/client.key",
            .server => cert_dir ++ "/server.key",
        },
        .peer_dns_name = switch (role) {
            .client => "server.test",
            .server => "client.test",
        },
    };
}

pub fn handshake(left: *tls.Connection, right: *tls.Connection) !void {
    for (0..96) |_| {
        const a = try left.handshake();
        const b = try right.handshake();
        if (a == .ready and b == .ready) return;
    }
    return error.HandshakeStalled;
}

pub const Driver = struct {
    left: *tls.Connection,
    right: *tls.Connection,

    pub fn drive(ctx: *anyopaque) anyerror!void {
        const self: *Driver = @ptrCast(@alignCast(ctx));
        _ = try self.left.flush();
        _ = try self.right.flush();
    }
};
