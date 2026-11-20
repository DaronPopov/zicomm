const z = @import("zicomm");
const std = @import("std");

pub const Handle = struct { index: usize, generation: u64 };
pub const State = enum { free, prepared, committed, handed_off, accepted };

pub const Slot = struct {
    state: State = .free,
    generation: u64 = 0,
    outbound: z.egress.Storage = .{},
    inbound: z.ingress.Storage = .{},
    writer: *z.egress.Egress = undefined,
    reader: *z.ingress.Ingress = undefined,
    cursor: ?z.transport.WriteCursor = null,
    accepted: ?z.frame.Frame = null,
    admitted_at: std.Io.Timestamp = .zero,
    release_at: usize = 0,
};

/// FIFO reservations follow wire order. Handoff releases the write view,
/// while the reservation lasts until the receive obligation is resolved.
pub const Set = struct {
    slots: []Slot,
    active: usize = 0,
    peak: usize = 0,
    sealed: bool = false,

    pub fn prepare(self: *Set, ordinal: usize, key: z.session.StreamHandle, payload: []const u8) !Handle {
        if (self.sealed) return error.Failed;
        if (self.active == self.slots.len) return error.CapacityReached;
        const index = ordinal % self.slots.len;
        const slot = &self.slots[index];
        if (slot.state != .free) return error.SlotBusy;
        if (slot.generation == std.math.maxInt(u64)) return error.GenerationExhausted;
        try slot.writer.prepare(key, @intFromEnum(z.protocol.Kind.data), 0, payload);
        slot.generation += 1;
        slot.state = .prepared;
        self.active += 1;
        self.peak = @max(self.peak, self.active);
        return .{ .index = index, .generation = slot.generation };
    }

    pub fn resolve(self: *Set, handle: Handle) error{StaleHandle}!*Slot {
        if (handle.index >= self.slots.len) return error.StaleHandle;
        const slot = &self.slots[handle.index];
        if (slot.state == .free or slot.generation != handle.generation) return error.StaleHandle;
        return slot;
    }

    pub fn cancel(self: *Set, handle: Handle) !void {
        const slot = try self.resolve(handle);
        try slot.writer.cancel_prepared();
        self.retire(slot);
    }

    pub fn commit(self: *Set, handle: Handle) !u64 {
        const slot = try self.resolve(handle);
        const committed = try slot.writer.commit_prepared();
        slot.cursor = .init(committed.bytes);
        slot.state = .committed;
        return committed.sequence;
    }

    pub fn handoff(slot: *Slot) !void {
        if (slot.state != .committed or !(slot.cursor orelse return error.NoCommittedFrame).complete())
            return error.IncompleteHandoff;
        slot.cursor = null;
        try slot.writer.settle_handoff();
        slot.state = .handed_off;
    }

    pub fn settle(self: *Set, slot: *Slot) !void {
        if (slot.state != .accepted or slot.accepted == null) return error.NoAcceptedFrame;
        slot.accepted = null;
        try slot.reader.settle();
        self.retire(slot);
    }

    pub fn abandon(self: *Set, slot: *Slot) !void {
        switch (slot.state) {
            .committed => {
                slot.cursor = null;
                try slot.writer.fail_committed();
            },
            // All output borrows were already released. Any unread carrier
            // bytes and partial ingress assembly belong to the failed link.
            .handed_off => {},
            else => return error.InvalidAbandonment,
        }
        self.retire(slot);
    }

    fn retire(self: *Set, slot: *Slot) void {
        slot.state = .free;
        self.active -= 1;
    }
};
