//! Conditional peer identity evaluation over trusted host inputs.
pub const Evidence = @import("evidence.zig").Evidence;
pub const Identity = @import("identity.zig").Identity;
pub const Decision = @import("identity.zig").Decision;
pub const evaluate = @import("identity.zig").evaluate;

pub const Operation = @import("policy.zig").Operation;
pub const Effect = @import("policy.zig").Effect;
pub const Rule = @import("policy.zig").Rule;
pub const Policy = @import("policy.zig").Policy;
pub const AuthorizationDecision = @import("authorization.zig").AuthorizationDecision;
pub const authorize = @import("authorization.zig").authorize;

pub const guard = @import("guard.zig");
