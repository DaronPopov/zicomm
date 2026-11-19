const std = @import("std");
const fixture = @import("websocket_fixture.zig");
const performance = @import("performance.zig");

pub fn main(init: std.process.Init) !void {
    std.debug.print("libwebsockets {s}\n", .{@import("engine").library_version()});
    try performance.run(init.io, "ws_loopback", fixture.Fixture(false, false));
    try performance.run(init.io, "wss_mtls_loopback", fixture.Fixture(true, false));
    try performance.run(init.io, "wss_mtls_ws_fragments", fixture.Fixture(true, true));
}
