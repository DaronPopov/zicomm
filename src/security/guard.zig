const z = @import("zicomm");
const authorization = @import("authorization.zig");
const Evidence = @import("evidence.zig").Evidence;
const policy = @import("policy.zig");

/// Supply a fresh snapshot under the serialized owner of the target session
/// and its connection. Keep evidence bytes and policy live through the call.
/// Both transport inputs must come from the same trusted connection.
pub const Context = struct {
    state: z.transport.PeerSecurity,
    evidence: Evidence,
    policy: ?*const policy.Policy,
};

pub const Error = error{
    MissingPolicy,
    TransportNotAuthenticated,
    IdentityUnavailable,
    IdentityInvalid,
    NoMatchingRule,
    ExplicitDeny,
};

/// Check and admit under the same owner, with no intervening callback.
pub fn admit_stream(context: Context, session: *z.session.Session, id: u32) (Error || z.session.Error)!z.session.StreamHandle {
    try check(context, .open_stream);
    return session.admit_stream(id);
}

/// Keep the preparation intact on denial.
pub fn commit_prepared(context: Context, egress: *z.egress.Egress) (Error || z.egress.Error)!z.egress.Committed {
    try check(context, .send_frame);
    return egress.commit_prepared();
}

/// Reserve consumer capacity as for Ingress.accept_pending. A denial leaves
/// the pending frame intact and returns no accepted payload view.
pub fn accept_pending(context: Context, ingress: *z.ingress.Ingress) (Error || z.ingress.Error)!z.frame.Frame {
    try check(context, .receive_frame);
    return ingress.accept_pending();
}

fn check(context: Context, operation: policy.Operation) Error!void {
    const snapshot = context.policy orelse return error.MissingPolicy;
    return switch (authorization.authorize(context.state, context.evidence, snapshot, operation).outcome) {
        .allowed => {},
        .denied => |reason| switch (reason) {
            .transport_not_authenticated => error.TransportNotAuthenticated,
            .identity_unavailable => error.IdentityUnavailable,
            .identity_invalid => error.IdentityInvalid,
            .no_matching_rule => error.NoMatchingRule,
            .explicit_deny => error.ExplicitDeny,
            .invalid_operation => unreachable, // Only the three fixed operations above reach this check.
        },
    };
}
