const std = @import("std");
const codec = @import("../codec/root.zig");
const frame = @import("../frame/root.zig");
const protocol = @import("../protocol/root.zig");
const session = @import("../session/root.zig");
const stream = @import("../stream/root.zig");

pub const Error = codec.Error || session.Error || stream.Error || error{
    FramePrepared,
    FrameCommitted,
    NoPreparedFrame,
    NoCommittedFrame,
};

pub const State = enum { idle, prepared, committed, failed };

pub const Committed = struct {
    sequence: u64,
    bytes: []const u8,
};

const Data = struct {
    session: *session.Session,
    output: []u8,
    state: union(State) {
        idle,
        prepared: struct { handle: session.StreamHandle, bytes: []u8 },
        committed: session.StreamHandle,
        failed,
    } = .idle,
};

pub const Storage = struct {
    bytes: [@sizeOf(Data)]u8 align(@alignOf(Data)) = undefined,
};

/// One owner operates the coordinator and session and keeps both backing
/// allocations and the output buffer live for all outstanding uses.
pub const Egress = opaque {
    /// Initialize unused or retired, disjoint backing and output storage.
    pub fn init(storage: *Storage, authority: *session.Session, output: []u8) *Egress {
        const self: *Egress = @ptrCast(&storage.bytes);
        self.data().* = .{ .session = authority, .output = output };
        return self;
    }

    pub fn state(self: *const Egress) State {
        const inner: *const Data = @ptrCast(@alignCast(self));
        return inner.state;
    }

    /// Stage one frame. The producer retains ownership of the input payload
    /// and can reuse it when prepare returns.
    pub fn prepare(self: *Egress, handle: session.StreamHandle, kind: u8, flags: u8, payload: []const u8) Error!void {
        const inner = self.data();
        switch (inner.state) {
            .idle => {},
            .prepared => return error.FramePrepared,
            .committed => return error.FrameCommitted,
            .failed => return error.Failed,
        }
        const info = try inner.session.lookup(handle);
        const tag = std.enums.fromInt(protocol.Kind, kind) orelse return error.UnknownKind;
        if (payload.len > frame.max_payload_len) return error.PayloadTooLarge;
        const bytes = try codec.encode(inner.output, .{
            .header = .{
                .version = protocol.v1,
                .kind = tag,
                .flags = flags,
                .stream_id = info.id,
                .sequence = 0,
                .len = @intCast(payload.len),
            },
            .payload = payload,
        });
        inner.state = .{ .prepared = .{ .handle = handle, .bytes = bytes } };
    }

    pub fn cancel_prepared(self: *Egress) Error!void {
        const inner = self.data();
        switch (inner.state) {
            .prepared => inner.state = .idle,
            .committed => return error.FrameCommitted,
            .idle => return error.NoPreparedFrame,
            .failed => return error.Failed,
        }
    }

    /// Failed commitment retains the unpublished preparation for cancellation.
    /// Successful commitment creates a delivery obligation and a read-only view.
    pub fn commit_prepared(self: *Egress) Error!Committed {
        const inner = self.data();
        const prepared = switch (inner.state) {
            .prepared => |value| value,
            .committed => return error.FrameCommitted,
            .idle => return error.NoPreparedFrame,
            .failed => return error.Failed,
        };
        const header = prepared.bytes[0..frame.header_len];
        const seq = try inner.session.commit(prepared.handle);
        frame.write_sequence(header, seq);
        inner.state = .{ .committed = prepared.handle };
        return .{ .sequence = seq, .bytes = prepared.bytes };
    }

    /// Confirm complete handoff and release of all borrows.
    pub fn settle_handoff(self: *Egress) Error!void {
        const inner = self.data();
        if (inner.state != .committed) return error.NoCommittedFrame;
        inner.state = .idle;
    }

    /// Abandon delivery explicitly after releasing every borrow. An incomplete
    /// write can invalidate the ordered byte stream for the whole session.
    pub fn fail_committed(self: *Egress) Error!void {
        const inner = self.data();
        if (inner.state != .committed) return error.NoCommittedFrame;
        _ = try inner.session.lookup(inner.state.committed);
        if (inner.session.state() != .failed) try inner.session.fail();
        inner.state = .failed;
    }

    fn data(self: *Egress) *Data {
        return @ptrCast(@alignCast(self));
    }
};
