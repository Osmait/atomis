//! What is known of the last run: its state, output, values, problems, tests and times. It takes the
//! events of the server, and leaves out the ones of a run that is not the current one.
const std = @import("std");
const wire = @import("wire.zig");
const output_zig = @import("output.zig");
const paths = @import("paths.zig");
const Allocator = std.mem.Allocator;
const Parsed = wire.Parsed;

const value_history_max = 20;
const runs_kept = 4;
const dependency_lines_max = 200;
/// A run takes these away when it starts. The ones of a language server stay.
const run_owners = [_][]const u8{ "compiler", "runtime", "atomis-instrumenter", "probes" };

pub const Value = struct {
    now: Parsed(wire.Value),
    /// Of this run, the newest at the end.
    history: std.ArrayList([]u8) = .empty,
    /// Of the document that it is about.
    version: u64,

    fn deinit(value: *Value, gpa: Allocator) void {
        value.now.deinit();
        for (value.history.items) |one| gpa.free(one);
        value.history.deinit(gpa);
    }
};

pub const Past = struct { number: u32, is_good: bool, ms: f64, summary: ?[4]u32 };

pub const Problem = struct { owner: []const u8, version: u64, own: *const wire.Problem };

pub const Run = struct {
    gpa: Allocator,
    state: wire.State = .idle,
    id: std.ArrayList(u8) = .empty,
    /// Of the document that the run is about.
    version: u64 = 0,
    /// The text changed since the values came.
    is_stale: bool = false,
    start_ms: u64 = 0,
    output: output_zig.Output,
    values: std.ArrayList(Value) = .empty,
    probes: ?Parsed(struct { probes: []wire.Probe }) = null,
    probes_version: u64 = 0,
    problems: std.ArrayList(struct { own: Parsed(wire.Problems), version: u64 }) = .empty,
    /// It grows when `problems` changes.
    problems_news: u32 = 0,
    tests: ?Parsed(struct { tests: []wire.Test }) = null,
    tests_version: u64 = 0,
    outcomes: std.ArrayList(Parsed(wire.Outcome)) = .empty,
    summary: ?Parsed(wire.Summary) = null,
    finished: ?Parsed(wire.Finished) = null,
    past: [runs_kept]Past = undefined,
    past_count: u32 = 0,
    runs: u32 = 0,
    was_failing: bool = false,
    /// The tests started to fail. Whoever opens their panel sets it back.
    opens_tests: bool = false,
    /// The run whose program takes what somebody types. The server says it before that run starts.
    reading_id: std.ArrayList(u8) = .empty,
    dependencies: ?Parsed(wire.Dependencies) = null,
    dependency_state: ?Parsed(wire.DependencyState) = null,
    dependency_lines: std.ArrayList([]u8) = .empty,

    pub fn init(gpa: Allocator) Run {
        return .{ .gpa = gpa, .output = .{ .gpa = gpa } };
    }

    pub fn deinit(run: *Run) void {
        run.clear_results();
        run.clear_values();
        for (run.problems.items) |one| one.own.deinit();
        run.problems.deinit(run.gpa);
        run.values.deinit(run.gpa);
        run.outcomes.deinit(run.gpa);
        run.output.deinit();
        run.id.deinit(run.gpa);
        run.reading_id.deinit(run.gpa);
        if (run.probes) |one| one.deinit();
        if (run.tests) |one| one.deinit();
        if (run.dependencies) |one| one.deinit();
        if (run.dependency_state) |one| one.deinit();
        for (run.dependency_lines.items) |one| run.gpa.free(one);
        run.dependency_lines.deinit(run.gpa);
    }

    fn clear_values(run: *Run) void {
        for (run.values.items) |*one| one.deinit(run.gpa);
        run.values.clearRetainingCapacity();
    }

    fn clear_results(run: *Run) void {
        run.output.clear();
        for (run.outcomes.items) |one| one.deinit();
        run.outcomes.clearRetainingCapacity();
        if (run.summary) |one| one.deinit();
        run.summary = null;
        if (run.finished) |one| one.deinit();
        run.finished = null;
    }

    fn start(run: *Run, id: []const u8, version: u64, now_ms: u64) !void {
        if (id.len > 0) {
            run.id.clearRetainingCapacity();
            try run.id.appendSlice(run.gpa, id);
        }
        run.version = version;
        run.start_ms = now_ms;
        run.clear_results();
        for (run_owners) |owner| run.drop_problems(owner);
    }

    fn drop_problems(run: *Run, owner: []const u8) void {
        for (run.problems.items, 0..) |one, index| {
            if (!std.mem.eql(u8, one.own.value.owner, owner)) continue;
            run.problems_news += 1;
            one.own.deinit();
            _ = run.problems.orderedRemove(index);
            return;
        }
    }

    fn is_current(run: *const Run, id: ?[]const u8) bool {
        return run.id.items.len > 0 and std.mem.eql(u8, run.id.items, id orelse return false);
    }

    /// Somebody wrote in a file.
    pub fn edited(run: *Run) void {
        run.is_stale = true;
    }

    /// Whether an event is about this run, or about the text as it is.
    fn follows(run: *Run, head: *const wire.Head, now: u64, now_ms: u64) !bool {
        if (run.is_current(head.runId)) return true;
        if (head.documentVersion != now) return false;
        if (head.runId) |id| try run.start(id, now, now_ms);
        return true;
    }

    /// True if it was an event of these. `now` is the version of the document that this app has.
    pub fn hear(run: *Run, head: *const wire.Head, bytes: []const u8, now: u64, now_ms: u64) !bool {
        const gpa = run.gpa;
        const Kind = enum {
            @"run.state",
            @"probe.catalog",
            probe_value,
            output,
            diagnostics,
            @"test.catalog",
            @"test.result",
            @"test.summary",
            @"stdin.open",
            @"run.finished",
            @"deps.catalog",
            @"deps.state",
            @"deps.output",
        };
        const kind = std.meta.stringToEnum(Kind, head.type) orelse return false;
        const version = head.documentVersion orelse now;
        switch (kind) {
            .@"run.state" => {
                if (version != now and !run.is_current(head.runId)) return true;
                const state = std.meta.stringToEnum(wire.State, head.state orelse "") orelse return true;
                run.state = state;
                if (state == .instrumenting) try run.start(head.runId orelse "", version, now_ms);
                if (state == .succeeded and version == now) run.is_stale = false;
            },
            .output => {
                if (!try run.follows(head, now, now_ms)) return true;
                const event: Parsed(wire.Output) = try wire.parse(wire.Output, gpa, bytes);
                defer event.deinit();
                const own = &event.value;
                try run.output.add(if (own.category == .@"error") .wrong else .program, own.chunk, now_ms -| run.start_ms, own.sourceLocation);
            },
            .probe_value => {
                if (!try run.follows(head, now, now_ms)) return true;
                try run.add_value(try wire.parse(wire.Value, gpa, bytes), version);
                if (version == now) run.is_stale = false;
            },
            .@"probe.catalog" => {
                if (version != now and version != run.version) return true;
                const event = try wire.parse(struct { probes: []wire.Probe }, gpa, bytes);
                if (run.probes) |old| old.deinit();
                run.probes = .{ .arena = event.arena, .value = .{ .probes = event.value.probes } };
                run.probes_version = version;
                var index = run.values.items.len;
                while (index > 0) {
                    index -= 1;
                    if (run.probe_of(run.values.items[index].now.value.probeId) != null) continue;
                    var gone = run.values.orderedRemove(index);
                    gone.deinit(gpa);
                }
            },
            .diagnostics => {
                if (version != now and version != run.version) return true;
                const event = try wire.parse(wire.Problems, gpa, bytes);
                errdefer event.deinit();
                run.drop_problems(event.value.owner);
                try run.problems.append(gpa, .{ .own = event, .version = version });
                run.problems_news += 1;
            },
            .@"test.catalog" => {
                if (version != now and version != run.version) return true;
                const event = try wire.parse(struct { tests: []wire.Test }, gpa, bytes);
                if (run.tests) |old| old.deinit();
                run.tests = .{ .arena = event.arena, .value = .{ .tests = event.value.tests } };
                run.tests_version = version;
            },
            .@"test.result" => {
                if (!try run.follows(head, now, now_ms)) return true;
                const event = try wire.parse(wire.Outcome, gpa, bytes);
                errdefer event.deinit();
                for (run.outcomes.items) |*one| {
                    if (!std.mem.eql(u8, one.value.testId orelse one.value.name, event.value.testId orelse event.value.name)) continue;
                    one.deinit();
                    one.* = event;
                    return true;
                }
                try run.outcomes.append(gpa, event);
            },
            .@"test.summary" => {
                if (!run.is_current(head.runId)) return true;
                const event = try wire.parse(wire.Summary, gpa, bytes);
                if (run.summary) |old| old.deinit();
                run.summary = event;
            },
            .@"stdin.open" => {
                if (version != now) return true;
                run.reading_id.clearRetainingCapacity();
                try run.reading_id.appendSlice(gpa, head.runId orelse "");
            },
            .@"run.finished" => {
                if (!run.is_current(head.runId)) return true;
                const event = try wire.parse(wire.Finished, gpa, bytes);
                if (run.finished) |old| old.deinit();
                run.finished = event;
                run.finish(&event.value.result);
                // A good program would only look wrong, as its last lines are not there either.
                if (event.value.result.stopped_because()) |why| try run.output.add(.wrong, why, now_ms -| run.start_ms, null);
            },
            .@"deps.catalog" => {
                const event = try wire.parse(wire.Dependencies, gpa, bytes);
                if (run.dependencies) |old| old.deinit();
                run.dependencies = event;
            },
            .@"deps.state" => {
                const event = try wire.parse(wire.DependencyState, gpa, bytes);
                if (run.dependency_state) |old| old.deinit();
                run.dependency_state = event;
                if (event.value.state == .installing or event.value.state == .removing) {
                    for (run.dependency_lines.items) |one| gpa.free(one);
                    run.dependency_lines.clearRetainingCapacity();
                }
            },
            .@"deps.output" => {
                const text = try output_zig.clean(gpa, head.chunk orelse "");
                errdefer gpa.free(text);
                try run.dependency_lines.append(gpa, text);
                if (run.dependency_lines.items.len > dependency_lines_max) gpa.free(run.dependency_lines.orderedRemove(0));
            },
        }
        return true;
    }

    fn add_value(run: *Run, event: Parsed(wire.Value), version: u64) !void {
        const gpa = run.gpa;
        errdefer event.deinit();
        const text = try gpa.dupe(u8, event.value.preview);
        errdefer gpa.free(text);
        const own = run.value_of(event.value.probeId) orelse blk: {
            try run.values.append(gpa, .{ .now = event, .version = version });
            break :blk &run.values.items[run.values.items.len - 1];
        };
        if (own.now.arena != event.arena) {
            if (!std.mem.eql(u8, own.now.value.runId, event.value.runId)) {
                for (own.history.items) |one| gpa.free(one);
                own.history.clearRetainingCapacity();
            }
            own.now.deinit();
            own.now = event;
            own.version = version;
        }
        if (own.history.items.len == value_history_max) gpa.free(own.history.orderedRemove(0));
        own.history.append(gpa, text) catch gpa.free(text);
    }

    fn finish(run: *Run, ended: *const wire.Result) void {
        if (ended.cancelled) return;
        if (ended.did_run()) run.drop_older_values();
        const summary: ?*const wire.Summary = if (run.summary) |*one| &one.value else null;
        const is_failing = if (summary) |one| one.failed + one.leaked > 0 else false;
        run.runs += 1;
        std.mem.copyBackwards(Past, run.past[1..], run.past[0 .. runs_kept - 1]);
        run.past[0] = .{
            .number = run.runs,
            .is_good = ended.is_good() and !is_failing,
            .ms = ended.executionMs,
            .summary = if (summary) |one| .{ one.passed, one.failed, one.skipped, one.leaked } else null,
        };
        run.past_count = @min(run.past_count + 1, runs_kept);
        // Whoever closed the panel with a red test does not get it again.
        run.opens_tests = run.opens_tests or (is_failing and !run.was_failing);
        run.was_failing = is_failing;
    }

    /// What this run did not make was made by another program, or with another input.
    fn drop_older_values(run: *Run) void {
        var index = run.values.items.len;
        while (index > 0) {
            index -= 1;
            if (!run.is_older(&run.values.items[index])) continue;
            var gone = run.values.orderedRemove(index);
            gone.deinit(run.gpa);
        }
    }

    /// Nothing will say how the run ended.
    pub fn lose(run: *Run) void {
        if (run.state.is_active() or run.state == .debouncing) run.state = .cancelled;
        if (run.dependency_state) |*one| one.value.state = .idle;
    }

    // What the panels ask -------------------------------------------------------------------------

    pub fn value_of(run: *const Run, probe_id: []const u8) ?*Value {
        for (run.values.items) |*one| if (std.mem.eql(u8, one.now.value.probeId, probe_id)) return one;
        return null;
    }

    /// An older run made it, and this one did not come there: not yet, or never.
    pub fn is_older(run: *const Run, value: *const Value) bool {
        return !run.is_current(value.now.value.runId);
    }

    pub fn probe_of(run: *const Run, probe_id: []const u8) ?*const wire.Probe {
        const probes = run.probes orelse return null;
        for (probes.value.probes) |*one| if (std.mem.eql(u8, one.probeId, probe_id)) return one;
        return null;
    }

    pub fn is_reading(run: *const Run) bool {
        return run.state.is_active() and run.reading_id.items.len > 0 and run.is_current(run.reading_id.items);
    }

    pub fn result(run: *const Run) ?*const wire.Result {
        return if (run.finished) |*one| &one.value.result else null;
    }

    pub fn all_tests(run: *const Run) []const wire.Test {
        return if (run.tests) |one| one.value.tests else &.{};
    }

    pub fn outcome_of(run: *const Run, test_id: []const u8) ?*const wire.Outcome {
        for (run.outcomes.items) |*one| if (std.mem.eql(u8, one.value.testId orelse one.value.name, test_id)) return &one.value;
        return null;
    }

    /// The tests that ran and did not fail. If the program ends before them, there are none.
    pub fn good_count(run: *const Run) u32 {
        var count: u32 = 0;
        for (run.all_tests()) |*one| {
            if (run.outcome_of(one.testId)) |outcome| count += @intFromBool(!outcome.is_failing());
        }
        return count;
    }

    pub fn failing_count(run: *const Run) u32 {
        var count: u32 = 0;
        for (run.all_tests()) |*one| {
            if (run.outcome_of(one.testId)) |outcome| count += @intFromBool(outcome.is_failing());
        }
        return count;
    }

    pub fn fails(run: *const Run, arena: Allocator, entry: []const u8) ![]paths.Fails {
        var list: std.ArrayList(paths.Fails) = .empty;
        for (run.all_tests()) |*one| {
            const outcome = run.outcome_of(one.testId) orelse continue;
            if (!outcome.is_failing()) continue;
            const path = wire.path_of(one.path, entry);
            for (list.items) |*known| {
                if (!std.mem.eql(u8, known.path, path)) continue;
                known.count += 1;
                break;
            } else try list.append(arena, .{ .path = path, .count = 1 });
        }
        return list.items;
    }

    /// Of every owner, each one once: a compiler and a language server may say the same.
    pub fn all_problems(run: *const Run, arena: Allocator, entry: []const u8) ![]Problem {
        var list: std.ArrayList(Problem) = .empty;
        for (run.problems.items) |*group| next: for (group.own.value.diagnostics) |*one| {
            for (list.items) |known| if (is_same_problem(known.own, one, entry)) continue :next;
            try list.append(arena, .{ .owner = group.own.value.owner, .version = group.version, .own = one });
        };
        return list.items;
    }
};

