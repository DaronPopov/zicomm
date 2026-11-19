//! Bounded synchronous reference adapter for deterministic qualification.
const transport = @import("adapter.zig");
const std = @import("std");

/// One direction of an in-memory link. Give each direction a disjoint buffer.
pub const Pipe = struct {
    buffer: []u8,
    head: usize = 0,
    len: usize = 0,
    writer_ended: bool = false,
    reader_closed: bool = false,
    failed: bool = false,

    pub fn init(buffer: []u8) Pipe {
        return .{ .buffer = buffer };
    }
};

pub const Config = struct {
    max_read: usize = std.math.maxInt(usize),
    max_write: usize = std.math.maxInt(usize),
    read_blocks: usize = 0,
    write_blocks: usize = 0,
    fail_read_after: ?usize = null,
    fail_write_after: ?usize = null,
};

/// Construct one endpoint per direction pair and use one owner for the link.
/// Keep endpoints and pipes at stable addresses. A fault fails the entire link.
pub const Endpoint = struct {
    incoming: *Pipe,
    outgoing: *Pipe,
    config: Config,

    pub fn init(incoming: *Pipe, outgoing: *Pipe, config: Config) Endpoint {
        return .{ .incoming = incoming, .outgoing = outgoing, .config = config };
    }

    pub fn adapter(self: *Endpoint) transport.Adapter {
        return .init(self, &ops);
    }

    const ops: transport.Ops = .{
        .read = read,
        .write = write,
        .shutdown_write = shutdown,
        .close = close,
    };

    fn link_failed(self: *const Endpoint) bool {
        return self.incoming.failed or self.outgoing.failed;
    }

    fn inject_failure(self: *Endpoint) anyerror {
        self.incoming.failed = true;
        self.outgoing.failed = true;
        return error.InjectedFailure;
    }

    fn read(context: *anyopaque, dest: []u8) transport.ReadResult {
        const self: *Endpoint = @ptrCast(@alignCast(context));
        if (self.link_failed()) return .{ .failed = error.InjectedFailure };
        const pipe = self.incoming;
        if (self.config.fail_read_after == 0) return .{ .failed = self.inject_failure() };
        if (self.config.read_blocks > 0) {
            self.config.read_blocks -= 1;
            return .would_block;
        }
        if (pipe.len == 0) return if (pipe.writer_ended) .end_of_stream else .would_block;
        var n = @min(dest.len, pipe.len, pipe.buffer.len - pipe.head, self.config.max_read);
        if (self.config.fail_read_after) |remaining| {
            n = @min(n, remaining);
            self.config.fail_read_after = remaining - n;
        }
        if (n == 0) return .would_block;
        @memcpy(dest[0..n], pipe.buffer[pipe.head..][0..n]);
        const next = pipe.head + n;
        pipe.head = if (next == pipe.buffer.len) 0 else next;
        pipe.len -= n;
        return .{ .progress = n };
    }

    fn write(context: *anyopaque, source: []const u8) transport.WriteResult {
        const self: *Endpoint = @ptrCast(@alignCast(context));
        if (self.link_failed()) return .{ .failed = error.InjectedFailure };
        const pipe = self.outgoing;
        if (pipe.reader_closed) return .{ .failed = error.PeerClosed };
        if (self.config.fail_write_after == 0) return .{ .failed = self.inject_failure() };
        if (self.config.write_blocks > 0) {
            self.config.write_blocks -= 1;
            return .would_block;
        }
        if (pipe.len == pipe.buffer.len) return .would_block;
        const to_end = pipe.buffer.len - pipe.head;
        const tail = if (pipe.len < to_end) pipe.head + pipe.len else pipe.len - to_end;
        var n = @min(source.len, pipe.buffer.len - pipe.len, pipe.buffer.len - tail, self.config.max_write);
        if (self.config.fail_write_after) |remaining| {
            n = @min(n, remaining);
            self.config.fail_write_after = remaining - n;
        }
        if (n == 0) return .would_block;
        @memcpy(pipe.buffer[tail..][0..n], source[0..n]);
        pipe.len += n;
        return .{ .progress = n };
    }

    fn shutdown(context: *anyopaque) transport.ShutdownResult {
        const self: *Endpoint = @ptrCast(@alignCast(context));
        if (self.link_failed()) return .{ .failed = error.InjectedFailure };
        self.outgoing.writer_ended = true;
        return .success;
    }

    fn close(context: *anyopaque) void {
        const self: *Endpoint = @ptrCast(@alignCast(context));
        self.outgoing.writer_ended = true;
        self.incoming.reader_closed = true;
    }
};
