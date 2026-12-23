const z = @import("zicomm");
const n = @import("engine");
const f = @import("common.zig");
const c = f.c;
var sockets: [2]n.Socket = undefined;
var ends: [2]z.transport.Adapter = undefined;
export fn setup() c_int {
    const pair = f.tcp() catch return -1;
    const yes: c_int = 1;
    for ([_]c_int{ pair.client, pair.server }, 0..) |fd, i| {
        if (c.setsockopt(fd, c.IPPROTO_TCP, c.TCP_NODELAY, &yes, 4) != 0) return -1;
        sockets[i] = n.tcp.adopt(fd) catch return -1;
        ends[i] = sockets[i].adapter() catch return -1;
    }
    return 0;
}
export fn finish() void {
    for (&ends) |*e| e.close();
}
export fn moveBytes(i: u32, p: [*]u8, len: u32, out: [*]u8, stats: [*]u32) c_int {
    if (i > 1 or len > 262144) return -1;
    var sent: usize = 0;
    var got: usize = 0;
    while (got < len) {
        const before = sent + got;
        if (sent < len) {
            stats[0] += 1;
            switch (ends[i].write(p[sent..len])) {
                .progress => |k| sent += k,
                .would_block => {},
                else => return -1,
            }
        }
        if (got < sent) {
            stats[1] += 1;
            switch (ends[1 - i].read(out[got..sent])) {
                .progress => |k| got += k,
                .would_block => {},
                else => return -1,
            }
        }
        if (before == sent + got) {
            stats[2] += 1;
            if (got < sent) f.wait(sockets[1 - i].fd, c.POLLIN) catch return -1 else f.wait(sockets[i].fd, c.POLLOUT) catch return -1;
        }
    }
    return @intCast(got);
}
