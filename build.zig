const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The instrumenter runs on every keystroke of every Zig session, and a
    // Debug build took ~9 ms per file against ~1 ms optimised: more than the
    // incremental compile it feeds. `safe` unless a release mode is
    // asked for (`-Dinstrumenter-optimize=debug` to debug it), keeping the
    // safety checks since its input is whatever the user typed. The tests
    // keep the requested mode.
    const instrumenter_optimize = b.option(
        std.lang.Optimize,
        "instrumenter-optimize",
        "Optimization mode for runzig-instrument (default: safe)",
    ) orelse if (optimize == .debug) .safe else optimize;

    const instrumenter = b.addExecutable(.{
        .name = "runzig-instrument",
        .root_module = b.createModule(.{
            .root_source_file = b.path("zig/instrumenter/src/main.zig"),
            .target = target,
            .optimize = instrumenter_optimize,
        }),
    });
    b.installArtifact(instrumenter);

    const instrumenter_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("zig/instrumenter/src/AstAdapter.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const runtime_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("zig/runtime/runzig_runtime.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_step = b.step("test", "Run Zig instrumenter and runtime tests");
    test_step.dependOn(&b.addRunArtifact(instrumenter_tests).step);
    test_step.dependOn(&b.addRunArtifact(runtime_tests).step);

    // The runner of the sessions' tests, which nothing else here compiles.
    inline for (.{ .{ "passes", 0 }, .{ "leaks", 1 } }) |fixture| {
        const name, const exit_code = fixture;
        const tests = b.addTest(.{
            .name = "tests_" ++ name,
            .root_module = b.createModule(.{
                .root_source_file = b.path("zig/test-runner/fixtures/" ++ name ++ ".zig"),
                .target = target,
                .optimize = .debug,
            }),
            .test_runner = .{ .path = b.path("zig/test-runner/runzig_test_runner.zig"), .mode = .simple },
        });
        const run = b.addRunArtifact(tests);
        run.expectExitCode(exit_code);
        _ = run.captureStdErr(.{});
        test_step.dependOn(&run.step);
    }

    // Programs that broke only once instrumented: each is instrumented,
    // built against the real runtime in Debug as a session is, and must
    // compile and exit cleanly. With auto-inspect, and without where only
    // the log markers broke.
    inline for (.{
        .{ "undefined_assignment", true },
        .{ "deep_recursion", true },
        .{ "comptime_only", true },
        .{ "big_comptime_loop", true },
        .{ "big_comptime_loop", false },
        .{ "titlecase_paths", true },
        .{ "comptime_main", true },
        .{ "loop_captures", true },
        .{ "loop_captures", false },
    }) |fixture| {
        const name, const auto_inspect = fixture;
        const instrument = b.addRunArtifact(instrumenter);
        if (!auto_inspect) instrument.addArg("--no-auto-inspect");
        instrument.addArg("--input");
        instrument.addFileArg(b.path("zig/instrumenter/fixtures/" ++ name ++ ".zig"));
        instrument.addArg("--output");
        const generated = instrument.addOutputFileArg("main.zig");
        instrument.addArg("--source-map");
        _ = instrument.addOutputFileArg("map.json");
        _ = instrument.captureStdOut(.{});
        // The generated file imports the runtime by a sibling path.
        const session = b.addWriteFiles();
        _ = session.addCopyFile(b.path("zig/runtime/runzig_runtime.zig"), "runzig_runtime.zig");
        const program = b.addExecutable(.{
            .name = if (auto_inspect) name else name ++ "_no_auto_inspect",
            .root_module = b.createModule(.{
                .root_source_file = session.addCopyFile(generated, "main.zig"),
                .target = target,
                .optimize = .debug,
            }),
        });
        const run = b.addRunArtifact(program);
        run.expectExitCode(0);
        // Its prints and log markers are not the point; a crash still fails.
        _ = run.captureStdErr(.{});
        test_step.dependOn(&run.step);
    }
}
