const std = @import("std");
const security = @import("security");
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const peer: security.Evidence = .{ .tls_verified_dns = "Server.Test" };
const allow_send: security.Rule = .{ .dns_name = "server.test", .operation = .send_frame, .effect = .allow };
const deny_send: security.Rule = .{ .dns_name = "SERVER.TEST", .operation = .send_frame, .effect = .deny };

fn authorize(policy: *const security.Policy, operation: security.Operation) security.AuthorizationDecision {
    return security.authorize(.authenticated_integrity, peer, policy, operation);
}

fn denied(revision: u64, reason: security.AuthorizationDecision.Denial) security.AuthorizationDecision {
    return .{ .policy_revision = revision, .outcome = .{ .denied = reason } };
}

test "authenticated identity grants nothing under an empty or unmatched policy" {
    try expectEqual(.accepted, std.meta.activeTag(security.evaluate(.authenticated_integrity, peer)));
    var empty_storage: security.Policy.Storage = .{};
    const empty = try security.Policy.init(&empty_storage, 1, &.{});
    for ([_]security.Operation{ .open_stream, .send_frame, .receive_frame }) |operation| {
        try expectEqual(denied(1, .no_matching_rule), authorize(empty, operation));
    }

    var storage: security.Policy.Storage = .{};
    const policy = try security.Policy.init(&storage, 2, &.{allow_send});
    const allowed = security.AuthorizationDecision{ .policy_revision = 2, .outcome = .allowed };
    try expectEqual(allowed, authorize(policy, .send_frame));
    try expectEqual(denied(2, .no_matching_rule), authorize(policy, .open_stream));
    try expectEqual(denied(2, .no_matching_rule), authorize(policy, .receive_frame));
    try expectEqual(denied(2, .no_matching_rule), security.authorize(.authenticated_integrity, .{ .tls_verified_dns = "other.test" }, policy, .send_frame));
    for ([_][]const u8{ "SERVER.TEST", "server.test", "sErVeR.TeSt" }) |name| {
        try expectEqual(allowed, security.authorize(.authenticated_integrity, .{ .tls_verified_dns = name }, policy, .send_frame));
    }
    try expectEqual(allowed, authorize(policy, .send_frame));
}

test "deny wins independent of rule order and identical duplicates" {
    const sets: []const []const security.Rule = &.{
        &.{allow_send},                                     &.{ allow_send, allow_send },
        &.{deny_send},                                      &.{ deny_send, deny_send },
        &.{ allow_send, deny_send },                        &.{ deny_send, allow_send },
        &.{ allow_send, deny_send, deny_send, allow_send },
    };
    for (sets, 0..) |rules, i| {
        var storage: security.Policy.Storage = .{};
        const policy = try security.Policy.init(&storage, 3, rules);
        const expected = if (i < 2)
            security.AuthorizationDecision{ .policy_revision = 3, .outcome = .allowed }
        else
            denied(3, .explicit_deny);
        try expectEqual(expected, authorize(policy, .send_frame));
    }

    var storage: security.Policy.Storage = .{};
    const policy = try security.Policy.init(&storage, 3, &.{
        deny_send,
        .{ .dns_name = "server.test", .operation = .receive_frame, .effect = .allow },
    });
    try expectEqual(denied(3, .explicit_deny), authorize(policy, .send_frame));
    try expectEqual(.allowed, std.meta.activeTag(authorize(policy, .receive_frame).outcome));
}

test "authorization checks current transport and evidence after an allowed operation" {
    var storage: security.Policy.Storage = .{};
    const policy = try security.Policy.init(&storage, 4, &.{allow_send});
    try expectEqual(.allowed, std.meta.activeTag(authorize(policy, .send_frame).outcome));
    for ([_]@import("zicomm").transport.PeerSecurity{ .failed, .handshaking, .unverified }) |state| {
        try expectEqual(denied(4, .transport_not_authenticated), security.authorize(state, peer, policy, .send_frame));
    }
    try expectEqual(denied(4, .identity_unavailable), security.authorize(.authenticated_integrity, .unavailable, policy, .send_frame));
    try expectEqual(denied(4, .identity_invalid), security.authorize(.authenticated_integrity, .{ .tls_verified_dns = "*.test" }, policy, .send_frame));
    try expectEqual(denied(4, .identity_invalid), security.authorize(.authenticated_integrity, .{ .tls_verified_dns = "" }, policy, .send_frame));
    try expectEqual(denied(4, .invalid_operation), authorize(policy, @enumFromInt(255)));
}

test "policy rejects invalid configuration before writing storage" {
    var storage: security.Policy.Storage = .{ .bytes = @splat(0xa5) };
    const before = storage.bytes;
    try expectError(error.InvalidRevision, security.Policy.init(&storage, 0, &.{allow_send}));
    const oversized: [security.Policy.max_rules + 1]security.Rule = @splat(allow_send);
    try expectError(error.TooManyRules, security.Policy.init(&storage, 1, &oversized));
    const label = "a" ** 63;
    for ([_][]const u8{ "", "*.test", "bad..test", "bad.test.", "-bad.test", "é.test", (label ++ ".") ** 3 ++ label }) |name| {
        var invalid = allow_send;
        invalid.dns_name = name;
        try expectError(error.InvalidDnsName, security.Policy.init(&storage, 1, &.{ allow_send, invalid }));
    }
    var invalid = allow_send;
    invalid.operation = @enumFromInt(255);
    try expectError(error.InvalidOperation, security.Policy.init(&storage, 1, &.{ allow_send, invalid }));
    invalid = allow_send;
    invalid.effect = @enumFromInt(255);
    try expectError(error.InvalidEffect, security.Policy.init(&storage, 1, &.{ allow_send, invalid }));
    try std.testing.expectEqualSlices(u8, &before, &storage.bytes);
}

test "maximum-sized policy owns its rules and selectors and reports snapshot revision" {
    const label = "a" ** 63;
    const maximum = (label ++ ".") ** 3 ++ "b" ** 61;
    var source = maximum.*;
    var rules: [security.Policy.max_rules]security.Rule = @splat(allow_send);
    rules[rules.len - 1].dns_name = &source;
    var storage: security.Policy.Storage = .{};
    const first = try security.Policy.init(&storage, 7, &rules);
    const evidence: security.Evidence = .{ .tls_verified_dns = maximum };
    const before = security.authorize(.authenticated_integrity, evidence, first, .send_frame);
    try expectEqual(security.AuthorizationDecision{ .policy_revision = 7, .outcome = .allowed }, before);

    @memset(&source, 'z');
    @memset(&rules, deny_send);
    try expectEqual(before, security.authorize(.authenticated_integrity, evidence, first, .send_frame));

    var replacement_storage: security.Policy.Storage = .{};
    const replacement = try security.Policy.init(&replacement_storage, 8, &.{.{
        .dns_name = maximum,
        .operation = .send_frame,
        .effect = .deny,
    }});
    try expectEqual(denied(8, .explicit_deny), security.authorize(.authenticated_integrity, evidence, replacement, .send_frame));
    try expectEqual(before, security.authorize(.authenticated_integrity, evidence, first, .send_frame));
}
