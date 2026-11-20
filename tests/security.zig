const std = @import("std");
const security = @import("security");
const PeerSecurity = @import("zicomm").transport.PeerSecurity;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "only current authenticated integrity permits consideration of evidence" {
    const evidence: security.Evidence = .{ .tls_verified_dns = "server.test" };
    try expectEqual(security.Decision{ .rejected = .transport_not_authenticated }, security.evaluate(.unverified, .unavailable));
    for ([_]PeerSecurity{ .unverified, .handshaking, .failed }) |state| {
        try expectEqual(security.Decision{ .rejected = .transport_not_authenticated }, security.evaluate(state, evidence));
    }
    try expectEqual(.accepted, std.meta.activeTag(security.evaluate(.authenticated_integrity, evidence)));
    try expectEqual(.rejected, std.meta.activeTag(security.evaluate(.failed, evidence)));
}

test "authentication without provenance cannot promote a plain DNS string" {
    const claim = "server.test";
    try std.testing.expect(@TypeOf(claim) != security.Evidence);
    try expectEqual(security.Decision{ .rejected = .evidence_unavailable }, security.evaluate(.authenticated_integrity, .unavailable));
}

test "TLS DNS evidence rejects malformed names without normalization" {
    const long = "a" ** 63;
    for ([_][]const u8{
        "",                         ".",        ".a.test", "a.test.",
        "a..test",                  "-a.test",  "a-.test", "a_b.test",
        "a .test",                  " a.test",  "a.test ", "*.test",
        "a\x00.test",
        "té.test",
        "127.0.0.1",                "host.123", "::1",     long ++ "x.test",
        (long ++ ".") ** 3 ++ long,
    }) |name| {
        try expectEqual(security.Decision{ .rejected = .invalid_dns_name }, security.evaluate(.authenticated_integrity, .{ .tls_verified_dns = name }));
    }
    const maximum = (long ++ ".") ** 3 ++ "b" ** 61;
    const decision = security.evaluate(.authenticated_integrity, .{ .tls_verified_dns = maximum });
    try expectEqual(.accepted, std.meta.activeTag(decision));
    try expectEqualStrings(maximum, decision.accepted.dns_name());
}

test "conditional identity owns an exact copy and carries only TLS DNS identity" {
    const name = "MiXeD-Case.test";
    var source = name.*;
    const decision = security.evaluate(.authenticated_integrity, .{ .tls_verified_dns = &source });
    try expectEqual(.accepted, std.meta.activeTag(decision));
    try expectEqual(.tls_dns, std.meta.activeTag(decision.accepted));
    try expectEqualStrings(name, &source);
    @memset(&source, 'x');

    const copied = decision;
    try expectEqualStrings(name, copied.accepted.dns_name());
    try std.testing.expect(copied.accepted.dns_name().ptr != &source);
    comptime {
        if (@typeInfo(security.Identity).@"union".fields.len != 1 or
            @typeInfo(@FieldType(security.Identity, "tls_dns")).@"struct".fields.len != 2)
            @compileError("accepted payload must contain only the DNS name");
    }
}
