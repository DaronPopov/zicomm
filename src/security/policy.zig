const std = @import("std");
const identity = @import("identity.zig");

/// Non-exhaustive so unknown numeric values can be rejected explicitly.
pub const Operation = enum(u8) { open_stream, send_frame, receive_frame, _ };
pub const Effect = enum(u8) { allow, deny, _ };

/// The selector must stay live and immutable through Policy.init.
pub const Rule = struct {
    dns_name: []const u8,
    operation: Operation,
    effect: Effect,
};

const StoredRule = struct {
    dns: [identity.max_dns_bytes]u8,
    len: u8,
    operation: Operation,
    effect: Effect,
};

const Data = struct {
    revision: u64,
    count: usize,
    rules: [Policy.max_rules]StoredRule,
};

pub const Policy = opaque {
    pub const max_rules = 32;

    pub const Storage = struct {
        bytes: [@sizeOf(Data)]u8 align(@alignOf(Data)) = undefined,
    };

    pub const Error = error{ InvalidRevision, TooManyRules, InvalidDnsName, InvalidOperation, InvalidEffect };

    /// Copy a complete validated snapshot into unused or retired storage.
    /// Keep storage live, stable, and untouched while readers use the policy.
    /// On error, storage is unchanged.
    pub fn init(storage: *Storage, revision: u64, rules: []const Rule) Error!*const Policy {
        if (revision == 0) return error.InvalidRevision;
        if (rules.len > max_rules) return error.TooManyRules;
        for (rules) |rule| {
            if (!identity.valid_dns_name(rule.dns_name)) return error.InvalidDnsName;
            if (!valid_operation(rule.operation)) return error.InvalidOperation;
            if (rule.effect != .allow and rule.effect != .deny) return error.InvalidEffect;
        }

        const data: *Data = @ptrCast(&storage.bytes);
        data.revision = revision;
        data.count = rules.len;
        for (rules, data.rules[0..rules.len]) |rule, *stored| {
            stored.len = @intCast(rule.dns_name.len);
            @memcpy(stored.dns[0..stored.len], rule.dns_name);
            stored.operation = rule.operation;
            stored.effect = rule.effect;
        }
        return @ptrCast(data);
    }
};

pub fn valid_operation(operation: Operation) bool {
    return switch (operation) {
        .open_stream, .send_frame, .receive_frame => true,
        _ => false,
    };
}

fn read(policy: *const Policy) *const Data {
    return @ptrCast(@alignCast(policy));
}

pub fn policy_revision(policy: *const Policy) u64 {
    return read(policy).revision;
}

pub fn matching_effect(policy: *const Policy, name: []const u8, operation: Operation) ?Effect {
    const data = read(policy);
    var matched_allow = false;
    for (data.rules[0..data.count]) |*rule| {
        if (rule.operation != operation or !std.ascii.eqlIgnoreCase(rule.dns[0..rule.len], name)) continue;
        if (rule.effect == .deny) return .deny;
        if (rule.effect == .allow) matched_allow = true;
    }
    return if (matched_allow) .allow else null;
}
