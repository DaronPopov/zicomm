const std = @import("std");
const z = @import("zicomm");
const security = @import("security");
const g = security.guard;
const fixtures = @import("harness/fixtures.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqual;
const expectError = std.testing.expectError;
const equalStrings = std.testing.expectEqualStrings;
const tag = std.meta.activeTag;

const peer = "server.test";
const kind = @intFromEnum(z.protocol.Kind.data);
const allow_all = [_]security.Rule{
    .{ .dns_name = peer, .operation = .open_stream, .effect = .allow },
    .{ .dns_name = peer, .operation = .send_frame, .effect = .allow },
    .{ .dns_name = peer, .operation = .receive_frame, .effect = .allow },
};

fn verified(policy: ?*const security.Policy) g.Context {
    return .{ .state = .authenticated_integrity, .evidence = .{ .tls_verified_dns = peer }, .policy = policy };
}

fn encode(buf: []u8, id: u32, seq: u64) ![]const u8 {
    const payload = "data";
    return z.codec.encode(buf, .{ .header = fixtures.header(id, seq, payload.len), .payload = payload });
}

test "guarded admission preserves slot, generation and ID across denials" {
    var storage: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&storage, &slots, 1);
    var allowed_storage: security.Policy.Storage = .{};
    const allowed = verified(try security.Policy.init(&allowed_storage, 1, &allow_all));
    var denied_storage: security.Policy.Storage = .{};
    const denied = verified(try security.Policy.init(&denied_storage, 2, &.{}));
    var missing = allowed;
    missing.evidence = .unavailable;
    var failed = allowed;
    failed.state = .failed;

    try expectError(error.MissingPolicy, g.admit_stream(verified(null), session, 90));
    try expectError(error.NoMatchingRule, g.admit_stream(denied, session, 90));
    try expectError(error.NoMatchingRule, g.admit_stream(denied, session, 90));
    try expectError(error.IdentityUnavailable, g.admit_stream(missing, session, 90));
    try expectError(error.TransportNotAuthenticated, g.admit_stream(failed, session, 90));
    try equal(@as(usize, 0), session.active_count());
    try equal(@as(usize, 1), session.capacity());
    try equal(.open, session.state());
    try expectError(error.StreamNotFound, session.find(90));
    try expectError(error.ReservedStreamId, g.admit_stream(allowed, session, 0));
    const first = try g.admit_stream(allowed, session, 3);
    try equal(@as(u64, 1), first.generation);
    try expectError(error.DuplicateStreamId, g.admit_stream(allowed, session, 3));
    try expectError(error.RegistryFull, g.admit_stream(allowed, session, 90));
    try expectError(error.StreamNotTerminal, session.retire_settled(first));
    try fixtures.close_stream(session, first);
    const next = try g.admit_stream(allowed, session, 90);
    try equal(first.slot, next.slot);
    try equal(first.generation + 1, next.generation);
    try expectError(error.StaleHandle, session.lookup(first));
    try fixtures.close_stream(session, next);
}

