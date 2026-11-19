//! Linux OS socket integrations. Both share the same bounded socket I/O.
const socket = @import("socket.zig");
pub const Socket = socket.Socket;
pub const Kind = socket.Kind;
pub const tcp = @import("tcp.zig");
pub const ipc = @import("ipc.zig");