pub fn is_same_problem(left: *const wire.Problem, right: *const wire.Problem, entry: []const u8) bool {
    return left.line == right.line and left.column == right.column and left.severity == right.severity and
        std.mem.eql(u8, wire.path_of(left.path, entry), wire.path_of(right.path, entry)) and
        std.mem.eql(u8, left.message, right.message);
}

// Lines that move ---------------------------------------------------------------------------------

/// How the lines of a file moved with each version, so that what a run said of an old text is found in
/// the new one.
pub const Moves = struct {
    list: std.ArrayList(Move) = .empty,

    const Move = struct { version: u64, start: u32, old_end: u32, new_end: u32 };
    const moves_max = 4096;

    pub fn deinit(moves: *Moves, gpa: Allocator) void {
        moves.list.deinit(gpa);
    }

    /// The text of `version` came from another one.
    pub fn add(moves: *Moves, gpa: Allocator, version: u64, old: []const u8, new: []const u8) !void {
        const least = @min(old.len, new.len);
        const start = std.mem.findDiff(u8, old, new) orelse return;
        var end: usize = 0;
        while (end < least - start and old[old.len - end - 1] == new[new.len - end - 1]) end += 1;
        const line: u32 = @intCast(std.mem.countScalar(u8, new[0..start], '\n'));
        const old_lines = std.mem.countScalar(u8, old[start .. old.len - end], '\n');
        const new_lines = std.mem.countScalar(u8, new[start .. new.len - end], '\n');
        if (old_lines == new_lines) return;
        // A line that is pushed whole, by a break at its start, moves with its text.
        const is_at_start = start == 0 or new[start - 1] == '\n';
        const first = if (is_at_start and old_lines == 0) line else line + 1;
        if (moves.list.items.len == moves_max) _ = moves.list.orderedRemove(0);
        try moves.list.append(gpa, .{
            .version = version,
            .start = first,
            .old_end = first + @as(u32, @intCast(old_lines)),
            .new_end = first + @as(u32, @intCast(new_lines)),
        });
    }

    /// Where a line of a version is now, both from 1. Null if it was taken away.
    pub fn now_of(moves: *const Moves, version: u64, line: u32) ?u32 {
        var at = line -| 1;
        for (moves.list.items) |move| {
            if (move.version <= version or at < move.start) continue;
            if (at < move.old_end) return null;
            at = at - move.old_end + move.new_end;
        }
        return at + 1;
    }
};

