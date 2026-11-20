const frame = @import("../frame/root.zig");
const session = @import("../session/root.zig");
const stream = @import("../stream/root.zig");

pub const Error = frame.Receiver.Error || session.Error || stream.Error || error{
    FramePending,
    NoPendingFrame,
    NoAcceptedFrame,
};

pub const Result = struct {
    consumed: usize,
    event: union(enum) {
        incomplete,
        pending,
        awaiting_settlement,
        failed: Error,
        ended,
    },
};

const Data = struct {
    session: *session.Session,
    receiver: frame.Receiver,
    state: union(enum) {
        receiving,
        pending: struct { value: frame.Frame, handle: session.StreamHandle },
        accepted,
        failed: Error,
        ended,
    } = .receiving,
};

/// Caller-owned backing for one ingress coordinator.
pub const Storage = struct {
    bytes: [@sizeOf(Data)]u8 align(@alignOf(Data)) = undefined,
};

/// Only feed trusted or externally authenticated and integrity-checked bytes.
/// Keep the session and both storage objects live and operate under one owner.
pub const Ingress = opaque {
    pub fn init(storage: *Storage, authority: *session.Session, payload_storage: []u8) *Ingress {
        const self: *Ingress = @ptrCast(&storage.bytes);
        self.data().* = .{ .session = authority, .receiver = .init(payload_storage) };
        return self;
    }

    /// Input must be disjoint from the coordinator and its payload storage.
    pub fn feed(self: *Ingress, input: []const u8) Result {
        const inner = self.data();
        switch (inner.state) {
            .receiving => {},
            .pending => return .{ .consumed = 0, .event = .pending },
            .accepted => return .{ .consumed = 0, .event = .awaiting_settlement },
            .failed => |err| return .{ .consumed = 0, .event = .{ .failed = err } },
            .ended => return .{ .consumed = 0, .event = .ended },
        }

        const result = inner.receiver.feed(input);
        const event: @FieldType(Result, "event") = switch (result.event) {
            .incomplete => .incomplete,
            .complete => |value| pending: {
                const handle = inner.session.find(value.header.stream_id) catch |err| {
                    inner.state = .{ .failed = err };
                    break :pending .{ .failed = err };
                };
                inner.state = .{ .pending = .{ .value = value, .handle = handle } };
                break :pending .pending;
            },
            .failed => |err| failed: {
                inner.state = .{ .failed = err };
                break :failed .{ .failed = err };
            },
            // Only this coordinator operates the receiver. These states are
            // handled before feeding it.
            .awaiting_settlement, .ended => unreachable,
        };
        return .{ .consumed = result.consumed, .event = event };
    }

    pub fn inspect_pending(self: *const Ingress) ?frame.Header {
        const inner: *const Data = @ptrCast(@alignCast(self));
        return switch (inner.state) {
            .pending => |pending| pending.value.header,
            else => null,
        };
    }

    /// Call after reserving consumer capacity. Success is both the sequence
    /// commit and the handoff of the sole accepted payload borrow.
    pub fn accept_pending(self: *Ingress) Error!frame.Frame {
        const inner = self.data();
        const pending = switch (inner.state) {
            .pending => |pending| pending,
            .failed => |err| return err,
            else => return error.NoPendingFrame,
        };
        inner.session.admit_frame(pending.handle, pending.value.header) catch |err| {
            inner.state = .{ .failed = err };
            return err;
        };
        inner.state = .accepted;
        return pending.value;
    }

    /// Abandon an unaccepted frame and stop parsing this ordered carrier.
    /// The owner decides how to fail the connection and session.
    pub fn abandon_pending(self: *Ingress) error{NoPendingFrame}!void {
        const inner = self.data();
        if (inner.state != .pending) return error.NoPendingFrame;
        inner.state = .{ .failed = error.Failed };
    }

    /// Call after all readers of the accepted payload have released it.
    pub fn settle(self: *Ingress) Error!void {
        const inner = self.data();
        if (inner.state != .accepted) return error.NoAcceptedFrame;
        inner.receiver.settle() catch unreachable;
        inner.state = .receiving;
    }

    pub fn finish(self: *Ingress) Error!void {
        const inner = self.data();
        switch (inner.state) {
            .receiving => {},
            .pending, .accepted => return error.FramePending,
            .failed => |err| return err,
            .ended => return,
        }
        inner.receiver.finish() catch |err| {
            inner.state = .{ .failed = err };
            return err;
        };
        inner.state = .ended;
    }

    fn data(self: *Ingress) *Data {
        return @ptrCast(@alignCast(self));
    }
};
