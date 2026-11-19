const std = @import("std");
const z = @import("zicomm");
const engine = @import("engine");
const common = @import("common.zig");
const performance = @import("performance.zig");

fn Fixture(comptime kind: engine.Kind) type {
    return struct {
        pair: common.Pair,
        left: engine.Socket,
        right: engine.Socket,
        send_adapter: z.transport.Adapter,
        recv_adapter: z.transport.Adapter,

        pub fn init(self: *@This()) !void {
            self.pair = switch (kind) {
                .tcp => try common.tcp(),
                .unix => try common.unix(),
            };
            self.left = try engine.Socket.adopt(self.pair.client, kind);
            self.right = try engine.Socket.adopt(self.pair.server, kind);
            self.send_adapter = try self.left.adapter();
            self.recv_adapter = try self.right.adapter();
        }

        pub fn close(self: *@This()) void {
            self.send_adapter.close();
            self.recv_adapter.close();
        }

        pub fn sender(self: *@This()) *z.transport.Adapter {
            return &self.send_adapter;
        }

        pub fn receiver(self: *@This()) *z.transport.Adapter {
            return &self.recv_adapter;
        }

        pub fn driver(_: *@This()) ?common.Driver {
            return null;
        }
    };
}

pub fn main(init: std.process.Init) !void {
    try performance.run(init.io, "tcp_loopback", Fixture(.tcp));
    try performance.run(init.io, "unix_socket", Fixture(.unix));
}
