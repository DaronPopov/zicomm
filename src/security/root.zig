//! Conditional peer identity evaluation over trusted host inputs.
pub const Evidence = @import("evidence.zig").Evidence;
pub const Identity = @import("identity.zig").Identity;
pub const Decision = @import("identity.zig").Decision;
pub const evaluate = @import("identity.zig").evaluate;
