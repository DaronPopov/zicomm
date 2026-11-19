pub const ReadResult = union(enum) {
    progress: usize,
    would_block,
    end_of_stream,
    failed: anyerror,
};

pub const WriteResult = union(enum) {
    progress: usize,
    would_block,
    failed: anyerror,
};

pub const ShutdownResult = union(enum) {
    success,
    would_block,
    unsupported,
    failed: anyerror,
};

pub const State = struct {
    read_ended: bool = false,
    write_shutdown: bool = false,
    status: union(enum) { open, failed: anyerror, closed } = .open,
};

/// Synchronous callbacks over a reliable, ordered, full-duplex byte stream.
/// Slice borrows end on return. Progress is the exact nonempty prefix moved.
pub const Ops = struct {
    read: *const fn (*anyopaque, []u8) ReadResult,
    write: *const fn (*anyopaque, []const u8) WriteResult,
    shutdown_write: ?*const fn (*anyopaque) ShutdownResult = null,
    close: *const fn (*anyopaque) void,
};

/// Owns one adapter lifecycle. Keep the context and ops live until close and
/// access each instance from one owner, without copying a live adapter.
pub const Adapter = struct {
    context: *anyopaque,
    ops: *const Ops,
    lifecycle: State = .{},

    pub fn init(context: *anyopaque, ops: *const Ops) Adapter {
        return .{ .context = context, .ops = ops };
    }

    pub fn state(self: *const Adapter) State {
        return self.lifecycle;
    }

    pub fn supports_shutdown_write(self: *const Adapter) bool {
        return self.lifecycle.status != .closed and self.ops.shutdown_write != null;
    }

    pub fn read(self: *Adapter, dest: []u8) ReadResult {
        if (self.terminal_error()) |err| return .{ .failed = err };
        if (self.lifecycle.read_ended) return .end_of_stream;
        if (dest.len == 0) return .{ .progress = 0 };
        const result = self.ops.read(self.context, dest);
        switch (result) {
            .progress => |n| if (n == 0 or n > dest.len)
                return .{ .failed = self.fail(error.InvalidProgress) },
            .end_of_stream => self.lifecycle.read_ended = true,
            .failed => |err| return .{ .failed = self.fail(err) },
            .would_block => {},
        }
        return result;
    }

    pub fn write(self: *Adapter, source: []const u8) WriteResult {
        if (self.terminal_error()) |err| return .{ .failed = err };
        if (self.lifecycle.write_shutdown) return .{ .failed = error.WriteShutdown };
        if (source.len == 0) return .{ .progress = 0 };
        const result = self.ops.write(self.context, source);
        switch (result) {
            .progress => |n| if (n == 0 or n > source.len)
                return .{ .failed = self.fail(error.InvalidProgress) },
            .failed => |err| return .{ .failed = self.fail(err) },
            .would_block => {},
        }
        return result;
    }

    pub fn shutdown_write(self: *Adapter) ShutdownResult {
        if (self.terminal_error()) |err| return .{ .failed = err };
        if (self.lifecycle.write_shutdown) return .success;
        const shutdown = self.ops.shutdown_write orelse return .unsupported;
        const result = shutdown(self.context);
        switch (result) {
            .success => self.lifecycle.write_shutdown = true,
            .failed => |err| return .{ .failed = self.fail(err) },
            .would_block, .unsupported => {},
        }
        return result;
    }

    /// Release the adapter once. Protocol obligations remain with the host.
    pub fn close(self: *Adapter) void {
        if (self.lifecycle.status == .closed) return;
        self.lifecycle.status = .closed;
        self.ops.close(self.context);
    }

    fn terminal_error(self: *const Adapter) ?anyerror {
        return switch (self.lifecycle.status) {
            .open => null,
            .failed => |err| err,
            .closed => error.AdapterClosed,
        };
    }

    fn fail(self: *Adapter, err: anyerror) anyerror {
        self.lifecycle.status = .{ .failed = err };
        return err;
    }
};
