const std = @import("std");
const frame = @import("../frame/root.zig");

const stream_data = @import("stream_data");
const Data = stream_data.Data;

pub const State = stream_data.State;

pub const Error = error{
    ReservedStreamId,
    WrongStream,
    SequenceBehind,
    SequenceGap,
    SequenceExhausted,
    Closing,
    Closed,
    Failed,
    InvalidTransition,
};

/// Caller-owned backing storage. Keep it live and exclusively bound to its
/// Stream, with no direct access to the backing bytes while the stream is live.
pub const Storage = struct {
    bytes: [@sizeOf(Data)]u8 align(@alignOf(Data)) = undefined,
};

/// A single-owner ordering authority with independent send and receive positions.
pub const Stream = opaque {
    /// Start a new stream lifetime in unused storage.
    pub fn init(storage: *Storage, stream_id: u32) Error!*Stream {
        if (stream_id == 0) return error.ReservedStreamId;
        const self: *Stream = @ptrCast(&storage.bytes);
        self.data().* = .{ .id = stream_id };
        return self;
    }

    pub fn id(self: *const Stream) u32 {
        return self.read().id;
    }

    pub fn state(self: *const Stream) State {
        return self.read().state;
    }

    pub fn next_send(self: *const Stream) Error!u64 {
        try self.check_open();
        return self.read().send orelse error.SequenceExhausted;
    }

    pub fn next_recv(self: *const Stream) Error!u64 {
        try self.check_open();
        return self.read().recv orelse error.SequenceExhausted;
    }

    /// Commit a prepared message for the given stream ID. The caller supplies
    /// the assigned sequence to framing. A successful commit cannot be undone.
    pub fn commit(self: *Stream, stream_id: u32) Error!u64 {
        try self.check_open();
        const inner = self.data();
        if (inner.id != stream_id) return error.WrongStream;
        const sequence = inner.send orelse return self.violation(error.SequenceExhausted);
        inner.send = advance(sequence);
        return sequence;
    }

    /// Admit metadata from a structurally validated frame. The payload stays
    /// with its owner.
    pub fn admit(self: *Stream, header: frame.Header) Error!void {
        try self.check_open();
        const inner = self.data();
        if (inner.id != header.stream_id) return error.WrongStream;
        const expected = inner.recv orelse return self.violation(error.SequenceExhausted);
        if (header.sequence < expected) return self.violation(error.SequenceBehind);
        if (header.sequence > expected) return self.violation(error.SequenceGap);
        inner.recv = advance(expected);
    }

    pub fn begin_close(self: *Stream) Error!void {
        if (self.state() != .open) return error.InvalidTransition;
        self.data().state = .closing;
    }

    /// The owner confirms all previously committed or admitted uses have
    /// settled. This transition does not observe external work or delivery.
    pub fn finish_close(self: *Stream) Error!void {
        if (self.state() != .closing) return error.InvalidTransition;
        self.data().state = .closed;
    }

    pub fn fail(self: *Stream) Error!void {
        switch (self.state()) {
            .open, .closing => self.data().state = .failed,
            .closed, .failed => return error.InvalidTransition,
        }
    }

    fn read(self: *const Stream) *const Data {
        return @ptrCast(@alignCast(self));
    }

    fn data(self: *Stream) *Data {
        return @ptrCast(@alignCast(self));
    }

    fn check_open(self: *const Stream) Error!void {
        switch (self.state()) {
            .open => {},
            .closing => return error.Closing,
            .closed => return error.Closed,
            .failed => return error.Failed,
        }
    }

    fn violation(self: *Stream, err: Error) Error {
        self.data().state = .failed;
        return err;
    }

    fn advance(sequence: u64) ?u64 {
        return if (sequence == std.math.maxInt(u64)) null else sequence + 1;
    }
};