test "guarded egress preserves prepared and committed obligations across policy replacement and failure" {
    var storage: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&storage, &slots, 1);
    var allowed_storage: security.Policy.Storage = .{};
    const allowed = verified(try security.Policy.init(&allowed_storage, 1, &allow_all));
    const key = try g.admit_stream(allowed, session, 1);
    var out_storage: z.egress.Storage = .{};
    var wire: [64]u8 = undefined;
    const out = z.egress.Egress.init(&out_storage, session, &wire);

    try out.prepare(key, kind, 0, "first");
    try expectError(error.MissingPolicy, g.commit_prepared(verified(null), out));
    try equal(.prepared, out.state());
    try expectError(error.NoCommittedFrame, out.settle_handoff());
    {
        const first = try g.commit_prepared(allowed, out);
        try equal(@as(u64, 0), first.sequence);
        try equalStrings("first", (try z.codec.decode(first.bytes)).payload);
        var replacement_storage: security.Policy.Storage = .{};
        const replacement = verified(try security.Policy.init(&replacement_storage, 2, &.{
            .{ .dns_name = peer, .operation = .send_frame, .effect = .deny },
        }));
        try expectError(error.ExplicitDeny, g.commit_prepared(replacement, out));
        try equal(.committed, out.state());
        try equalStrings("first", (try z.codec.decode(first.bytes)).payload);

        var pipe_buf: [64]u8 = undefined;
        var pipe = z.transport.memory.Pipe.init(&pipe_buf);
        var reverse = z.transport.memory.Pipe.init(&.{});
        var endpoint = z.transport.memory.Endpoint.init(&reverse, &pipe, .{});
        var adapter = endpoint.adapter();
        defer adapter.close();
        try equal(first.bytes.len, adapter.write(first.bytes).progress);
    }
    try out.settle_handoff();

    var denied_storage: security.Policy.Storage = .{};
    const denied = verified(try security.Policy.init(&denied_storage, 3, &.{}));
    try out.prepare(key, kind, 0, "cancel");
    try expectError(error.NoMatchingRule, g.commit_prepared(denied, out));
    try out.cancel_prepared();
    try equal(.idle, out.state());

    try out.prepare(key, kind, 0, "second");
    try expectError(error.NoMatchingRule, g.commit_prepared(denied, out));
    var failed = allowed;
    failed.state = .failed;
    var queued_storage: z.egress.Storage = .{};
    var queued_wire: [32]u8 = undefined;
    const queued = z.egress.Egress.init(&queued_storage, session, &queued_wire);
    try queued.prepare(key, kind, 0, "queued");
    try equal(.prepared, out.state());
    try equal(.open, session.state());
    var pipe_buf: [64]u8 = undefined;
    var pipe = z.transport.memory.Pipe.init(&pipe_buf);
    var reverse = z.transport.memory.Pipe.init(&.{});
    var endpoint = z.transport.memory.Endpoint.init(&reverse, &pipe, .{ .fail_write_after = 6 });
    var adapter = endpoint.adapter();
    defer adapter.close();
    {
        const committed = try g.commit_prepared(allowed, out);
        try equal(@as(u64, 1), committed.sequence);
        var cursor = z.transport.WriteCursor.init(committed.bytes);
        try equal(@as(usize, 6), cursor.step(&adapter).progress);
        try equal(error.InjectedFailure, cursor.step(&adapter).failed);
        try equal(@as(usize, 6), cursor.offset);
        try expectError(error.TransportNotAuthenticated, g.commit_prepared(failed, out));
        try equal(.committed, out.state());
        try expectError(error.TransportNotAuthenticated, g.commit_prepared(failed, queued));
        try equal(.prepared, queued.state());
        try queued.cancel_prepared();
        try equal(@as(u64, 1), (try z.codec.decode(committed.bytes)).header.sequence);
    }
    try out.fail_committed();
    try equal(.failed, out.state());
    try equal(.failed, session.state());
    try equal(key, try session.find(1));
    try session.fail_stream(key);
    try session.retire_settled(key);
}

test "guarded ingress preserves pending and accepted borrows under policy and transport changes" {
    var storage: z.session.Storage = .{};
    var slots: [2]z.session.Slot = undefined;
    const session = try z.session.Session.init(&storage, &slots, 1);
    var allowed_storage: security.Policy.Storage = .{};
    const allowed = verified(try security.Policy.init(&allowed_storage, 1, &allow_all));
    const key = try g.admit_stream(allowed, session, 1);
    const other = try g.admit_stream(allowed, session, 2);
    var denied_storage: security.Policy.Storage = .{};
    const denied = verified(try security.Policy.init(&denied_storage, 2, &.{}));
    var failed = denied;
    failed.state = .failed;
    var backing: z.ingress.Storage = .{};
    var workspace: [4]u8 = undefined;
    const input = z.ingress.Ingress.init(&backing, session, &workspace);
    var wire: [32]u8 = undefined;

    try equal(.pending, tag(input.feed(try encode(&wire, 1, 0)).event));
    const pending = input.inspect_pending().?;
    try expectError(error.MissingPolicy, g.accept_pending(verified(null), input));
    try expectError(error.NoMatchingRule, g.accept_pending(denied, input));
    try equal(pending, input.inspect_pending().?);
    try expectError(error.NoAcceptedFrame, input.settle());
    var pending_storage: z.ingress.Storage = .{};
    var pending_workspace: [4]u8 = undefined;
    const pending_input = z.ingress.Ingress.init(&pending_storage, session, &pending_workspace);
    {
        const accepted = try g.accept_pending(allowed, input);
        try equal(@as(u64, 0), accepted.header.sequence);
        try expectError(error.NoPendingFrame, input.abandon_pending());
        try equal(.pending, tag(pending_input.feed(try encode(&wire, 1, 1)).event));
        try expectError(error.NoMatchingRule, g.accept_pending(denied, pending_input));
        try expectError(error.TransportNotAuthenticated, g.accept_pending(failed, pending_input));
        try equal(.awaiting_settlement, tag(input.feed(&wire).event));
        try equalStrings("data", accepted.payload);
    }
    try input.settle();

    const next = try encode(&wire, 1, 1);
    try equal(@as(u64, 1), pending_input.inspect_pending().?.sequence);
    const blocked = pending_input.feed(next);
    try equal(.pending, tag(blocked.event));
    try equal(@as(usize, 0), blocked.consumed);
    try equal(.open, session.state());
    try equal(.open, (try session.lookup(other)).state);
    try pending_input.abandon_pending();
    try expect(pending_input.inspect_pending() == null);
    try expectError(error.NoAcceptedFrame, pending_input.settle());
    try expectError(error.NoPendingFrame, pending_input.abandon_pending());
    try expectError(error.Failed, g.accept_pending(allowed, pending_input));
    try expectError(error.Failed, pending_input.finish());
    const stopped = pending_input.feed(next);
    try equal(error.Failed, stopped.event.failed);
    try equal(@as(usize, 0), stopped.consumed);
    try equal(.open, session.state());
    try session.fail();
    for ([_]z.session.StreamHandle{ key, other }) |handle| {
        try session.fail_stream(handle);
        try session.retire_settled(handle);
    }
}

