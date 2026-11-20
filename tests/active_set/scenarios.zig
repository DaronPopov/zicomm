const std = @import("std");
const z = @import("zicomm");
const fixture = @import("fixture.zig");
const model = @import("model.zig");
const verify = @import("verify.zig");
const metrics = @import("../harness/metrics.zig");
const clock = std.Io.Clock.awake;

pub const Result = struct {
    elapsed_ns: u64 = 0,
    cpu_time_ns: ?u64 = null,
    p50_frame_latency_ns: ?u64 = null,
    p99_frame_latency_ns: ?u64 = null,
    counts: Counts = .{},
};

pub const Counts = struct {
    committed: usize = 0,
    handed_off: usize = 0,
    accepted: usize = 0,
    settled: usize = 0,
    cancelled: usize = 0,
    failed_committed: usize = 0,
    failed_after_handoff: usize = 0,
    accepted_at_failure: usize = 0,
    observed_peak_active_frames: usize = 0,
    observed_peak_active_bytes: usize = 0,
    peak_committed_frames: usize = 0,
    peak_awaiting_settlement: usize = 0,
    peak_buffered_bytes: usize = 0,
    scheduler_ticks: usize = 0,
    productive_write_calls: usize = 0,
    productive_read_calls: usize = 0,
    written_bytes: usize = 0,
    read_bytes: usize = 0,
    producer_stall_count: usize = 0,
    capacity_stalls: usize = 0,
    receiver_stall_count: usize = 0,
    short_writes: usize = 0,
    partial_feeds: usize = 0,
    per_stream_frame_counts: [fixture.stream_count]usize = @splat(0),
    per_stream_progress_while_held: [fixture.stream_count]usize = @splat(0),
    checksum: u64 = 0,
};

