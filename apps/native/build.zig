//! Atomis in a window of its own, over gpuzi and Blinky.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const gpuzi = b.dependency("gpuzi", .{ .target = target, .optimize = optimize });
    const blinky = b.dependency("blinky", .{ .target = target, .optimize = optimize });
    // The module `blinky` has what is stable. The editor and the view are not yet, so this one has all.
    const header = b.addTranslateC(.{
        .root_source_file = b.path("src/blinky.h"),
        .target = target,
        .optimize = optimize,
    });
    header.addIncludePath(blinky.path("include"));
    const module = header.createModule();
    module.addIncludePath(blinky.path("include"));
    module.linkLibrary(blinky.artifact("blinky"));
    module.linkLibrary(blinky.artifact("blinky_lsp"));
    module.linkLibrary(blinky.artifact("blinky_vim"));
    const imports: []const std.Build.Module.Import = &.{
        .{ .name = "gpuzi", .module = gpuzi.module("gpuzi") },
        .{ .name = "blinky", .module = module },
        .{ .name = "blinky_grammars", .module = blinky.module("blinky_grammars") },
    };
    const root = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    const app = b.addExecutable(.{ .name = "atomis", .root_module = root });
    b.installArtifact(app);

    const bundle_step = b.step("bundle", "Make what a person installs. Its server goes in after it");
    @import("gpuzi").add_bundle(b, gpuzi, bundle_step, .{
        .program = app,
        .id = "atomis-gpuzi",
        .name = "Atomis Native",
        .version = "0.4.0",
        .icon = b.path("packing/icon.png"),
        .comment = "Write programs and see what they do",
        .category = "Development",
    });

    // The work of Blinky in each frame, without gpuzi.
    const bench_root = b.createModule(.{
        .root_source_file = b.path("src/bench.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    });
    const bench = b.addExecutable(.{ .name = "atomis_bench", .root_module = bench_root });
    const bench_step = b.step("bench", "Build the program that measures each frame");
    bench_step.dependOn(&b.addInstallArtifact(bench, .{}).step);

    // With the real server. It is a program of another repository, which nothing here builds.
    const server_path = b.option([]const u8, "server", "The program atomis-server for the tests") orelse
        "../atomis-blinky/apps/server-rs/target/debug/atomis-server";
    const real = b.addOptions();
    real.addOption([]const u8, "server", server_path);
    real.addOption([]const u8, "scratch", ".zig-cache/server-test");
    root.addOptions("test_server", real);

    const core = b.addTest(.{ .name = "core", .root_module = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    const core_step = b.step("core", "Test what needs no window");
    core_step.dependOn(&b.addRunArtifact(core).step);

    const with_server = b.addTest(.{ .name = "server", .root_module = b.createModule(.{
        .root_source_file = b.path("src/server_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    }) });
    with_server.root_module.addOptions("test_server", real);
    const tests = b.addTest(.{ .name = "window", .root_module = root });
    const test_step = b.step("test", "Use the window without a screen and without a server");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Each group is a process with a server of its own, so they run at the same time.
    const only = b.option([]const u8, "group", "Only these groups, with commas between them");
    const server_step = b.step("server", "Test with the real server of Atomis");
    for ([_][]const u8{ "python", "compiled", "tested", "files", "lost", "workspaces" }) |group| if (is_asked(only, group)) {
        _ = add_group(b, server_step, with_server, group);
    };
    const window_step = b.step("window", "Use the window with the real server of Atomis");
    for ([_][]const u8{ "window_run", "window_reads", "window_serves", "window_workspaces", "window_clangd", "window_rust", "window_zig", "window_go", "window_ts" }) |group| if (is_asked(only, group)) {
        _ = add_group(b, window_step, tests, group);
    };
    const pictures_step = b.step("pictures", "Draw the window to files of pixels, to look at them");
    const pictures = add_group(b, pictures_step, tests, "window_pictures");
    pictures.setEnvironmentVariable("ATOMIS_PICTURES", b.option([]const u8, "pictures", "The folder of the pictures") orelse ".zig-cache/pictures");
}

fn is_asked(only: ?[]const u8, group: []const u8) bool {
    var names = std.mem.splitScalar(u8, only orelse return true, ',');
    while (names.next()) |name| if (std.mem.eql(u8, name, group)) return true;
    return false;
}

fn add_group(b: *std.Build, step: *std.Build.Step, tests: *std.Build.Step.Compile, group: []const u8) *std.Build.Step.Run {
    const run = b.addRunArtifact(tests);
    run.setEnvironmentVariable("ATOMIS_TEST_GROUP", group);
    run.setName(b.fmt("server: {s}", .{group}));
    run.has_side_effects = true;
    run.setCwd(b.path("."));
    step.dependOn(&run.step);
    return run;
}
