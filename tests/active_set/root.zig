const std = @import("std");
const z = @import("zicomm");
const fixture = @import("fixture.zig");
const model = @import("model.zig");
const scenarios = @import("scenarios.zig");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;
const expectEqualSlices = std.testing.expectEqualSlices;

pub const bench = @import("bench.zig");

test "bounded active set preserves order, payloads, accounting and recovery across the matrix" {
    for (fixture.payload_sizes) |len| {
        for (fixture.capacities) |capacity| {
            var f = try fixture.Fixture.allocate(std.testing.allocator, capacity, len);
            defer f.free(std.testing.allocator);
            for (std.enums.values(fixture.Work), 1..) |work, lifetime| {
                try f.reset(work, lifetime);
                const counts = (try scenarios.run(&f, work, 320, null, &.{})).counts;
                try expectEqual(capacity, counts.observed_peak_active_frames);
                switch (work) {
                    .slow_receiver => {
                        try expect(counts.receiver_stall_count > 0);
                        try expect(counts.capacity_stalls > 0);
                        try expectEqual(320, counts.settled);
                    },
                    .partial => {
                        try expect(counts.short_writes > 0 and counts.partial_feeds > 0);
                        try expect(counts.producer_stall_count > 0 and counts.receiver_stall_count > 0);
                    },
                    .interleaved => if (capacity > 1) {
                        try expect(counts.per_stream_progress_while_held[1] > 0);
                    },
                    .failure => {
                        try expectEqual(160, counts.settled);
                        if (capacity > 1) try expect(counts.failed_committed > 0);
                        try expectEqual(z.session.State.failed, f.tx.state());
                        try expectEqual(z.session.State.failed, f.rx.state());
                    },
                    .cancellation => try expectEqual(320, counts.cancelled),
                    .single => {},
                }
                try f.finish(work);
            }
        }
    }
}

test "rejected operations leave prepared and committed reservations intact" {
    var f = try fixture.Fixture.allocate(std.testing.allocator, 2, 4096);
    defer f.free(std.testing.allocator);
    try f.reset(.interleaved, 1);
    const first = try f.set.prepare(0, f.tx_keys[0], f.payload);
    const slot = try f.set.resolve(first);
    try expectError(error.NoCommittedFrame, slot.writer.settle_handoff());
    try expectError(error.NoAcceptedFrame, slot.reader.settle());
    try expectEqual(model.State.prepared, slot.state);
    try expectEqual(z.egress.State.prepared, slot.writer.state());
    try expectEqual(1, f.set.active);
    const other = try f.set.prepare(1, f.tx_keys[1], f.payload);
    try f.set.cancel(first);
    try expectError(error.StaleHandle, f.set.resolve(first));
    try expectEqual(z.egress.State.idle, slot.writer.state());
    try expectEqual(1, f.set.active);

    const current = try f.set.prepare(0, f.tx_keys[0], f.payload);
    try expectEqual(0, try f.set.commit(current));
    try expectError(error.StaleHandle, f.set.cancel(first));
    try expectError(error.FrameCommitted, f.set.cancel(current));
    try expectError(error.FrameCommitted, f.set.commit(current));
    try expectError(error.IncompleteHandoff, model.Set.handoff(slot));
    try expectError(error.CapacityReached, f.set.prepare(2, f.tx_keys[2], f.payload));
    try expectEqual(2, f.set.active);
    try f.set.cancel(other);
    try expectError(error.SlotBusy, f.set.prepare(2, f.tx_keys[2], f.payload));
    try expectError(error.FrameCommitted, slot.writer.prepare(f.tx_keys[2], @intFromEnum(z.protocol.Kind.data), 0, f.payload));
    try expectEqual(z.egress.State.committed, slot.writer.state());
    try expectEqual(model.State.committed, slot.state);
    try expectEqual(0, slot.cursor.?.offset);
    try expectEqual(1, f.set.active);

    try expect(slot.cursor.?.step(&f.sender) == .progress);
    try expect(slot.cursor.?.complete());
    try model.Set.handoff(slot);
    try expectError(error.NoCommittedFrame, slot.writer.settle_handoff());
    try expectEqual(z.egress.State.idle, slot.writer.state());
    const n = f.receiver.read(&f.scratch).progress;
    try expectEqual(.pending, std.meta.activeTag(slot.reader.feed(f.scratch[0..n]).event));
    try expectError(error.NoAcceptedFrame, slot.reader.settle());
    try expectEqual(0, slot.reader.inspect_pending().?.sequence);
    slot.accepted = try slot.reader.accept_pending();
    slot.state = .accepted;
    try expectError(error.NoPendingFrame, slot.reader.accept_pending());
    try expectError(error.FramePending, slot.reader.finish());
    try expectEqual(.awaiting_settlement, std.meta.activeTag(slot.reader.feed("").event));
    try expectError(error.SlotBusy, f.set.prepare(2, f.tx_keys[2], f.payload));
    try expectEqual(1, f.set.active);
    try expectEqualSlices(u8, f.payload, slot.accepted.?.payload);
    try f.set.settle(slot);
    try expectError(error.NoAcceptedFrame, slot.reader.settle());
    try expectError(error.StaleHandle, f.set.resolve(current));
    try expectEqual(0, f.set.active);
    try f.finish(.interleaved);
}

