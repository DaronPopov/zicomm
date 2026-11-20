const PeerSecurity = @import("zicomm").transport.PeerSecurity;
const Evidence = @import("evidence.zig").Evidence;
const identity = @import("identity.zig");
const policy = @import("policy.zig");

pub const AuthorizationDecision = struct {
    policy_revision: u64,
    outcome: union(enum) { allowed, denied: Denial },

    pub const Denial = enum {
        transport_not_authenticated,
        identity_unavailable,
        identity_invalid,
        no_matching_rule,
        explicit_deny,
        invalid_operation,
    };
};

/// Evaluate one operation against current same-connection evidence and a
/// published immutable policy. The result is scoped to those snapshots.
pub fn authorize(
    state: PeerSecurity,
    evidence: Evidence,
    snapshot: *const policy.Policy,
    operation: policy.Operation,
) AuthorizationDecision {
    const revision = policy.policy_revision(snapshot);
    if (!policy.valid_operation(operation))
        return .{ .policy_revision = revision, .outcome = .{ .denied = .invalid_operation } };

    const decision = identity.evaluate(state, evidence);
    const outcome: @FieldType(AuthorizationDecision, "outcome") = switch (decision) {
        .rejected => |reason| .{ .denied = switch (reason) {
            .transport_not_authenticated => .transport_not_authenticated,
            .evidence_unavailable => .identity_unavailable,
            .invalid_dns_name => .identity_invalid,
        } },
        .accepted => |*peer| if (policy.matching_effect(snapshot, peer.dns_name(), operation)) |effect|
            switch (effect) {
                .allow => .allowed,
                .deny => .{ .denied = .explicit_deny },
                _ => .{ .denied = .no_matching_rule },
            }
        else
            .{ .denied = .no_matching_rule },
    };
    return .{ .policy_revision = revision, .outcome = outcome };
}
