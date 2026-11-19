const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const types = b.createModule(.{
        .root_source_file = b.path("src/types/root.zig"),
    });
    const stream_data = b.createModule(.{
        .root_source_file = b.path("src/stream/data.zig"),
    });
    const session_slot = b.createModule(.{
        .root_source_file = b.path("src/session/slot.zig"),
    });
    const zicomm = b.addModule("zicomm", .{
        .root_source_file = b.path("src/root.zig"),
        .imports = &.{
            .{ .name = "types", .module = types },
            .{ .name = "stream_data", .module = stream_data },
            .{ .name = "session_slot", .module = session_slot },
        },
        .target = target,
        .optimize = optimize,
    });

    const test_module = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zicomm", .module = zicomm }},
    });
    test_module.addImport("stream_data", stream_data);
    test_module.addImport("session_slot", session_slot);
    test_module.addImport("abi", b.createModule(.{
        .root_source_file = b.path("src/abi/root.zig"),
        .imports = &.{.{ .name = "types", .module = types }},
    }));
    for ([_][]const u8{ "security", "transport" }) |name| {
        test_module.addImport(name, b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}/root.zig", .{name})),
        }));
    }

    const module_tests = b.addTest(.{ .root_module = test_module });
    b.step("test-build", "Compile the qualification tests without running them").dependOn(&module_tests.step);
    const run_tests = b.addRunArtifact(module_tests);
    b.default_step.dependOn(&run_tests.step);
    const test_step = b.step("test", "Run the baseline qualification suite");
    test_step.dependOn(&run_tests.step);

    const qualification = b.addExecutable(.{
        .name = "zicomm-qualify",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/qualify.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zicomm", .module = zicomm }},
        }),
    });
    b.step("harness-build", "Compile the qualification executable").dependOn(&qualification.step);
    for ([_][]const u8{ "bench", "stress" }) |mode| {
        const run = b.addRunArtifact(qualification);
        run.addArg(mode);
        if (b.args) |args| run.addArgs(args);
        b.step(mode, b.fmt("Run the {s} qualification mode", .{mode})).dependOn(&run.step);
    }
}
