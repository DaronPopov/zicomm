const std = @import("std");
const z = @import("zicomm");
const tls = @import("engine");
const common = @import("common.zig");
const fixture = @import("tls_fixture.zig");
const performance = @import("performance.zig");

const Fixture = struct {
    pair: common.Pair,
    tx_storage: tls.Storage,
    rx_storage: tls.Storage,
    pump: fixture.Driver,
    send_adapter: z.transport.Adapter,
    recv_adapter: z.transport.Adapter,

    pub fn init(self: *Fixture) !void {
        self.pair = try common.tcp();
        self.pump.left = try tls.Connection.adopt(&self.tx_storage, self.pair.client, fixture.config(.client));
        self.pump.right = try tls.Connection.adopt(&self.rx_storage, self.pair.server, fixture.config(.server));
        try fixture.handshake(self.pump.left, self.pump.right);
        self.send_adapter = try self.pump.left.adapter();
        self.recv_adapter = try self.pump.right.adapter();
    }

    pub fn close(self: *Fixture) void {
        self.send_adapter.close();
        self.recv_adapter.close();
    }

    pub fn sender(self: *Fixture) *z.transport.Adapter {
        return &self.send_adapter;
    }

    pub fn receiver(self: *Fixture) *z.transport.Adapter {
        return &self.recv_adapter;
    }

    pub fn driver(self: *Fixture) ?common.Driver {
        return .{ .context = &self.pump, .step = fixture.Driver.drive };
    }
};

pub fn main(init: std.process.Init) !void {
    try performance.run(init.io, "tls13_mtls_loopback", Fixture);
}
