const std = @import("std");
const F = @import("http2_fixture.zig").Fixture;
const performance = @import("performance.zig");

pub fn main(init: std.process.Init) !void {
    try performance.run(init.io, "http2_connect_mtls", F);
}
