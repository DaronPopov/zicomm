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

    const security = b.createModule(.{
        .root_source_file = b.path("src/security/root.zig"),
        .imports = &.{.{ .name = "zicomm", .module = zicomm }},
    });
    if (target.result.os.tag == .linux or target.result.os.tag == .macos) {
        const abi_options = b.addOptions();
        abi_options.addOption(bool, "native", native);
        abi_options.addOption(bool, "tls", tls or http2);
        abi_options.addOption(bool, "http2", http2);
        abi_options.addOption(bool, "websocket", websocket);
        const abi = b.createModule(.{
            .root_source_file = b.path("src/abi/native.zig"),
            .strip = b.option(bool, "strip", "Omit debug data from C ABI artifacts"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .pic = true,
            .imports = &.{.{ .name = "zicomm", .module = zicomm }},
        });
        abi.addOptions("abi_features", abi_options);
        abi.addImport("security", security);
        const static = b.addLibrary(.{ .name = "zicomm", .linkage = .static, .root_module = abi });
        const shared = b.addLibrary(.{
            .name = "zicomm",
            .linkage = .dynamic,
            .version = .{ .major = 1, .minor = 1, .patch = 0 },
            .root_module = abi,
        });
        shared.bundle_ubsan_rt = false;
        static.bundle_ubsan_rt = false;
        const exports = @embedFile("src/abi/exports.txt");
        var names = std.mem.tokenizeScalar(u8, exports, '\n');
        var controls: std.ArrayList(u8) = .empty;
        if (target.result.os.tag == .linux) {
            controls.appendSlice(b.allocator, "{ global:\n") catch @panic("OOM");
            while (names.next()) |name|
                controls.print(b.allocator, "    {s};\n", .{name}) catch @panic("OOM");
            controls.appendSlice(b.allocator, "local: *; };\n") catch @panic("OOM");
            shared.setVersionScript(b.addWriteFiles().add("zicomm.map", controls.items));
        } else {
            shared.install_name = "@rpath/libzicomm.1.dylib";
        }
        const install_static = b.addInstallArtifact(static, .{});
        const install_shared = b.addInstallArtifact(shared, .{});
        const install_header = b.addInstallHeaderFile(b.path("include/zicomm/zicomm.h"), "zicomm/zicomm.h");
        const install = b.step("native-library", "Install the C ABI libraries and headers");
        for ([_]*std.Build.Step{ &install_static.step, &install_shared.step, &install_header.step }) |step| {
            install.dependOn(step);
            b.getInstallStep().dependOn(step);
        }
        const install_static_only = b.step("native-static", "Install the static C ABI library and header");
        install_static_only.dependOn(&install_static.step);
        install_static_only.dependOn(&install_header.step);
        const qualify_abi = b.addSystemCommand(&.{"sh"});
        qualify_abi.addFileArg(b.path("tests/abi/qualify.sh"));
        qualify_abi.addArg(b.install_prefix);
        qualify_abi.addDirectoryArg(b.path("tests/abi"));
        qualify_abi.addFileArg(b.path("src/abi/exports.txt"));
        qualify_abi.step.dependOn(install);
        b.step("abi-test", "Run native C and C++ ABI qualification").dependOn(&qualify_abi.step);
        const abi_bench = b.addExecutable(.{
            .name = "zicomm-abi-bench",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/abi/bench.zig"),
                .target = target,
                .optimize = optimize,
                .link_libc = true,
                .imports = &.{.{ .name = "zicomm", .module = zicomm }},
            }),
        });
        abi_bench.root_module.addIncludePath(b.path("include"));
        abi_bench.root_module.linkLibrary(shared);
        b.step("abi-bench", "Compare direct Zig and C ABI performance").dependOn(&b.addRunArtifact(abi_bench).step);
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
    test_module.addImport("security", security);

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
    const legacy_options = b.addOptions();
    legacy_options.addOption(bool, "active_set", false);
    qualification.root_module.addOptions("qualification_options", legacy_options);
    for ([_][]const u8{ "bench", "stress" }) |mode| {
        const run = b.addRunArtifact(qualification);
        run.addArg(mode);
        if (b.args) |args| run.addArgs(args);
        b.step(mode, b.fmt("Run the {s} qualification mode", .{mode})).dependOn(&run.step);
    }

    const active_options = b.addOptions();
    active_options.addOption(bool, "active_set", true);
    const active_set = b.addExecutable(.{
        .name = "zicomm-active-set",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/qualify.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zicomm", .module = zicomm }},
        }),
    });
    active_set.root_module.addOptions("qualification_options", active_options);
    const run_active_set = b.addRunArtifact(active_set);
    if (b.args) |args| run_active_set.addArgs(args);
    b.step("active-set", "Run the bounded active-set qualification sweep").dependOn(&run_active_set.step);
}
