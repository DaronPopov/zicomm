const std = @import("std");
const PeerSecurity = @import("zicomm").transport.PeerSecurity;
const Evidence = @import("evidence.zig").Evidence;
pub const max_dns_bytes = 253;

pub const Identity = union(enum) {
    tls_dns: DnsName,

    const DnsName = struct {
        bytes: [max_dns_bytes]u8,
        len: u8,
    };

    /// Borrows the owning Identity. Keep it live and unchanged while in use.
    pub fn dns_name(self: *const Identity) []const u8 {
        return self.tls_dns.bytes[0..self.tls_dns.len];
    }
};

pub const Decision = union(enum) {
    accepted: Identity,
    rejected: Rejection,

    const Rejection = enum { transport_not_authenticated, evidence_unavailable, invalid_dns_name };
};

/// Evaluate a current, same-connection snapshot supplied by the host.
/// Acceptance is conditional on genuine verification. Re-evaluate after a
/// state or connection change. The result holds no application permissions.
pub fn evaluate(state: PeerSecurity, evidence: Evidence) Decision {
    if (state != .authenticated_integrity) return .{ .rejected = .transport_not_authenticated };
    const name = switch (evidence) {
        .unavailable => return .{ .rejected = .evidence_unavailable },
        .tls_verified_dns => |name| name,
    };
    if (!valid_dns_name(name)) return .{ .rejected = .invalid_dns_name };

    var dns: Identity.DnsName = .{ .bytes = @splat(0), .len = @intCast(name.len) };
    @memcpy(dns.bytes[0..name.len], name);
    return .{ .accepted = .{ .tls_dns = dns } };
}

pub fn valid_dns_name(name: []const u8) bool {
    if (name.len == 0 or name.len > max_dns_bytes) return false;
    var labels = std.mem.splitScalar(u8, name, '.');
    var final_all_digits = true;
    while (labels.next()) |label| {
        if (label.len == 0 or label.len > 63 or label[0] == '-' or label[label.len - 1] == '-') return false;
        final_all_digits = true;
        for (label) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-') return false;
            if (!std.ascii.isDigit(byte)) final_all_digits = false;
        }
    }
    return !final_all_digits;
}
