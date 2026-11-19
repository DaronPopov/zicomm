const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zicomm = b.addModule("zicomm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_module = b.createModule(.{
        .root_source_file = b.path("tests/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zicomm", .module = zicomm }},
    });
    for ([_][]const u8{ "abi", "codec", "frame", "security", "transport" }) |name| {
        test_module.addImport(name, b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}/root.zig", .{name})),
        }));
    }

    const module_tests = b.addTest(.{ .root_module = test_module });
    b.default_step.dependOn(&module_tests.step);

    const run_tests = b.addRunArtifact(module_tests);
    const test_step = b.step("test", "Run the module and type contract checks");
    test_step.dependOn(&run_tests.step);
}
