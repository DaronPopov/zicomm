const std = @import("std");
const z = @import("zicomm");
const builtin = @import("builtin");
const features = @import("abi_features");

const Status = enum(i32) {
    ok = 0,
    invalid_argument = 1,
    invalid_state = 2,
    capacity = 3,
    stale_handle = 4,
    foreign_handle = 5,
    sequence = 6,
    frame = 7,
    unsupported = 8,
    would_block = 9,
    eof = 10,
    transport = 11,
    authentication = 12,
    internal = 13,
    not_found = 14,
    exhausted = 15,
    conflict = 16,
};

fn status(err: anyerror) Status {
    return switch (err) {
        error.InvalidLifetime, error.InvalidSlot, error.OverlappingBuffers => .invalid_argument,
        error.RegistryFull, error.OutputTooSmall, error.InsufficientStorage => .capacity,
        error.StaleHandle => .stale_handle,
        error.ForeignHandle => .foreign_handle,
        error.SequenceBehind, error.SequenceGap, error.WrongStream => .sequence,
        error.SequenceExhausted, error.GenerationExhausted => .exhausted,
        error.UnsupportedVersion, error.BadMagic, error.UnknownKind, error.UnsupportedFlags, error.PayloadTooLarge, error.LengthOverflow, error.TruncatedHeader, error.TruncatedPayload, error.TrailingBytes, error.PayloadLengthMismatch, error.ReservedStreamId => .frame,
        error.StreamNotFound => .not_found,
        error.DuplicateStreamId, error.StreamIdNotIncreasing => .conflict,
        error.StreamNotTerminal, error.StreamsRemain, error.Closing, error.Closed, error.Failed, error.InvalidTransition, error.FramePending, error.NoPendingFrame, error.NoAcceptedFrame, error.FramePrepared, error.FrameCommitted, error.NoPreparedFrame, error.NoCommittedFrame => .invalid_state,
        else => .internal,
    };
}

const Requirement = extern struct { size: usize, alignment: usize };
const Header = extern struct {
    sequence: u64,
    stream_id: u32,
    payload_len: u32,
    version: u16,
    kind: u8,
    flags: u8,
    reserved: u32 = 0,

    fn from(value: z.frame.Header) Header {
        return .{
            .sequence = value.sequence,
            .stream_id = value.stream_id,
            .payload_len = value.len,
            .version = @intCast(@intFromEnum(value.version)),
            .kind = @intFromEnum(value.kind),
            .flags = value.flags,
        };
    }

    fn zig(self: Header) !z.frame.Header {
        if (self.reserved != 0) return error.UnsupportedFlags;
        return .{
            .sequence = self.sequence,
            .stream_id = self.stream_id,
            .len = self.payload_len,
            .version = @enumFromInt(self.version),
            .kind = std.enums.fromInt(z.protocol.Kind, self.kind) orelse return error.UnknownKind,
            .flags = self.flags,
        };
    }
};
const Bytes = extern struct {
    data: ?[*]const u8,
    len: usize,

    fn from(bytes: []const u8) Bytes {
        return .{ .data = if (bytes.len == 0) null else bytes.ptr, .len = bytes.len };
    }
};
const Frame = extern struct { header: Header, payload: Bytes };
const Commit = extern struct { sequence: u64, bytes: Bytes };
const Key = extern struct {
    opaque_words: [4]u64,

    fn from(key: z.session.StreamHandle) Key {
        return .{ .opaque_words = .{ key.scope, key.lifetime, key.slot, key.generation } };
    }

    fn zig(self: Key) ?z.session.StreamHandle {
        const words = self.opaque_words;
        return .{
            .scope = std.math.cast(usize, words[0]) orelse return null,
            .lifetime = words[1],
            .slot = std.math.cast(usize, words[2]) orelse return null,
            .generation = words[3],
        };
    }
};
const Info = extern struct { id: u32, state: u32 };

const Region = struct {
    start: usize = 0,
    len: usize = 0,

    fn init(ptr: anytype, len: usize) ?Region {
        if (len == 0) return .{};
        const start = if (ptr) |p| @intFromPtr(p) else return null;
        _ = std.math.add(usize, start, len) catch return null;
        return .{ .start = start, .len = len };
    }

    fn overlaps(a: Region, b: Region) bool {
        return a.len != 0 and b.len != 0 and a.start < b.start + b.len and b.start < a.start + a.len;
    }
};
const Binding = struct {
    backing: Region = .{},
    buffer: Region = .{},

    fn overlaps(self: Binding, region: Region) bool {
        return self.backing.overlaps(region) or self.buffer.overlaps(region);
    }
};