const testing = std.testing;

fn say(run: *Run, now: u64, text: []const u8) !void {
    const head = try wire.parse(wire.Head, testing.allocator, text);
    defer head.deinit();
    try testing.expect(try run.hear(&head.value, text, now, 1000));
}

test "a run from its start to its end" {
    var run: Run = .init(testing.allocator);
    defer run.deinit();
    try say(&run, 1,
        \\{"type":"run.state","documentVersion":1,"runId":"a","state":"instrumenting"}
    );
    try say(&run, 1,
        \\{"type":"probe.catalog","documentVersion":1,"probes":[{"probeId":"p","name":"x","insertionByte":4},{"probeId":"q"}]}
    );
    for (0..25) |index| {
        var room: [256]u8 = undefined;
        try say(&run, 1, try std.fmt.bufPrint(&room, "{{\"type\":\"probe_value\",\"documentVersion\":1,\"runId\":\"a\",\"probeId\":\"p\",\"line\":2,\"preview\":\"{d}\",\"count\":{d}}}", .{ index, index + 1 }));
    }
    try say(&run, 1,
        \\{"type":"output","documentVersion":1,"runId":"a","stream":"stdout","category":"program","chunk":"hi\n"}
    );
    // The text changed, and what the run says goes on being of it. Another run is not seen.
    try say(&run, 2,
        \\{"type":"output","documentVersion":1,"runId":"a","stream":"stderr","category":"error","chunk":"bad\n"}
    );
    try say(&run, 2,
        \\{"type":"output","documentVersion":1,"runId":"old","chunk":"never\n"}
    );
    try say(&run, 2,
        \\{"type":"run.finished","documentVersion":1,"runId":"a","result":{"executionMs":2.5,"exitCode":0,"signal":null,"timedOut":false,"cancelled":false}}
    );
    try testing.expectEqual(2, run.output.entries.items.len);
    try testing.expectEqual(.wrong, run.output.entries.items[1].kind);
    const value = run.value_of("p").?;
    try testing.expectEqual(25, value.now.value.count);
    try testing.expectEqual(20, value.history.items.len);
    try testing.expectEqualStrings("24", value.history.items[19]);
    try testing.expect(run.result().?.is_good() and run.past[0].is_good);
    // The next one starts with nothing, and a value that has no probe any more goes away.
    try say(&run, 2,
        \\{"type":"run.state","documentVersion":2,"runId":"b","state":"instrumenting"}
    );
    try testing.expectEqual(0, run.output.entries.items.len);
    try testing.expectEqual(null, run.result());
    try testing.expectEqual(1, run.values.items.len);
    try say(&run, 2,
        \\{"type":"probe.catalog","documentVersion":2,"probes":[{"probeId":"q"}]}
    );
    try testing.expectEqual(0, run.values.items.len);
}

