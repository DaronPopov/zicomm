const std = @import("std");
const protocol = @import("../protocol/root.zig");

const magic = "ZCOM";
pub const header_len = 24;
pub const max_payload_len = 64 * 1024;

pub const Header = struct {
    version: protocol.Version,
    kind: protocol.Kind,
    flags: u8,
    stream_id: u32,
    sequence: u64,
    len: u32,
};

/// The payload is borrowed from its owner.
pub const Frame = struct {
    header: Header,
    payload: []const u8,
};

pub const HeaderError = error{
    BadMagic,
    UnsupportedVersion,
    UnknownKind,
    UnsupportedFlags,
    ReservedStreamId,
    PayloadTooLarge,
    LengthOverflow,
    TruncatedHeader,
    OutputTooSmall,
};

pub fn total_len(len: u32) HeaderError!usize {
    if (len > max_payload_len) return error.PayloadTooLarge;
    const payload_len = std.math.cast(usize, len) orelse return error.LengthOverflow;
    return std.math.add(usize, header_len, payload_len) catch error.LengthOverflow;
}

fn validate_header(header: Header) HeaderError!void {
    if (header.version != protocol.v1) return error.UnsupportedVersion;
    if (header.flags != 0) return error.UnsupportedFlags;
    if (header.stream_id == 0) return error.ReservedStreamId;
    _ = try total_len(header.len);
}

pub fn encode_header(out: []u8, header: Header) HeaderError!void {
    try validate_header(header);
    if (out.len < header_len) return error.OutputTooSmall;

    out[0..4].* = magic.*;
    std.mem.writeInt(u16, out[4..6], @intCast(@intFromEnum(header.version)), .big);
    out[6] = @intFromEnum(header.kind);
    out[7] = header.flags;
    std.mem.writeInt(u32, out[8..12], header.stream_id, .big);
    write_sequence(out[0..header_len], header.sequence);
    std.mem.writeInt(u32, out[20..24], header.len, .big);
}

/// Replace the sequence in a previously encoded header.
pub fn write_sequence(header: *[header_len]u8, sequence: u64) void {
    std.mem.writeInt(u64, header[12..20], sequence, .big);
}

pub fn decode_header(buf: []const u8) HeaderError!Header {
    if (buf.len < header_len) return error.TruncatedHeader;
    if (!std.mem.eql(u8, buf[0..4], magic)) return error.BadMagic;

    const version: protocol.Version = @enumFromInt(std.mem.readInt(u16, buf[4..6], .big));
    if (version != protocol.v1) return error.UnsupportedVersion;
    const kind = std.enums.fromInt(protocol.Kind, buf[6]) orelse return error.UnknownKind;
    const header: Header = .{
        .version = version,
        .kind = kind,
        .flags = buf[7],
        .stream_id = std.mem.readInt(u32, buf[8..12], .big),
        .sequence = std.mem.readInt(u64, buf[12..20], .big),
        .len = std.mem.readInt(u32, buf[20..24], .big),
    };
    try validate_header(header);
    return header;
}

/// Assembles one frame at a time under a single mutable owner.
pub const Receiver = struct {
    pub const Error = HeaderError || error{ InsufficientStorage, TruncatedPayload };
    pub const Result = struct {
        consumed: usize,
        event: union(enum) {
            incomplete,
            complete: Frame,
            awaiting_settlement,
            failed: Error,
            ended,
        },
    };

    const State = union(enum) {
        header: usize,
        payload: struct { header: Header, used: usize },
        complete,
        failed: Error,
        ended,
    };

    storage: []u8,
    header_buf: [header_len]u8 = undefined,
    state: State = .{ .header = 0 },

    /// The owner lends exclusive writable storage for the receiver's lifetime
    /// or until reset. Neither the receiver nor storage may be aliased for writes.
    pub fn init(storage: []u8) Receiver {
        return .{ .storage = storage[0..@min(storage.len, max_payload_len)] };
    }

    /// Input must be disjoint from the receiver and its storage. Only the
    /// reported prefix is consumed. A completed frame is returned once.
    pub fn feed(self: *Receiver, input: []const u8) Result {
        var consumed: usize = 0;
        switch (self.state) {
            .complete => return .{ .consumed = 0, .event = .awaiting_settlement },
            .failed => |err| return .{ .consumed = 0, .event = .{ .failed = err } },
            .ended => return .{ .consumed = 0, .event = .ended },
            .payload => {},
            .header => |used| {
                consumed = @min(input.len, header_len - used);
                const end = used + consumed;
                @memcpy(self.header_buf[used..end], input[0..consumed]);
                if (end < header_len) {
                    self.state = .{ .header = end };
                    return .{ .consumed = consumed, .event = .incomplete };
                }

                const header = decode_header(&self.header_buf) catch |err| return self.fail(consumed, err);
                if (header.len > self.storage.len) return self.fail(consumed, error.InsufficientStorage);
                self.state = .{ .payload = .{ .header = header, .used = 0 } };
            },
        }

        const progress = &self.state.payload;
        const len: usize = @intCast(progress.header.len);
        const take = @min(input.len - consumed, len - progress.used);
        const end = progress.used + take;
        @memcpy(self.storage[progress.used..end], input[consumed..][0..take]);
        consumed += take;
        if (end < len) {
            progress.used = end;
            return .{ .consumed = consumed, .event = .incomplete };
        }

        const value: Frame = .{ .header = progress.header, .payload = self.storage[0..len] };
        self.state = .complete;
        return .{ .consumed = consumed, .event = .{ .complete = value } };
    }

    fn fail(self: *Receiver, consumed: usize, err: Error) Result {
        self.state = .{ .failed = err };
        return .{ .consumed = consumed, .event = .{ .failed = err } };
    }

    /// Call only once all consumers have released their views.
    pub fn settle(self: *Receiver) error{NoFrame}!void {
        if (self.state != .complete) return error.NoFrame;
        self.state = .{ .header = 0 };
    }

    /// Declare EOF after feeding all input. Retry after settlement if pending.
    pub fn finish(self: *Receiver) (Error || error{FramePending})!void {
        const err: Error = switch (self.state) {
            .header => |used| if (used == 0) {
                self.state = .ended;
                return;
            } else error.TruncatedHeader,
            .payload => error.TruncatedPayload,
            .complete => return error.FramePending,
            .failed => |err| return err,
            .ended => return,
        };
        self.state = .{ .failed = err };
        return err;
    }

    /// Start at a caller-established frame boundary, possibly with new storage.
    pub fn reset(self: *Receiver, storage: []u8) error{FramePending}!void {
        if (self.state == .complete) return error.FramePending;
        self.* = init(storage);
    }
};