const Session = struct {
    storage: z.session.Storage = .{},
    engine: *z.session.Session,
    memory: Region,
    ingress: Binding = .{},
    egress: Binding = .{},
    inbound_id: ?u32 = null,
    outbound_key: ?Key = null,

    fn overlaps(self: *const Session, region: Region) bool {
        return self.memory.overlaps(region) or self.ingress.overlaps(region) or self.egress.overlaps(region);
    }
};
const Ingress = struct {
    storage: z.ingress.Storage = .{},
    engine: *z.ingress.Ingress,
    session: *Session,
    state: u32 = receiving,
    failure: Status = .ok,
};
const Egress = struct {
    storage: z.egress.Storage = .{},
    engine: *z.egress.Egress,
    session: *Session,
    prepared: Key,
};
const receiving: u32 = 0;
const pending: u32 = 1;
const accepted: u32 = 2;
const failed: u32 = 3;
const ended: u32 = 4;

fn fit(comptime T: type, memory: ?[*]u8, len: usize, required: usize) ?*T {
    const region = Region.init(memory, len) orelse return null;
    if (region.start == 0 or region.start % @alignOf(T) != 0 or len < required) return null;
    return @ptrFromInt(region.start);
}

fn buffer(ptr: ?[*]u8, len: usize) ?[]u8 {
    _ = Region.init(ptr, len) orelse return null;
    return if (len == 0) &.{} else ptr.?[0..len];
}

fn input(ptr: ?[*]const u8, len: usize) ?[]const u8 {
    _ = Region.init(ptr, len) orelse return null;
    return if (len == 0) &.{} else ptr.?[0..len];
}

fn binding(session: *Session, memory: Region, bytes: Region) ?Binding {
    if (session.overlaps(memory) or session.overlaps(bytes) or memory.overlaps(bytes)) return null;
    return .{ .backing = memory, .buffer = bytes };
}

export fn zicomm_abi_version() u32 {
    return 0x01000000;
}

export fn zicomm_frame_size(payload_len: u32, out: ?*usize) Status {
    const size = out orelse return .invalid_argument;
    size.* = z.frame.total_len(payload_len) catch |err| return status(err);
    return .ok;
}

export fn zicomm_frame_validate(header: ?*const Header) Status {
    const value = (header orelse return .invalid_argument).zig() catch |err| return status(err);
    var scratch: [z.frame.header_len]u8 = undefined;
    z.frame.encode_header(&scratch, value) catch |err| return status(err);
    return .ok;
}

export fn zicomm_frame_encode(header: ?*const Header, data: ?[*]const u8, len: usize, dest: ?[*]u8, capacity: usize, written: ?*usize) Status {
    const out = written orelse return .invalid_argument;
    const value = (header orelse return .invalid_argument).zig() catch |err| return status(err);
    const payload = input(data, len) orelse return .invalid_argument;
    const bytes = buffer(dest, capacity) orelse return .invalid_argument;
    const result = z.codec.encode(bytes, .{ .header = value, .payload = payload }) catch |err| return status(err);
    out.* = result.len;
    return .ok;
}

export fn zicomm_frame_decode(data: ?[*]const u8, len: usize, out: ?*Frame) Status {
    const result = out orelse return .invalid_argument;
    const bytes = input(data, len) orelse return .invalid_argument;
    const value = z.codec.decode(bytes) catch |err| return status(err);
    result.* = .{ .header = .from(value.header), .payload = .from(value.payload) };
    return .ok;
}

const slot_offset = std.mem.alignForward(usize, @sizeOf(Session), @alignOf(z.session.Slot));
const session_alignment = @max(@alignOf(Session), @alignOf(z.session.Slot));

fn session_size(slots: u32) ?usize {
    const bytes = std.math.mul(usize, slots, @sizeOf(z.session.Slot)) catch return null;
    return std.math.add(usize, slot_offset, bytes) catch null;
}

export fn zicomm_session_requirements(slots: u32, out: ?*Requirement) Status {
    const result = out orelse return .invalid_argument;
    result.* = .{ .size = session_size(slots) orelse return .capacity, .alignment = session_alignment };
    return .ok;
}

