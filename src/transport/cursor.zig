const transport = @import("adapter.zig");

/// Borrows a single committed wire view. The host owns scheduling and settlement.
pub const WriteCursor = struct {
    bytes: []const u8,
    offset: usize = 0,
    failure: ?anyerror = null,

    pub fn init(bytes: []const u8) WriteCursor {
        return .{ .bytes = bytes };
    }

    pub fn remaining(self: *const WriteCursor) []const u8 {
        return self.bytes[self.offset..];
    }

    pub fn complete(self: *const WriteCursor) bool {
        return self.offset == self.bytes.len and self.failure == null;
    }

    /// An already complete cursor returns zero progress without calling I/O.
    pub fn step(self: *WriteCursor, adapter: *transport.Adapter) transport.WriteResult {
        if (self.failure) |err| return .{ .failed = err };
        if (self.complete()) return .{ .progress = 0 };
        const result = adapter.write(self.remaining());
        switch (result) {
            .progress => |n| self.offset += n,
            .failed => |err| self.failure = err,
            .would_block => {},
        }
        return result;
    }
};

/// Owns a bounded writable receive buffer. Only the host may advance it, by
/// exactly the consumed prefix reported by the downstream consumer.
pub const ReadCursor = struct {
    buffer: []u8,
    start: usize = 0,
    end: usize = 0,

    pub fn init(buffer: []u8) ReadCursor {
        return .{ .buffer = buffer };
    }

    pub fn remaining(self: *const ReadCursor) []const u8 {
        return self.buffer[self.start..self.end];
    }

    pub fn fill(self: *ReadCursor, adapter: *transport.Adapter) error{UnconsumedBytes}!transport.ReadResult {
        if (self.start != self.end) return error.UnconsumedBytes;
        const result = adapter.read(self.buffer);
        if (result == .progress) {
            self.start = 0;
            self.end = result.progress;
        }
        return result;
    }

    pub fn consume(self: *ReadCursor, count: usize) error{InvalidConsumption}!void {
        if (count > self.end - self.start) return error.InvalidConsumption;
        self.start += count;
    }
};