test "a run that Atomis stopped says why" {
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "stdout limit exceeded", "wrote more" },
        .{ "stderr limit exceeded", "wrote more" },
        .{ "probes limit exceeded", "too many values" },
        .{ "execution timeout", null },
        .{ "abnormal exit", null },
    }) |case| {
        var run: Run = .init(testing.allocator);
        defer run.deinit();
        try say(&run, 1,
            \\{"type":"run.state","documentVersion":1,"runId":"a","state":"instrumenting"}
        );
        const said = try std.fmt.allocPrint(testing.allocator,
            \\{{"type":"run.finished","documentVersion":1,"runId":"a","result":{{"executionMs":5,"exitCode":null,"signal":"SIGTERM","reason":"{s}"}}}}
        , .{case[0]});
        defer testing.allocator.free(said);
        try say(&run, 1, said);
        const entries = run.output.entries.items;
        if (case[1]) |why| {
            try testing.expectEqual(1, entries.len);
            try testing.expectEqual(.wrong, entries[0].kind);
            try testing.expect(std.mem.indexOf(u8, entries[0].text, why) != null);
        } else try testing.expectEqual(0, entries.len);
    }
}

test "a value of the run before is old, and goes away when the program ends" {
    var run: Run = .init(testing.allocator);
    defer run.deinit();
    const start =
        \\{"type":"run.state","documentVersion":1,"runId":"RUN","state":"instrumenting"}
    ;
    const value =
        \\{"type":"probe_value","documentVersion":1,"runId":"RUN","probeId":"p","line":2,"preview":"35","count":1}
    ;
    const end =
        \\{"type":"run.finished","documentVersion":1,"runId":"RUN","result":{"executionMs":1,"exitCode":0,"signal":null,"timedOut":false,"cancelled":false}}
    ;
    // The compiler refused it, or somebody stopped it, so no program said that the line does not run.
    const refused =
        \\{"type":"run.finished","documentVersion":1,"runId":"RUN","result":{"executionMs":0,"exitCode":1,"signal":null,"timedOut":false,"cancelled":false}}
    ;
    const stopped =
        \\{"type":"run.finished","documentVersion":1,"runId":"RUN","result":{"executionMs":1,"exitCode":0,"signal":null,"timedOut":false,"cancelled":true}}
    ;
    for ([_][]const u8{ start, value, end }) |event| try say_of(&run, "a", event);
    try testing.expect(!run.is_older(run.value_of("p").?));
    for ([_][]const u8{ "b", "c" }, [_][]const u8{ refused, stopped }) |id, last| {
        try say_of(&run, id, start);
        try testing.expect(run.is_older(run.value_of("p").?));
        try say_of(&run, id, last);
        try testing.expect(run.is_older(run.value_of("p").?));
    }
    for ([_][]const u8{ start, end }) |event| try say_of(&run, "d", event);
    try testing.expectEqual(null, run.value_of("p"));
}