export fn zicomm_session_init(memory: ?[*]u8, len: usize, slots: u32, lifetime: u64, out: ?**Session) Status {
    const result = out orelse return .invalid_argument;
    const required = session_size(slots) orelse return .capacity;
    if (lifetime == 0 or memory == null) return .invalid_argument;
    if (len < required) return .capacity;
    const self = fit(Session, memory, len, required) orelse return .invalid_argument;
    if (@intFromPtr(self) % session_alignment != 0) return .invalid_argument;
    const base: [*]z.session.Slot = @ptrFromInt(@intFromPtr(self) + slot_offset);
    self.storage = .{};
    const engine = z.session.Session.init(&self.storage, base[0..slots], lifetime) catch |err| return status(err);
    self.engine = engine;
    self.memory = Region.init(memory, required).?;
    self.ingress = .{};
    self.egress = .{};
    self.inbound_id = null;
    self.outbound_key = null;
    result.* = self;
    return .ok;
}

export fn zicomm_session_state(object: ?*Session, out: ?*u32) Status {
    const self = object orelse return .invalid_argument;
    (out orelse return .invalid_argument).* = state(self.engine.state());
    return .ok;
}

fn state(value: anytype) u32 {
    return switch (value) {
        .open => 0,
        .closing => 1,
        .closed => 2,
        .failed => 3,
    };
}

export fn zicomm_session_release(object: ?*Session) Status {
    const self = object orelse return .invalid_argument;
    if (self.ingress.backing.len != 0 or self.egress.backing.len != 0 or self.engine.active_count() != 0) return .invalid_state;
    if (self.engine.state() != .closed and self.engine.state() != .failed) return .invalid_state;
    return .ok;
}

export fn zicomm_stream_open(object: ?*Session, id: u32, out: ?*Key) Status {
    const self = object orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    if (id == 0) return .invalid_argument;
    result.* = .from(self.engine.admit_stream(id) catch |err| return status(err));
    return .ok;
}

export fn zicomm_stream_find(object: ?*Session, id: u32, out: ?*Key) Status {
    const self = object orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    result.* = .from(self.engine.find(id) catch |err| return status(err));
    return .ok;
}

export fn zicomm_stream_lookup(object: ?*Session, key: ?*const Key, out: ?*Info) Status {
    const self = object orelse return .invalid_argument;
    const handle = (key orelse return .invalid_argument).zig() orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    const value = self.engine.lookup(handle) catch |err| return status(err);
    result.* = .{ .id = value.id, .state = state(value.state) };
    return .ok;
}

export fn zicomm_ingress_requirements(out: ?*Requirement) Status {
    return requirements(Ingress, out);
}

export fn zicomm_egress_requirements(out: ?*Requirement) Status {
    return requirements(Egress, out);
}

fn requirements(comptime T: type, out: ?*Requirement) Status {
    (out orelse return .invalid_argument).* = .{ .size = @sizeOf(T), .alignment = @alignOf(T) };
    return .ok;
}

export fn zicomm_ingress_init(object: ?*Session, memory: ?[*]u8, len: usize, bytes: ?[*]u8, capacity: usize, out: ?**Ingress) Status {
    const self = object orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    if (self.ingress.backing.len != 0 or self.engine.state() != .open) return .invalid_state;
    if (len < @sizeOf(Ingress)) return .capacity;
    const coordinator = fit(Ingress, memory, len, @sizeOf(Ingress)) orelse return .invalid_argument;
    const scratch = buffer(bytes, capacity) orelse return .invalid_argument;
    const lease = binding(self, Region.init(memory, @sizeOf(Ingress)).?, Region.init(bytes, capacity).?) orelse return .invalid_argument;
    coordinator.storage = .{};
    const engine = z.ingress.Ingress.init(&coordinator.storage, self.engine, scratch);
    coordinator.engine = engine;
    coordinator.session = self;
    coordinator.state = receiving;
    coordinator.failure = .ok;
    self.ingress = lease;
    result.* = coordinator;
    return .ok;
}

export fn zicomm_egress_init(object: ?*Session, memory: ?[*]u8, len: usize, bytes: ?[*]u8, capacity: usize, out: ?**Egress) Status {
    const self = object orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    if (self.egress.backing.len != 0 or self.engine.state() != .open) return .invalid_state;
    if (len < @sizeOf(Egress)) return .capacity;
    const coordinator = fit(Egress, memory, len, @sizeOf(Egress)) orelse return .invalid_argument;
    const scratch = buffer(bytes, capacity) orelse return .invalid_argument;
    const lease = binding(self, Region.init(memory, @sizeOf(Egress)).?, Region.init(bytes, capacity).?) orelse return .invalid_argument;
    coordinator.storage = .{};
    const engine = z.egress.Egress.init(&coordinator.storage, self.engine, scratch);
    coordinator.engine = engine;
    coordinator.session = self;
    self.egress = lease;
    result.* = coordinator;
    return .ok;
}

