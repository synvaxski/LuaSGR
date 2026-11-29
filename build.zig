const std = @import("std");

const Kind = enum { exe, static, dynamic };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const kind = b.option(
        Kind,
        "kind",
        "Output type: exe, static or dynamic (exe is default)",
    ) orelse .exe;

    const noshared = b.option(bool, "noshared", "Can't open dynamic library?(false is default)") orelse false;
    // const external_libc = b.option(std.Build.LazyPath, "target_libc", "Custom Libc path(For os zig don't have libc)");

    const appname = b.option(
        []const u8,
        "appname",
        "Output name (default: sgr)",
    ) orelse "sgr";

    const mod = b.addModule("sgr", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Lua dep
    const lua_dep = b.dependency("zlua", .{
        .target = target,
        .optimize = optimize,
        .lang = .luajit,
    });
    // SDL dep
    const include_path = b.option(
        std.Build.LazyPath,
        "include_path",
        "SDK include dir (Android NDK sysroot/usr/include or iOS/macOS SDK)",
    );
    const library_path = b.option(
        std.Build.LazyPath,
        "library_path",
        "SDK library dir (Android NDK sysroot/usr/lib/<arch>/<api> or iOS/macOS SDK)",
    );
    const framework_path = b.option(
        std.Build.LazyPath,
        "framework_path",
        "SDK framework dir (cho macOS / iOS)",
    );
    const linkage: std.builtin.LinkMode = if (noshared) .static else .dynamic;

    const sdl = b.dependency("sdl", .{
        .optimize = .ReleaseSafe,
        .target = target,
        .linkage = linkage,
        .include_path = include_path,
        .library_path = library_path,
        .framework_path = framework_path,
    });
    const sdl_lib = sdl.artifact("SDL3");
    if (noshared) {
        var i: usize = 0;
        while (i < sdl_lib.root_module.c_macros.items.len) {
            if (std.mem.startsWith(u8, sdl_lib.root_module.c_macros.items[i], "-DSDL_STATIC_LIB")) {
                _ = sdl_lib.root_module.c_macros.swapRemove(i);
            } else {
                i += 1;
            }
        }
        sdl_lib.root_module.addCMacro("DLL_EXPORT", "1");
    } else {
        const install_sdl = b.addInstallArtifact(sdl_lib, .{
            .dest_dir = .{ .override = .bin },
        });
        b.getInstallStep().dependOn(&install_sdl.step);
    }
    const tsan = b.option(bool, "tsan", "Bật ThreadSanitizer khi chạy test") orelse false;

    const app_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "sgr", .module = mod },
            .{ .name = "sdl", .module = sdl.module("sdl3") },
            .{ .name = "zlua", .module = lua_dep.module("zlua") },
        },
        .sanitize_thread = tsan,
    });
    const options = b.addOptions();
    options.addOption(bool, "noshared", noshared);
    app_mod.addOptions("build_options", options);

    switch (kind) {
        .exe => {
            const exe = b.addExecutable(.{ .name = appname, .root_module = app_mod });
            exe.rdynamic = true;
            if (target.result.os.tag == .windows) exe.dll_export_fns = true;

            exe.link_gc_sections = false;
            b.installArtifact(exe);

            const run_step = b.step("run", "Run the app");
            const run_cmd = b.addRunArtifact(exe);
            run_step.dependOn(&run_cmd.step);
            run_cmd.step.dependOn(b.getInstallStep());
            run_cmd.addPassthruArgs();
        },
        .static, .dynamic => {
            const lib = b.addLibrary(.{
                .name = appname,
                .linkage = if (kind == .static) .static else .dynamic,
                .root_module = app_mod,
            });
            lib.link_gc_sections = false;
            if (target.result.os.tag == .windows) lib.dll_export_fns = true;
            b.installArtifact(lib);
        },
    }

    const mod_tests = b.addTest(.{ .root_module = mod });
    const app_tests = b.addTest(.{ .root_module = app_mod });
    app_tests.rdynamic = true;
    app_tests.link_gc_sections = false;
    if (target.result.os.tag == .windows) app_tests.dll_export_fns = true;

    const run_app_tests = b.addRunArtifact(app_tests);
    run_app_tests.has_side_effects = true; // luôn chạy lại, không dùng cache

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);
    test_step.dependOn(&run_app_tests.step);
}