fn say_of(run: *Run, id: []const u8, event: []const u8) !void {
    const text = try std.mem.replaceOwned(u8, testing.allocator, event, "RUN", id);
    defer testing.allocator.free(text);
    try say(run, 1, text);
}

test "a program that reads: the server says it before the run starts" {
    var run: Run = .init(testing.allocator);
    defer run.deinit();
    for ([_][]const u8{ "a", "b" }) |id| {
        var room: [256]u8 = undefined;
        try say(&run, 1, try std.fmt.bufPrint(&room, "{{\"type\":\"stdin.open\",\"documentVersion\":1,\"runId\":\"{s}\"}}", .{id}));
        try testing.expect(!run.is_reading());
        for ([_][]const u8{ "instrumenting", "running" }) |state| {
            try say(&run, 1, try std.fmt.bufPrint(&room, "{{\"type\":\"run.state\",\"documentVersion\":1,\"runId\":\"{s}\",\"state\":\"{s}\"}}", .{ id, state }));
            try testing.expect(run.is_reading());
        }
        try say(&run, 1, try std.fmt.bufPrint(&room, "{{\"type\":\"run.state\",\"documentVersion\":1,\"runId\":\"{s}\",\"state\":\"succeeded\"}}", .{id}));
        try testing.expect(!run.is_reading());
    }
}