export fn zicomm_ingress_feed(object: ?*Ingress, data: ?[*]const u8, len: usize, consumed: ?*usize, event: ?*u32) Status {
    const self = object orelse return .invalid_argument;
    const count = consumed orelse return .invalid_argument;
    const next = event orelse return .invalid_argument;
    const bytes = input(data, len) orelse return .invalid_argument;
    if (self.session.ingress.overlaps(Region.init(data, len).?)) return .invalid_argument;
    const result = self.engine.feed(bytes);
    count.* = result.consumed;
    return switch (result.event) {
        .incomplete => event_status(next, receiving, .ok),
        .pending => blk: {
            self.state = pending;
            self.session.inbound_id = self.engine.inspect_pending().?.stream_id;
            break :blk event_status(next, pending, .ok);
        },
        .awaiting_settlement => event_status(next, accepted, .would_block),
        .ended => event_status(next, ended, .eof),
        .failed => |err| blk: {
            self.state = failed;
            self.failure = status(err);
            break :blk event_status(next, failed, self.failure);
        },
    };
}

fn event_status(out: *u32, value: u32, result: Status) Status {
    out.* = value;
    return result;
}

export fn zicomm_ingress_state(object: ?*Ingress, out: ?*u32, failure: ?*Status) Status {
    const self = object orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    (failure orelse return .invalid_argument).* = self.failure;
    result.* = self.state;
    return .ok;
}

export fn zicomm_ingress_inspect(object: ?*Ingress, out: ?*Header) Status {
    const self = object orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    if (self.state == failed) return self.failure;
    result.* = .from(self.engine.inspect_pending() orelse return .invalid_state);
    return .ok;
}

export fn zicomm_ingress_accept(object: ?*Ingress, out: ?*Frame) Status {
    const self = object orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    if (self.state == failed) return self.failure;
    if (self.state != pending) return .invalid_state;
    const value = self.engine.accept_pending() catch |err| {
        self.state = failed;
        self.session.inbound_id = null;
        self.failure = status(err);
        return self.failure;
    };
    self.state = accepted;
    result.* = .{ .header = .from(value.header), .payload = .from(value.payload) };
    return .ok;
}

export fn zicomm_ingress_settle(object: ?*Ingress) Status {
    const self = object orelse return .invalid_argument;
    self.engine.settle() catch |err| return status(err);
    self.state = receiving;
    self.session.inbound_id = null;
    return .ok;
}

export fn zicomm_ingress_finish(object: ?*Ingress) Status {
    const self = object orelse return .invalid_argument;
    self.engine.finish() catch |err| {
        if (err == error.FramePending) return .would_block;
        self.state = failed;
        self.failure = status(err);
        return self.failure;
    };
    self.state = ended;
    return .ok;
}

export fn zicomm_ingress_release(object: ?*Ingress) Status {
    const self = object orelse return .invalid_argument;
    if (self.state == accepted) return .invalid_state;
    if (self.session.ingress.backing.start != @intFromPtr(self)) return .invalid_state;
    self.session.ingress = .{};
    self.session.inbound_id = null;
    return .ok;
}

export fn zicomm_egress_prepare(object: ?*Egress, key: ?*const Key, kind: u8, flags: u8, data: ?[*]const u8, len: usize) Status {
    const self = object orelse return .invalid_argument;
    const handle = (key orelse return .invalid_argument).zig() orelse return .invalid_argument;
    const bytes = input(data, len) orelse return .invalid_argument;
    if (self.session.egress.overlaps(Region.init(data, len).?)) return .invalid_argument;
    self.engine.prepare(handle, kind, flags, bytes) catch |err| return status(err);
    self.prepared = .from(handle);
    return .ok;
}

export fn zicomm_egress_commit(object: ?*Egress, out: ?*Commit) Status {
    const self = object orelse return .invalid_argument;
    const result = out orelse return .invalid_argument;
    const value = self.engine.commit_prepared() catch |err| return status(err);
    self.session.outbound_key = self.prepared;
    result.* = .{ .sequence = value.sequence, .bytes = .from(value.bytes) };
    return .ok;
}

