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

    const native = b.option(bool, "native", "Enable Linux TCP and Unix stream sockets") orelse false;
    const tls = b.option(bool, "tls", "Enable Linux TLS using system OpenSSL 3.5") orelse false;
    const http2 = b.option(bool, "http2", "Enable nghttp2 CONNECT over authenticated Linux TLS") orelse false;
    if ((native or tls or http2) and target.result.os.tag != .linux)
        @panic("native TCP/IPC, TLS and HTTP/2 adapters are currently supported only on Linux");
    const native_module = if (native) b.addModule("zicomm_native", .{
        .root_source_file = b.path("src/transport/native/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zicomm", .module = zicomm }},
    }) else null;
    const tls_module = if (tls or http2) b.addModule("zicomm_tls", .{
        .root_source_file = b.path("src/transport/tls/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zicomm", .module = zicomm }},
    }) else null;
    if (tls_module) |module| {
        module.linkSystemLibrary("ssl", .{ .use_pkg_config = .force, .preferred_link_mode = .dynamic });
        module.linkSystemLibrary("crypto", .{ .use_pkg_config = .force, .preferred_link_mode = .dynamic });
    }

    const http2_module = if (http2) b.addModule("zicomm_http2", .{
        .root_source_file = b.path("src/transport/http2/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "zicomm", .module = zicomm },
            .{ .name = "zicomm_tls", .module = tls_module.? },
        },
    }) else null;
    if (http2_module) |module|
        module.linkSystemLibrary("libnghttp2", .{ .use_pkg_config = .force, .preferred_link_mode = .dynamic });

    const websocket = b.option(bool, "websocket", "Enable libwebsockets with OpenSSL") orelse false;
    if (websocket and target.result.os.tag != .linux and target.result.os.tag != .macos)
        @panic("WebSocket supports Linux and macOS targets");
    const websocket_module = if (websocket) b.addModule("zicomm_websocket", .{
        .root_source_file = b.path("src/transport/websocket/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "zicomm", .module = zicomm }},
    }) else null;
    if (websocket_module) |module| {
        for ([_][]const u8{ "libwebsockets", "ssl", "crypto" }) |name|
            module.linkSystemLibrary(name, .{ .use_pkg_config = .force, .preferred_link_mode = .dynamic });
    }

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
    for ([_][]const u8{"security"}) |name| {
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

    const engines_bench = b.step("native-bench", "Measure selected native transports on loopback");
    const engines_step = b.step("native-test", "Run selected native transport qualification");
    if (!native and !tls and !http2 and !websocket) {
        const missing = b.addFail("select -Dnative=true, -Dtls=true, -Dhttp2=true or -Dwebsocket=true to qualify native transports");
        engines_bench.dependOn(&missing.step);
        engines_step.dependOn(&missing.step);
    }
    const engine_tests = [_]struct { module: ?*std.Build.Module, name: []const u8 }{
        .{ .module = native_module, .name = "native" },
        .{ .module = if (tls) tls_module else null, .name = "tls" },
        .{ .module = http2_module, .name = "http2" },
        .{ .module = websocket_module, .name = "websocket" },
    };
    const tls_fixtures = if (tls_module != null or websocket) fixtures: {
        const certs = b.addSystemCommand(&.{"sh"});
        certs.has_side_effects = true;
        certs.addFileArg(b.path("tests/native/certs.sh"));
        const options = b.addOptions();
        options.addOptionPath("cert_dir", certs.addOutputDirectoryArg("zicomm-tls-test-certs"));
        break :fixtures options;
    } else null;
    for (engine_tests) |engine| {
        const module = engine.module orelse continue;
        const root = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/native/{s}.zig", .{engine.name})),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "zicomm", .module = zicomm },
                .{ .name = "engine", .module = module },
            },
        });
        if (module == tls_module or module == http2_module or module == websocket_module) root.addOptions("tls_fixtures", tls_fixtures.?);
        if (http2_module != null and module == http2_module.?) root.addImport("zicomm_tls", tls_module.?);
        const bench = b.addExecutable(.{
            .name = b.fmt("zicomm-{s}-bench", .{engine.name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("tests/native/{s}_bench.zig", .{engine.name})),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{
                    .{ .name = "zicomm", .module = zicomm },
                    .{ .name = "engine", .module = module },
                },
            }),
        });
        if (root.import_table.get("tls_fixtures")) |fixtures_module|
            bench.root_module.addImport("tls_fixtures", fixtures_module);
        if (http2_module != null and module == http2_module.?) bench.root_module.addImport("zicomm_tls", tls_module.?);
        engines_bench.dependOn(&b.addRunArtifact(bench).step);

        const tests = b.addTest(.{ .name = engine.name, .root_module = root });
        const run = b.addRunArtifact(tests);
        engines_step.dependOn(&run.step);
        b.default_step.dependOn(&run.step);
        test_step.dependOn(&run.step);
        b.step(b.fmt("{s}-test-build", .{engine.name}), "Compile native transport tests").dependOn(&tests.step);
    }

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
