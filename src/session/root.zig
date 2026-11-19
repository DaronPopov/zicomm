const std = @import("std");
const stream = @import("../stream/root.zig");
const frame = @import("../frame/root.zig");
const Metadata = @import("session_slot").Metadata;

pub const State = enum { open, closing, closed, failed };

pub const Error = error{
    InvalidLifetime,
    ReservedStreamId,
    DuplicateStreamId,
    StreamIdNotIncreasing,
    RegistryFull,
    GenerationExhausted,
    StreamNotFound,
    ForeignHandle,
    InvalidSlot,
    StaleHandle,
    StreamNotTerminal,
    StreamsRemain,
    Closing,
    Closed,
    Failed,
    InvalidTransition,
};

/// Local identity. Fields are checked on each use.
pub const StreamHandle = struct {
    scope: usize,
    lifetime: u64,
    slot: usize,
    generation: u64,
};

pub const StreamInfo = struct { id: u32, state: stream.State };

/// Each slot reserves metadata and storage for one stream authority.
pub const Slot = struct {
    metadata: [@sizeOf(Metadata)]u8 align(@alignOf(Metadata)) = undefined,
    backing: stream.Storage = .{},

    fn meta(self: *Slot) *Metadata {
        return @ptrCast(&self.metadata);
    }
};

const Data = struct {
    lifetime: u64,
    slots: []Slot,
    state: State = .open,
    active: usize = 0,
    highest_id: u32 = 0,
};

/// Keep this storage and the slot slice live, stable, and exclusive.
pub const Storage = struct {
    bytes: [@sizeOf(Data)]u8 align(@alignOf(Data)) = undefined,
};

pub const Session = opaque {
    /// Start a session in unused or retired storage. Choose a nonzero lifetime
    /// never reused at this address while handles from that lifetime can exist.
    pub fn init(storage: *Storage, slots: []Slot, lifetime: u64) Error!*Session {
        if (lifetime == 0) return error.InvalidLifetime;
        const self: *Session = @ptrCast(&storage.bytes);
        self.data().* = .{ .lifetime = lifetime, .slots = slots };
        for (slots) |*slot| slot.meta().* = .{};
        return self;
    }

    pub fn state(self: *const Session) State {
        return self.read().state;
    }

    pub fn capacity(self: *const Session) usize {
        return self.read().slots.len;
    }

    pub fn active_count(self: *const Session) usize {
        return self.read().active;
    }

    pub fn admit_stream(self: *Session, id: u32) Error!StreamHandle {
        try self.check_open();
        if (id == 0) return error.ReservedStreamId;

        const inner = self.data();
        var available: ?usize = null;
        var exhausted = false;
        for (inner.slots, 0..) |*slot, index| {
            const meta = slot.meta();
            if (meta.authority) |ptr| {
                const authority: *const stream.Stream = @ptrCast(ptr);
                if (authority.id() == id) return error.DuplicateStreamId;
            } else if (meta.generation == std.math.maxInt(u64)) {
                exhausted = true;
            } else if (available == null) {
                available = index;
            }
        }
        if (id <= inner.highest_id) return error.StreamIdNotIncreasing;
        const index = available orelse return if (exhausted) error.GenerationExhausted else error.RegistryFull;
        const slot = &inner.slots[index];
        const authority = stream.Stream.init(&slot.backing, id) catch return error.ReservedStreamId;
        const meta = slot.meta();
        meta.generation += 1;
        meta.authority = @ptrCast(authority);
        inner.active += 1;
        inner.highest_id = id;
        return self.handle(index, meta.generation);
    }

    /// Resolve a live wire ID to a handle, including during cleanup.
    pub fn find(self: *const Session, id: u32) Error!StreamHandle {
        for (self.read().slots, 0..) |*slot, index| {
            const meta = slot.meta();
            if (meta.authority) |ptr| {
                const authority: *const stream.Stream = @ptrCast(ptr);
                if (authority.id() == id) return self.handle(index, meta.generation);
            }
        }
        return error.StreamNotFound;
    }

    /// Return a value snapshot of the stream identified by a live handle.
    pub fn lookup(self: *const Session, key: StreamHandle) Error!StreamInfo {
        const authority: *const stream.Stream = try self.resolve(key);
        return .{ .id = authority.id(), .state = authority.state() };
    }

    pub fn commit(self: *Session, key: StreamHandle) (Error || stream.Error)!u64 {
        try self.check_open();
        const authority = try self.resolve(key);
        return authority.commit(authority.id());
    }

    pub fn admit_frame(self: *Session, key: StreamHandle, header: frame.Header) (Error || stream.Error)!void {
        try self.check_open();
        try (try self.resolve(key)).admit(header);
    }

    pub fn begin_stream_close(self: *Session, key: StreamHandle) (Error || stream.Error)!void {
        try (try self.resolve(key)).begin_close();
    }

    /// The owner confirms settlement of this stream's external uses.
    pub fn finish_stream_close(self: *Session, key: StreamHandle) (Error || stream.Error)!void {
        try (try self.resolve(key)).finish_close();
    }

    pub fn fail_stream(self: *Session, key: StreamHandle) (Error || stream.Error)!void {
        try (try self.resolve(key)).fail();
    }

    /// The owner confirms no external use of this terminal stream remains.
    pub fn retire_settled(self: *Session, key: StreamHandle) Error!void {
        const meta = try self.resolve_slot(key);
        const authority: *const stream.Stream = @ptrCast(meta.authority.?);
        switch (authority.state()) {
            .closed, .failed => {},
            .open, .closing => return error.StreamNotTerminal,
        }
        meta.authority = null;
        self.data().active -= 1;
    }

    pub fn begin_close(self: *Session) Error!void {
        if (self.state() != .open) return error.InvalidTransition;
        self.data().state = .closing;
    }

    pub fn finish_close(self: *Session) Error!void {
        if (self.state() != .closing) return error.InvalidTransition;
        if (self.active_count() != 0) return error.StreamsRemain;
        self.data().state = .closed;
    }

    pub fn fail(self: *Session) Error!void {
        switch (self.state()) {
            .open, .closing => self.data().state = .failed,
            .closed, .failed => return error.InvalidTransition,
        }
    }

    fn handle(self: *const Session, slot: usize, generation: u64) StreamHandle {
        return .{ .scope = @intFromPtr(self), .lifetime = self.read().lifetime, .slot = slot, .generation = generation };
    }

    fn resolve_slot(self: *const Session, key: StreamHandle) Error!*Metadata {
        const inner = self.read();
        if (key.scope != @intFromPtr(self) or key.lifetime != inner.lifetime) return error.ForeignHandle;
        if (key.slot >= inner.slots.len) return error.InvalidSlot;
        const meta = inner.slots[key.slot].meta();
        if (meta.generation != key.generation or meta.authority == null) return error.StaleHandle;
        return meta;
    }

    fn resolve(self: *const Session, key: StreamHandle) Error!*stream.Stream {
        const meta = try self.resolve_slot(key);
        return @ptrCast(meta.authority.?);
    }

    fn check_open(self: *const Session) Error!void {
        switch (self.state()) {
            .open => {},
            .closing => return error.Closing,
            .closed => return error.Closed,
            .failed => return error.Failed,
        }
    }

    fn read(self: *const Session) *const Data {
        return @ptrCast(@alignCast(self));
    }

    fn data(self: *Session) *Data {
        return @ptrCast(@alignCast(self));
    }
};
