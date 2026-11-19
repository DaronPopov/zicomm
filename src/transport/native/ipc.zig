const native = @import("socket.zig");

pub const Socket = native.Socket;

pub fn adopt(fd: c_int) !Socket {
    return .adopt(fd, .unix);
}