/// A tick fills available admission slots, moves at most one write prefix
/// and one carrier read, consumes the full read suffix, then retires FIFO.
pub fn run(f: *fixture.Fixture, work: fixture.Work, frames: usize, io: ?std.Io, latencies: []u64) !Result {
    var result: Result = .{};
    const counts = &result.counts;
    const streams = work.streams();
    const len = f.payload.len;
    const wire = len + z.frame.header_len;
    const capacity = f.set.slots.len;
    const fault_prefix = frames / 2;
    const delivered = if (work == .failure) fault_prefix else frames;
    if (io != null and latencies.len < delivered) return error.InsufficientSamples;
    if (work == .failure) f.recv_endpoint.config.fail_read_after = fault_prefix * wire + wire / 2;

    var read = z.transport.ReadCursor.init(&f.scratch);
    var retired: usize = 0;
    var failed = false;
    const cpu = std.Io.Clock.cpu_thread;
    const cpu_start = if (io) |i| if (cpu.resolution(i)) |resolution|
        if (resolution.nanoseconds > 0) cpu.now(i) else null
    else |_|
        null else null;
    const began = if (io) |i| clock.now(i) else std.Io.Timestamp.zero;
    // Ring wraps can add one short step per slice. The budget also covers
    // deliberate pauses and FIFO retention, even with one active slot.
    const budget = frames * (wire / fixture.short_read + 64);
    for (0..budget) |tick| {
        counts.scheduler_ticks += 1;
        if (counts.committed < frames and f.set.active == capacity) counts.capacity_stalls += 1;
        while (counts.committed < frames and f.set.active < capacity) {
            const ordinal = counts.committed;
            const key = f.tx_keys[ordinal % streams];
            const admitted_at = if (io) |i| clock.now(i) else std.Io.Timestamp.zero;
            std.mem.writeInt(u64, f.payload[0..8], ordinal, .little);
            var handle = try f.set.prepare(ordinal, key, f.payload);
            if (work == .cancellation) {
                try f.set.cancel(handle);
                if (f.set.resolve(handle) != error.StaleHandle) return error.LiveCancelledHandle;
                counts.cancelled += 1;
                handle = try f.set.prepare(ordinal, key, f.payload);
            }
            (try f.set.resolve(handle)).admitted_at = admitted_at;
            if (try f.set.commit(handle) != ordinal / streams) return error.BadCommitSequence;
            counts.committed += 1;
        }
        counts.peak_committed_frames = @max(counts.peak_committed_frames, counts.committed - counts.handed_off);

        if (counts.handed_off < counts.committed) {
            const slot = &f.set.slots[counts.handed_off % capacity];
            const cursor = if (slot.cursor) |*c| c else return error.MissingCursor;
            const remaining = cursor.remaining().len;
            if (work == .partial and tick % 16 == 0) f.send_endpoint.config.write_blocks = 1;
            switch (cursor.step(&f.sender)) {
                .progress => |n| {
                    counts.productive_write_calls += 1;
                    counts.written_bytes += n;
                    counts.short_writes += @intFromBool(n < remaining);
                    if (cursor.complete()) {
                        try model.Set.handoff(slot);
                        counts.handed_off += 1;
                    }
                    counts.peak_buffered_bytes = @max(counts.peak_buffered_bytes, f.forward.len);
                },
                .would_block => counts.producer_stall_count += 1,
                .failed => |err| return err,
            }
        }

        if (counts.accepted < counts.committed) {
            // Fixed twelve-of-sixteen read pauses, plus deterministic partial
            // I/O blocks. Schedules and carrier storage are capacity-independent.
            if ((work == .slow_receiver and tick % 16 < 12) or (work == .partial and tick % 16 == 0))
                f.recv_endpoint.config.read_blocks = 1;
            switch (try read.fill(&f.receiver)) {
                .progress => |n| {
                    counts.productive_read_calls += 1;
                    counts.read_bytes += n;
                    while (read.remaining().len != 0) {
                        const ordinal = counts.accepted;
                        if (ordinal >= counts.committed) return error.UnadmittedBytes;
                        const slot = &f.set.slots[ordinal % capacity];
                        const fed = slot.reader.feed(read.remaining());
                        if (fed.consumed == 0) return error.NoIngressProgress;
                        try read.consume(fed.consumed);
                        switch (fed.event) {
                            .incomplete => counts.partial_feeds += 1,
                            .pending => {
                                if (slot.state != .handed_off) return error.AcceptedBeforeHandoff;
                                const value = try slot.reader.accept_pending();
                                counts.checksum +%= try verify.accepted(value, ordinal, streams, f.payload[8..]);
                                const stream = ordinal % streams;
                                if (ordinal > retired and f.set.slots[retired % capacity].release_at > tick)
                                    counts.per_stream_progress_while_held[stream] += 1;
                                slot.accepted = value;
                                slot.state = .accepted;
                                // Hold stream 1 periodically without delaying
                                // parsing other streams while slots remain.
                                const hold = (work == .interleaved and ordinal % 16 == 0) or
                                    (work == .failure and ordinal + 1 == fault_prefix);
                                slot.release_at = tick + @as(usize, if (hold) 8 else 0);
                                counts.per_stream_frame_counts[stream] += 1;
                                counts.accepted += 1;
                            },
                            else => return error.UnexpectedIngress,
                        }
                    }
                },
                .would_block => counts.receiver_stall_count += 1,
                .failed => |err| {
                    if (work != .failure or err != error.InjectedFailure) return err;
                    failed = true;
                },
                .end_of_stream => return error.UnexpectedEOF,
            }
        }
        counts.peak_awaiting_settlement = @max(counts.peak_awaiting_settlement, counts.accepted - retired);
        if (failed) {
            counts.accepted_at_failure = counts.accepted - retired;
            // Failure fences new work but leaves accepted borrows readable.
            try f.tx.fail();
            try f.rx.fail();
            f.set.sealed = true;
        }
        while (retired < counts.accepted) : (retired += 1) {
            const slot = &f.set.slots[retired % capacity];
            if (tick < slot.release_at and !failed) break;
            if (failed) _ = try verify.accepted(slot.accepted.?, retired, streams, f.payload[8..]);
            if (io) |i| latencies[retired] = try metrics.interval(slot.admitted_at, clock.now(i));
            try f.set.settle(slot);
            counts.settled += 1;
        }
        if (failed) {
            for (retired..counts.committed) |ordinal| {
                const slot = &f.set.slots[ordinal % capacity];
                if (slot.state == .committed) {
                    counts.failed_committed += 1;
                } else {
                    counts.failed_after_handoff += 1;
                }
                try f.set.abandon(slot);
            }
            break;
        }
        if (retired == frames) break;
    }
    if (io) |i| {
        result.elapsed_ns = try metrics.elapsed(began, clock.now(i));
        if (cpu_start) |start| result.cpu_time_ns = try metrics.interval(start, cpu.now(i));
    }

    if (!failed and retired != frames) return error.StepBudgetExhausted;
    counts.observed_peak_active_frames = f.set.peak;
    counts.observed_peak_active_bytes = f.set.peak * len;
    if (failed != (work == .failure) or f.set.active != 0 or counts.settled != delivered or counts.accepted != delivered or
        counts.committed != counts.handed_off + counts.failed_committed or
        counts.handed_off != counts.settled + counts.failed_after_handoff or
        counts.written_bytes != counts.read_bytes + f.forward.len or
        counts.read_bytes != delivered * wire + (if (failed) wire / 2 else @as(usize, 0)) or
        counts.checksum != verify.expected(delivered, streams, f.payload[len - 1]))
        return error.UnaccountedProgress;
    for (counts.per_stream_frame_counts, 0..) |count, stream| {
        const expected = if (stream < streams) (delivered + streams - 1 - stream) / streams else 0;
        if (count != expected) return error.BadStreamProgress;
    }
    if (counts.observed_peak_active_frames > capacity) return error.CapacityExceeded;
    if (io != null and delivered != 0) {
        const values = latencies[0..delivered];
        std.mem.sort(u64, values, {}, comptime std.sort.asc(u64));
        result.p50_frame_latency_ns = values[(delivered + 1) / 2 - 1];
        result.p99_frame_latency_ns = values[(99 * delivered + 99) / 100 - 1];
    }
    return result;
}
