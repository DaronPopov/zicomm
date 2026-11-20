const std = @import("std");
const z = @import("zicomm");
const shared = @import("../harness/fixtures.zig");
const model = @import("model.zig");
const t = z.transport;

pub const capacities = [_]usize{ 1, 4, 16, 64, 256 };
pub const payload_sizes = [_]usize{ 4096, 16384, z.frame.max_payload_len };
pub const stream_count = 4;
pub const pipe_bytes = 32768;
pub const short_write = 1021;
pub const short_read = 509;

pub const Work = enum {
    single,
    interleaved,
    slow_receiver,
    partial,
    failure,
    cancellation,

    pub fn streams(self: Work) usize {
        return switch (self) {
            .interleaved, .slow_receiver, .failure, .cancellation => stream_count,
            else => 1,
        };
    }
};

pub const Fixture = struct {
    set: model.Set,
    buffers: []u8,
    payload: []u8,
    tx_storage: z.session.Storage = .{},
    rx_storage: z.session.Storage = .{},
    tx_slots: [stream_count]z.session.Slot = undefined,
    rx_slots: [stream_count]z.session.Slot = undefined,
    tx_keys: [stream_count]z.session.StreamHandle = undefined,
    rx_keys: [stream_count]z.session.StreamHandle = undefined,
    tx: *z.session.Session = undefined,
    rx: *z.session.Session = undefined,
    forward_storage: [pipe_bytes]u8 = undefined,
    scratch: [pipe_bytes]u8 = undefined,
    forward: t.memory.Pipe = undefined,
    reverse: t.memory.Pipe = undefined,
    send_endpoint: t.memory.Endpoint = undefined,
    recv_endpoint: t.memory.Endpoint = undefined,
    sender: t.Adapter = undefined,
    receiver: t.Adapter = undefined,

    pub fn allocate(allocator: std.mem.Allocator, capacity: usize, len: usize) !Fixture {
        const slots = try allocator.alloc(model.Slot, capacity);
        errdefer allocator.free(slots);
        const buffers = try allocator.alloc(u8, capacity * (2 * len + z.frame.header_len) + len);
        // Prefault fixture buffers and provide a deterministic payload tail.
        @memset(buffers, 0);
        const payload = buffers[buffers.len - len ..];
        var rng = std.Random.DefaultPrng.init(shared.seed);
        rng.random().bytes(payload);
        for (slots) |*slot| slot.* = .{};
        return .{ .set = .{ .slots = slots }, .buffers = buffers, .payload = payload };
    }

    pub fn free(self: *Fixture, allocator: std.mem.Allocator) void {
        allocator.free(self.buffers);
        allocator.free(self.set.slots);
    }

    pub fn allocatedBytes(self: *const Fixture) usize {
        return @sizeOf(Fixture) + self.buffers.len + self.set.slots.len * @sizeOf(model.Slot);
    }

    /// Initialize only after the fixture has reached its stable address.
    pub fn reset(self: *Fixture, work: Work, lifetime: u64) !void {
        if (self.set.active != 0) return error.OutstandingFrames;
        self.set.peak = 0;
        self.set.sealed = false;
        const streams = work.streams();
        self.tx = try z.session.Session.init(&self.tx_storage, self.tx_slots[0..streams], lifetime);
        self.rx = try z.session.Session.init(&self.rx_storage, self.rx_slots[0..streams], lifetime);
        for (0..streams) |i| {
            self.tx_keys[i] = try self.tx.admit_stream(@intCast(i + 1));
            self.rx_keys[i] = try self.rx.admit_stream(@intCast(i + 1));
        }
        const len = self.payload.len;
        const wire = len + z.frame.header_len;
        for (self.set.slots, 0..) |*slot, i| {
            slot.writer = z.egress.Egress.init(&slot.outbound, self.tx, self.buffers[i * (wire + len) ..][0..wire]);
            slot.reader = z.ingress.Ingress.init(&slot.inbound, self.rx, self.buffers[i * (wire + len) + wire ..][0..len]);
        }
        @memset(&self.forward_storage, 0);
        @memset(&self.scratch, 0);
        self.forward = .init(&self.forward_storage);
        self.reverse = .init(&.{});
        self.send_endpoint = .init(&self.reverse, &self.forward, .{
            .max_write = if (work == .partial) short_write else pipe_bytes,
        });
        self.recv_endpoint = .init(&self.forward, &self.reverse, .{
            .max_read = if (work == .partial) short_read else pipe_bytes,
        });
        self.sender = self.send_endpoint.adapter();
        self.receiver = self.recv_endpoint.adapter();
    }

    pub fn finish(self: *Fixture, work: Work) !void {
        if (self.set.active != 0) return error.OutstandingFrames;
        if (work != .failure) {
            if (self.sender.shutdown_write() != .success or self.receiver.read(&self.scratch) != .end_of_stream)
                return error.BadShutdown;
            for (self.set.slots) |*slot| try slot.reader.finish();
        }
        self.sender.close();
        self.receiver.close();
        for (self.tx_keys[0..work.streams()], self.rx_keys[0..work.streams()]) |tx_key, rx_key| {
            if (work == .failure) {
                try self.tx.fail_stream(tx_key);
                try self.rx.fail_stream(rx_key);
                try self.tx.retire_settled(tx_key);
                try self.rx.retire_settled(rx_key);
            } else {
                try shared.close_stream(self.tx, tx_key);
                try shared.close_stream(self.rx, rx_key);
            }
            if (self.tx.lookup(tx_key) != error.StaleHandle or self.rx.lookup(rx_key) != error.StaleHandle)
                return error.HandleSurvivedRetirement;
        }
        if (work != .failure) {
            try self.tx.begin_close();
            try self.tx.finish_close();
            try self.rx.begin_close();
            try self.rx.finish_close();
        }
    }
};