test "problems: a run takes its own away, and each one is seen once" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var run: Run = .init(testing.allocator);
    defer run.deinit();
    try say(&run, 1,
        \\{"type":"diagnostics","documentVersion":1,"owner":"compiler","diagnostics":[{"message":"no","line":2,"column":3},{"message":"other","line":2,"column":3,"severity":"warning"}]}
    );
    try say(&run, 1,
        \\{"type":"diagnostics","documentVersion":1,"owner":"zls","diagnostics":[{"message":"no","path":"src/main.zig","line":2,"column":3},{"message":"no","path":"src/b.zig","line":2,"column":3}]}
    );
    try testing.expectEqual(3, (try run.all_problems(arena.allocator(), "main.zig")).len);
    try say(&run, 1,
        \\{"type":"run.state","documentVersion":1,"runId":"a","state":"instrumenting"}
    );
    const left = try run.all_problems(arena.allocator(), "main.zig");
    try testing.expectEqual(2, left.len);
    try testing.expectEqualStrings("zls", left[0].owner);
}

test "the panel of the tests opens when they start to fail" {
    var run: Run = .init(testing.allocator);
    defer run.deinit();
    try say(&run, 1,
        \\{"type":"test.catalog","documentVersion":1,"tests":[{"testId":"1","path":"src/a_test.py","name":"one","line":3},{"testId":"2","path":"src/a_test.py","name":"two","line":9}]}
    );
    const expected = [_]bool{ true, false, false, true };
    for ([_]u32{ 1, 1, 0, 2 }, expected, 0..) |failed, opens, index| {
        var room: [256]u8 = undefined;
        const id = "abcd"[index..][0..1];
        try say(&run, 1, try std.fmt.bufPrint(&room, "{{\"type\":\"run.state\",\"documentVersion\":1,\"runId\":\"{s}\",\"state\":\"instrumenting\"}}", .{id}));
        if (failed > 0) try say(&run, 1, try std.fmt.bufPrint(&room, "{{\"type\":\"test.result\",\"documentVersion\":1,\"runId\":\"{s}\",\"testId\":\"2\",\"name\":\"two\",\"status\":\"failed\",\"durationMs\":1,\"message\":\"m\"}}", .{id}));
        try say(&run, 1, try std.fmt.bufPrint(&room, "{{\"type\":\"test.summary\",\"documentVersion\":1,\"runId\":\"{s}\",\"passed\":1,\"failed\":{d}}}", .{ id, failed }));
        try say(&run, 1, try std.fmt.bufPrint(&room, "{{\"type\":\"run.finished\",\"documentVersion\":1,\"runId\":\"{s}\",\"result\":{{\"exitCode\":0}}}}", .{id}));
        try testing.expectEqual(opens, run.opens_tests);
        try testing.expectEqual(@min(failed, 1), run.failing_count());
        run.opens_tests = false;
    }
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const fails = try run.fails(arena.allocator(), "main.py");
    try testing.expectEqualStrings("a_test.py", fails[0].path);
    try testing.expectEqual(4, run.past_count);
    try testing.expectEqual(4, run.past[0].number);
}

test "lines that move with the text" {
    const gpa = testing.allocator;
    var moves: Moves = .{};
    defer moves.deinit(gpa);
    const one = "a\nb\nc\nd\n";
    const two = "a\nnew\nb\nc\nd\n";
    const three = "a\nnew\nb, longer\nd\n";
    const four = "a\nnew\nb, lo\nnger\nd\n";
    try moves.add(gpa, 2, one, two);
    try testing.expectEqual(1, moves.now_of(1, 1));
    try testing.expectEqual(3, moves.now_of(1, 2));
    try moves.add(gpa, 3, two, three);
    try testing.expectEqual(4, moves.now_of(1, 4));
    try testing.expectEqual(null, moves.now_of(1, 3));
    try testing.expectEqual(3, moves.now_of(2, 3));
    try moves.add(gpa, 4, three, four);
    try testing.expectEqual(5, moves.now_of(1, 4));
    try testing.expectEqual(3, moves.now_of(1, 2));
    // What was said of the last text is where it says.
    try testing.expectEqual(4, moves.now_of(4, 4));
}