test "guard leaves frame errors and sequence violations to ingress" {
    var storage: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&storage, &slots, 1);
    var policy_storage: security.Policy.Storage = .{};
    const allowed = verified(try security.Policy.init(&policy_storage, 1, &allow_all));
    const key = try g.admit_stream(allowed, session, 1);
    var backing: z.ingress.Storage = .{};
    var workspace: [4]u8 = undefined;
    var wire: [32]u8 = undefined;
    const malformed = z.ingress.Ingress.init(&backing, session, &workspace);
    const bytes = try encode(&wire, 1, 0);
    wire[0] = 0;
    try equal(error.BadMagic, malformed.feed(bytes).event.failed);
    try expectError(error.BadMagic, g.accept_pending(allowed, malformed));
    var gap_backing: z.ingress.Storage = .{};
    var gap_workspace: [4]u8 = undefined;
    const gap = z.ingress.Ingress.init(&gap_backing, session, &gap_workspace);
    try equal(.pending, tag(gap.feed(try encode(&wire, 1, 1)).event));
    try expectError(error.SequenceGap, g.accept_pending(allowed, gap));
    try equal(.failed, (try session.lookup(key)).state);
    try equal(.open, session.state());
    try session.retire_settled(key);
}

test "guard preserves closing, failed, stale-generation and old-lifetime errors" {
    var storage: z.session.Storage = .{};
    var slots: [1]z.session.Slot = undefined;
    const session = try z.session.Session.init(&storage, &slots, 1);
    var policy_storage: security.Policy.Storage = .{};
    const allowed = verified(try security.Policy.init(&policy_storage, 1, &allow_all));
    const old = try g.admit_stream(allowed, session, 1);
    var out_storage: z.egress.Storage = .{};
    var wire: [32]u8 = undefined;
    const out = z.egress.Egress.init(&out_storage, session, &wire);
    try out.prepare(old, kind, 0, "data");
    try out.cancel_prepared();
    try fixtures.close_stream(session, old);
    const key = try g.admit_stream(allowed, session, 2);
    try expectError(error.StaleHandle, out.prepare(old, kind, 0, "data"));
    try out.prepare(key, kind, 0, "data");
    try session.begin_close();
    try expectError(error.Closing, g.admit_stream(allowed, session, 3));
    try expectError(error.Closing, g.commit_prepared(allowed, out));
    try session.fail();
    try expectError(error.Failed, g.admit_stream(allowed, session, 3));
    try expectError(error.Failed, g.commit_prepared(allowed, out));
    try equal(.prepared, out.state());
    try out.cancel_prepared();
    try session.fail_stream(key);
    try session.retire_settled(key);

    const replacement = try z.session.Session.init(&storage, &slots, 2);
    try expectError(error.IdentityUnavailable, g.admit_stream(.{
        .state = .authenticated_integrity,
        .evidence = .unavailable,
        .policy = allowed.policy,
    }, replacement, 1));
    const new = try g.admit_stream(allowed, replacement, 1);
    var new_storage: z.egress.Storage = .{};
    var new_wire: [32]u8 = undefined;
    const new_out = z.egress.Egress.init(&new_storage, replacement, &new_wire);
    try expectError(error.ForeignHandle, new_out.prepare(key, kind, 0, "data"));
    try expectError(error.ForeignHandle, replacement.lookup(key));
    try new_out.prepare(new, kind, 0, "data");
    {
        const committed = try g.commit_prepared(allowed, new_out);
        try equal(@as(u64, 0), committed.sequence);
        try equalStrings("data", (try z.codec.decode(committed.bytes)).payload);
    }
    try new_out.fail_committed();
    try replacement.fail_stream(new);
    try replacement.retire_settled(new);
}