export fn zicomm_egress_release(object: ?*Egress) Status {
    const self = object orelse return .invalid_argument;
    switch (self.engine.state()) {
        .idle, .failed => {},
        .prepared, .committed => return .invalid_state,
    }
    if (self.session.egress.backing.start != @intFromPtr(self)) return .invalid_state;
    self.session.egress = .{};
    return .ok;
}

export fn zicomm_transport_capabilities(kind: u32, out: ?*u32) Status {
    const result = out orelse return .invalid_argument;
    const ordered = 1;
    const duplex = 2;
    const shutdown = 4;
    const authentication = 8;
    const integrity = 16;
    const backpressure = 32;
    const platform = 64;
    const enabled = 128;
    const base = ordered | duplex | backpressure;
    const secured = authentication | integrity;
    const linux = builtin.os.tag == .linux;
    const websocket = linux or builtin.os.tag == .macos;
    result.* = switch (kind) {
        0 => base | shutdown | platform | enabled,
        1, 2 => base | shutdown | (if (linux) @as(u32, platform) else 0) | (if (features.native) @as(u32, enabled) else 0),
        3, 4 => base | shutdown | secured | (if (linux) @as(u32, platform) else 0) | (if (if (kind == 3) features.tls else features.http2) @as(u32, enabled) else 0),
        5, 6 => base | (if (kind == 6) @as(u32, secured) else 0) | (if (websocket) @as(u32, platform) else 0) | (if (features.websocket) @as(u32, enabled) else 0),
        else => return .unsupported,
    };
    return .ok;
}

export fn zicomm_session_begin_close(object: ?*Session) Status {
    const self = object orelse return .invalid_argument;
    self.engine.begin_close() catch |err| return status(err);
    return .ok;
}

export fn zicomm_session_finish_close(object: ?*Session) Status {
    const self = object orelse return .invalid_argument;
    self.engine.finish_close() catch |err| return status(err);
    return .ok;
}

export fn zicomm_session_fail(object: ?*Session) Status {
    const self = object orelse return .invalid_argument;
    self.engine.fail() catch |err| return status(err);
    return .ok;
}

export fn zicomm_stream_begin_close(object: ?*Session, key: ?*const Key) Status {
    const self = object orelse return .invalid_argument;
    const handle = (key orelse return .invalid_argument).zig() orelse return .invalid_argument;
    self.engine.begin_stream_close(handle) catch |err| return status(err);
    return .ok;
}

export fn zicomm_stream_finish_close(object: ?*Session, key: ?*const Key) Status {
    const self = object orelse return .invalid_argument;
    const handle = (key orelse return .invalid_argument).zig() orelse return .invalid_argument;
    guard_stream(self, handle) catch |err| return status(err);
    self.engine.finish_stream_close(handle) catch |err| return status(err);
    return .ok;
}

export fn zicomm_stream_fail(object: ?*Session, key: ?*const Key) Status {
    const self = object orelse return .invalid_argument;
    const handle = (key orelse return .invalid_argument).zig() orelse return .invalid_argument;
    self.engine.fail_stream(handle) catch |err| return status(err);
    return .ok;
}

fn guard_stream(self: *Session, handle: z.session.StreamHandle) !void {
    if (self.outbound_key) |key| {
        if (std.mem.eql(u64, &key.opaque_words, &Key.from(handle).opaque_words))
            return error.StreamNotTerminal;
    }
    if (self.inbound_id) |id| {
        const info = try self.engine.lookup(handle);
        if (id == info.id) return error.StreamNotTerminal;
    }
}

export fn zicomm_stream_retire(object: ?*Session, key: ?*const Key) Status {
    const self = object orelse return .invalid_argument;
    const handle = (key orelse return .invalid_argument).zig() orelse return .invalid_argument;
    guard_stream(self, handle) catch |err| return status(err);
    self.engine.retire_settled(handle) catch |err| return status(err);
    return .ok;
}

export fn zicomm_egress_cancel(object: ?*Egress) Status {
    const self = object orelse return .invalid_argument;
    self.engine.cancel_prepared() catch |err| return status(err);
    return .ok;
}

export fn zicomm_egress_settle(object: ?*Egress) Status {
    const self = object orelse return .invalid_argument;
    self.engine.settle_handoff() catch |err| return status(err);
    self.session.outbound_key = null;
    return .ok;
}

export fn zicomm_egress_fail(object: ?*Egress) Status {
    const self = object orelse return .invalid_argument;
    self.engine.fail_committed() catch |err| return status(err);
    self.session.outbound_key = null;
    return .ok;
}
