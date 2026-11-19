pub const State = enum { open, closing, closed, failed };

pub const Data = struct {
    id: u32,
    state: State = .open,
    send: ?u64 = 0,
    recv: ?u64 = 0,
};