test "carrier write failure preserves accepted borrow and every committed slot until explicit resolution" {
    var f = try fixture.Fixture.allocate(std.testing.allocator, 4, 4096);
    defer f.free(std.testing.allocator);
    try f.reset(.failure, 1);
    var handles: [4]model.Handle = undefined;
    for (&handles, 0..) |*handle, i| {
        handle.* = try f.set.prepare(i, f.tx_keys[i], f.payload);
        try expectEqual(0, try f.set.commit(handle.*));
    }
    const accepted = try f.set.resolve(handles[0]);
    try expect(accepted.cursor.?.step(&f.sender) == .progress);
    try model.Set.handoff(accepted);
    const n = f.receiver.read(&f.scratch).progress;
    try expectEqual(.pending, std.meta.activeTag(accepted.reader.feed(f.scratch[0..n]).event));
    accepted.accepted = try accepted.reader.accept_pending();
    accepted.state = .accepted;

    const broken = try f.set.resolve(handles[1]);
    f.send_endpoint.config.fail_write_after = 17;
    try expectEqual(17, broken.cursor.?.step(&f.sender).progress);
    try expectEqual(error.InjectedFailure, broken.cursor.?.step(&f.sender).failed);
    try expectEqual(17, broken.cursor.?.offset);
    try expectEqual(error.InjectedFailure, f.receiver.read(&f.scratch).failed);
    try expectEqual(4, f.set.active);
    try expectError(error.CapacityReached, f.set.prepare(4, f.tx_keys[0], f.payload));
    try expectError(error.InvalidAbandonment, f.set.abandon(accepted));

    // The first abandonment must fail TX through core egress. The next
    // coordinators must also resolve their obligations against failed TX.
    try f.set.abandon(broken);
    try f.rx.fail();
    f.set.sealed = true;
    try expectEqual(z.session.State.failed, f.tx.state());
    try expectError(error.Failed, f.tx.commit(f.tx_keys[0]));
    try expectError(error.Failed, f.set.prepare(4, f.tx_keys[0], f.payload));
    try expectEqual(.awaiting_settlement, std.meta.activeTag(accepted.reader.feed("").event));
    try expectEqualSlices(u8, f.payload, accepted.accepted.?.payload);
    try expectError(error.FramePending, accepted.reader.finish());
    for (handles[2..]) |handle| {
        const slot = try f.set.resolve(handle);
        try expectEqual(model.State.committed, slot.state);
        try f.set.abandon(slot);
        try expectEqual(z.egress.State.failed, slot.writer.state());
    }
    try f.set.settle(accepted);
    for (handles) |handle| try expectError(error.StaleHandle, f.set.resolve(handle));
    try expectEqual(0, f.set.active);
    try f.finish(.failure);
}
