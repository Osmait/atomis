//! What is around the text, without a server: what a run says beside the lines, where a press goes, the
//! tree, the layout, the themes and the other devices.
const std = @import("std");
const c = @import("blinky");
const gpuzi = @import("gpuzi");
const action_zig = @import("action.zig");
const look = @import("look.zig");
const window = @import("window_test.zig");
const Server = @import("server.zig").Server;
const Stage = window.Stage;
const expect_text = window.expect_text;
const testing = std.testing;
const gpa = testing.allocator;

fn letters_in(stage: *Stage, color: gpuzi.Color) u32 {
    var count: u32 = 0;
    for (stage.app.shown()) |shape| count += @intFromBool(shape.kind == .letter and std.meta.eql(shape.color, color));
    return count;
}

fn boxes_in(stage: *Stage, color: gpuzi.Color) u32 {
    var count: u32 = 0;
    for (stage.app.shown()) |shape| count += @intFromBool(shape.kind != .letter and std.meta.eql(shape.color, color));
    return count;
}

/// The ones under or through some text, of one colour.
fn lines_in(stage: *Stage, color: gpuzi.Color) u32 {
    var count: u32 = 0;
    for (stage.app.shown()) |shape| count += @intFromBool(shape.kind != .letter and shape.bounds[3] < 4 and shape.bounds[2] > 20 and std.meta.eql(shape.color, color));
    return count;
}

fn says(stage: *Stage, events: []const []const u8) !void {
    for (events) |event| try stage.client.hear_event(event);
    stage.client.news += 1;
    try stage.hears();
    try stage.run(&.{});
}

const program = "total = 40\nprint(total)\ndef test_a():\n    pass\ndef test_b():\n    assert 0\nend = é😀$\n";
const a_run = [_][]const u8{
    \\{"type":"run.state","documentVersion":1,"runId":"r","state":"instrumenting"}
    ,
    \\{"type":"probe.catalog","documentVersion":1,"probes":[{"probeId":"p","path":"src/main.py","name":"total","insertionByte":4,"originalRange":{"startLine":1}},{"probeId":"q","path":"src/main.py","name":"other","originalRange":{"startLine":4}}]}
    ,
    \\{"type":"probe_value","documentVersion":1,"runId":"r","probeId":"p","path":"src/main.py","line":1,"name":"total","typeName":"int","preview":"41","count":1}
    ,
    \\{"type":"probe_value","documentVersion":1,"runId":"r","probeId":"p","path":"src/main.py","line":1,"name":"total","typeName":"int","preview":"42","count":2}
    ,
    \\{"type":"output","documentVersion":1,"runId":"r","stream":"stdout","category":"program","chunk":"hello\n","sourceLocation":{"path":"src/main.py","line":2,"column":1}}
    ,
    \\{"type":"test.catalog","documentVersion":1,"tests":[{"testId":"a","path":"src/main.py","name":"test_a","line":3},{"testId":"b","path":"src/main.py","name":"test_b","line":5}]}
    ,
    \\{"type":"test.result","documentVersion":1,"runId":"r","testId":"a","name":"test_a","status":"passed","durationMs":0.01}
    ,
    \\{"type":"test.result","documentVersion":1,"runId":"r","testId":"b","name":"test_b","status":"failed","message":"0 is false"}
    ,
    \\{"type":"test.summary","documentVersion":1,"runId":"r","passed":1,"failed":1}
    ,
    \\{"type":"diagnostics","documentVersion":1,"owner":"atomis-instrumenter","diagnostics":[{"message":"bad letter","severity":"error","line":7,"column":10,"path":"src/main.py"}]}
    ,
    \\{"type":"run.state","documentVersion":1,"runId":"r","state":"runtime_error"}
    ,
    \\{"type":"run.finished","documentVersion":1,"runId":"r","result":{"exitCode":1,"executionMs":3,"compilationMs":0}}
    ,
};

test "a run beside its lines: values, logs, tests and errors, in their colours" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", program }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try says(&stage, &a_run);
    const p = &look.now.p;
    try stage.expect_seen("42 : int ×2");
    try stage.expect_seen("⇢ hello");
    try stage.expect_seen("✓ ok");
    try stage.expect_seen("✗ 0 is false");
    try stage.expect_seen("× bad letter");
    // The line of the failed test and the one of the error are tinted, and the error has its wave.
    try testing.expect(boxes_in(&stage, look.now.red_dim) >= 2);
    const fault = stage.model().help.faults.items;
    try testing.expectEqual(1, fault.len);
    try testing.expectEqual(std.mem.find(u8, program, "$").?, stage.model().help.problem_from(0, true).?);
    try testing.expect(boxes_in(&stage, p.red) >= 1);
    try testing.expect(letters_in(&stage, p.red) >= "✗0isfalse×badletter".len / 2);
    try testing.expect(letters_in(&stage, p.green) >= 2);
    const value = stage.find("42 : int ×2").?;
    try stage.rests(value.x + 10, value.y + 5, 400);
    try testing.expect(stage.model().help.is_telling);
    try testing.expectEqualStrings("total: int\n41\n42", stage.model().help.words.items);
    // Another base, by its key and only for numbers.
    try stage.press("ctrl+2");
    try stage.expect_seen("0x2A : int ×2");
    try stage.expect_seen("⇢ hello");
    try stage.press("ctrl+1");
    // The numbers of the two tests have their colours, over the ones of the notes.
    try testing.expect(letters_in(&stage, p.green) >= 2 and letters_in(&stage, p.red) > "✗0isfalse×badletter".len - 4);
    // The folder of a test that fails says so.
    try stage.expect_seen("1 failed test");
    try testing.expectEqual(0, lines_in(&stage, p.dim));
    // It goes down with its line, and it is old.
    const before = stage.find("⇢ hello").?.y;
    try stage.press("ctrl+home");
    try stage.press("enter");
    try stage.expect_seen("42 : int ×2");
    try testing.expect(lines_in(&stage, p.dim) >= 1);
    try testing.expectApproxEqAbs(before + @as(f32, @floatFromInt(look.now.row)), stage.find("⇢ hello").?.y, 0.5);
}

test "another theme is seen in the code at once" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", program }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    const dark = look.now.p.text;
    try testing.expect(letters_in(&stage, dark) > 0);
    try stage.press("ctrl+,");
    try stage.clicks("Appearance");
    try stage.clicks("Latte");
    try testing.expect(!std.meta.eql(dark, look.now.p.text));
    try testing.expectEqual(0, letters_in(&stage, dark));
}

test "tests that did not run are not good ones" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", program }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    // The program ends before the tests: there is a summary, and nothing about any of them.
    for (a_run) |line| {
        if (std.mem.find(u8, line, "\"type\":\"test.result\"") == null) try says(&stage, &.{line});
    }
    try stage.expect_seen("—/2");
    try stage.expect_seen("2 did not run");
    try testing.expect(!stage.sees("2/2"));
}

test "a press on what a run said goes to its line, to the letter" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", program }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try says(&stage, &a_run);
    // The tests opened by themselves, as one fails.
    try stage.expect_seen("1/2");
    try stage.clicks("test test_b");
    try testing.expectEqual(4, stage.model().cursor_position().line);
    try stage.press("ctrl+t");
    try stage.clicks("b.py");
    try expect_text(stage.model(), "b = 1\n");
    try stage.clicks("hello");
    try testing.expectEqualStrings("main.py", stage.files.current().path);
    try testing.expectEqual(1, stage.model().cursor_position().line);
    // Its line stays marked.
    try testing.expect(boxes_in(&stage, look.mix(look.now.editor, look.now.p.mauve, 0.1)) >= 1);
    // The parser of Python counts in UTF-16, where the face before it is two.
    try stage.press("ctrl+shift+m");
    try stage.press("enter");
    const at = stage.model().selected()[0].cursor;
    try testing.expectEqual(std.mem.find(u8, program, "$").?, at);
}

test "a dot beside the numbers chooses a value by hand" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", program }});
    defer stage.deinit();
    try says(&stage, &a_run);
    try testing.expectEqual(0, stage.client.probes.slice().len);
    const first = stage.find("42 : int ×2").?;
    const gutter = 238 + 8;
    try stage.clicks_at(.left, gutter, first.y + 5);
    try testing.expectEqual(1, stage.client.probes.slice().len);
    try stage.clicks_at(.left, gutter, first.y + 5);
    try testing.expectEqual(0, stage.client.probes.slice().len);
}

test "the tree makes, renames and deletes, and the entry stays" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "a = 1\n" }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try stage.clicks("Tree actions");
    try stage.clicks("New file");
    try stage.write("lib/c.py");
    try stage.press("enter");
    try stage.expect_seen("tab lib/c.py");
    try stage.expect_seen("lib");
    try stage.clicks("b.py");
    try stage.clicks("Tree actions");
    try stage.clicks("Rename file");
    try stage.press("ctrl+a");
    try stage.write("d.py");
    try stage.press("enter");
    try stage.expect_seen("tab d.py");
    try testing.expect(stage.client.session.?.find("b.py") == null);
    try stage.clicks("Tree actions");
    try stage.clicks("Delete file");
    try stage.expect_seen("Delete src/d.py?");
    try stage.clicks("Delete file");
    try testing.expect(stage.client.session.?.find("d.py") == null);
    try testing.expect(!stage.sees("d.py"));
    // The entry cannot go away.
    try stage.clicks("main.py");
    try stage.clicks("Tree actions");
    try stage.clicks("Delete file");
    try testing.expect(stage.client.session.?.find("main.py") != null);
}

test "a folder gets another name with all that it has, and goes away whole" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "a = 1\n" }, .{ "lib/a.py", "b = 1\n" }, .{ "lib/deep/b.py", "c = 1\n" }, .{ "library.py", "d = 1\n" } });
    defer stage.deinit();
    const session = &stage.client.session.?;
    try stage.clicks("lib/deep");
    try stage.clicks("lib/a.py");
    try stage.write("x");
    try stage.clicks_with(.right, "lib");
    try testing.expect(!stage.sees("Open"));
    try stage.clicks("Rename");
    // What cannot be, and why is said.
    for ([_][2][]const u8{
        .{ "lib/in", "A folder cannot be inside of itself" },
        .{ "Library.py", "Library.py already exists" },
        .{ "main.py/lib", "main.py is a file, not a folder" },
        .{ "a//b", "Invalid folder name" },
    }) |one| {
        try stage.press("primary+a");
        try stage.write(one[0]);
        try stage.press("enter");
        try stage.expect_seen(one[1]);
        try testing.expect(session.find("lib/a.py") != null);
    }
    try stage.press("primary+a");
    try stage.write("core/one/");
    try stage.press("enter");
    try testing.expectEqualStrings("xb = 1\n", session.find("core/one/a.py").?.source);
    try testing.expectEqualStrings("c = 1\n", session.find("core/one/deep/b.py").?.source);
    try testing.expectEqual(4, session.files.items.len);
    try testing.expect(session.find("library.py") != null);
    // The tab and its undo are the ones of before, and a folder that was closed still is.
    try stage.expect_seen("tab core/one/a.py");
    try stage.expect_seen("core/one/deep");
    try testing.expect(!stage.sees("core/one/deep/b.py"));
    try stage.press("ctrl+z");
    try testing.expectEqualStrings("b = 1\n", session.find("core/one/a.py").?.source);
    try stage.clicks_with(.right, "core");
    try stage.clicks("Delete");
    try stage.expect_seen("Delete src/core?");
    try stage.expect_seen("Its 2 files are removed from the workspace. This cannot be undone.");
    try stage.press("escape");
    try testing.expectEqual(4, session.files.items.len);
    try stage.clicks_with(.right, "core");
    try stage.clicks("Delete");
    try stage.clicks("Delete folder");
    try testing.expectEqual(2, session.files.items.len);
    try testing.expect(!stage.sees("core"));
    try testing.expectEqualStrings("main.py", stage.files.current().path);
}

test "a text is searched in all the files, as they are now" {
    var stage: Stage = undefined;
    var many: [2 * 250]u8 = undefined;
    for (&many, 0..) |*letter, index| letter.* = if (index % 2 == 0) 'q' else '\n';
    try stage.offline("py", &.{ .{ "main.py", "one = 1\n" }, .{ "lib/a.py", "x = 2\n    Total = x\n" }, .{ "many.txt", &many } });
    defer stage.deinit();
    try stage.write("total = 0 ");
    try stage.press("primary+shift+f");
    try testing.expect(!stage.sees("nothing matches"));
    try stage.write("total");
    try stage.expect_seen("total = 0 one = 1 main.py:1");
    try stage.expect_seen("Total = x lib/a.py:2");
    try stage.expect_seen("2 lines · ↵ go · esc close");
    try stage.press("down");
    try stage.press("enter");
    try stage.expect_seen("tab lib/a.py");
    const place = stage.model().cursor_position();
    try testing.expectEqual(1, place.line);
    try testing.expectEqual(4, place.column);
    // From the box of the files too, and it says how many it does not show.
    try stage.press("primary+k");
    try stage.write("%q");
    try stage.expect_seen("the first 200 of 250 lines · ↵ go · esc close");
    try stage.write("nowhere");
    try stage.expect_seen("nothing matches");
    try stage.press("escape");
    // What is selected is what it looks for.
    try stage.press("shift+right");
    try stage.press("shift+right");
    try stage.press("shift+right");
    try stage.press("primary+shift+f");
    try stage.expect_seen("Total = x lib/a.py:2");
    try stage.expect_seen("2 lines · ↵ go · esc close");
}

test "files of the computer fall in a folder of the tree, or beside the entry" {
    var own = testing.tmpDir(.{});
    defer own.cleanup();
    for ([_][2][]const u8{ .{ "a.py", "one = 1\n" }, .{ "main.py", "two = 2\n" }, .{ "b.py", "three = 3\n" }, .{ "photo.png", "\x89PNG\x00" } }) |file| {
        try own.dir.writeFile(testing.io, .{ .sub_path = file[0], .data = file[1] });
    }
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = room[0..try own.dir.realPathFile(testing.io, ".", &room)];
    var places: [2][4096]u8 = undefined;
    const two = try std.fmt.bufPrint(&places[0], "{0s}/a.py\x00{0s}/photo.png\x00", .{root});
    const three = try std.fmt.bufPrint(&places[1], "{0s}/main.py\x00{0s}/b.py\x00{0s}/photo.png\x00", .{root});
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "a = 1\n" }, .{ "lib/x.py", "b = 1\n" } });
    defer stage.deinit();
    const session = &stage.client.session.?;
    // Over a file it is for the folder of the file.
    const row = stage.find("lib/x.py").?;
    try stage.drops(row.x + 60, row.y + 9, "", false);
    {
        const page = stage.ui.read(stage.page).?;
        try testing.expectEqualStrings("lib", page.folder_of(page.state.over_drop.?));
    }
    try stage.drops(row.x + 60, row.y + 9, two, true);
    try testing.expectEqual(null, stage.ui.read(stage.page).?.state.over_drop);
    try testing.expectEqualStrings("one = 1\n", session.find("lib/a.py").?.source);
    try stage.expect_seen("tab lib/a.py");
    try stage.expect_seen("photo.png did not come in: it is not a text");
    // Under the rows, and over a name that is there.
    try stage.drops(row.x + 60, 600, three, true);
    try testing.expectEqualStrings("a = 1\n", session.find("main.py").?.source);
    try testing.expectEqualStrings("three = 3\n", session.find("b.py").?.source);
    try stage.expect_seen("main.py and 1 more did not come in: there is another one with its name");
    try testing.expectEqual(4, session.files.items.len);
    // Nothing is only of the disk in a session without a workspace.
    try stage.clicks_with(.right, "b.py");
    try stage.expect_seen(if (action_zig.is_mac) "Show in Finder" else "Show in folder");
}

test "a folder without files has another name or goes away, and the one of the entry stays" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "a = 1\n" }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try stage.clicks("Tree actions");
    try stage.clicks("New folder");
    try stage.write("one/two");
    try stage.press("enter");
    try stage.clicks_with(.right, "one");
    try stage.clicks("Rename");
    try stage.press("primary+a");
    try stage.write("three");
    try stage.press("enter");
    try stage.expect_seen("three/two");
    try testing.expect(!stage.sees("one"));
    // Nothing is lost, so nothing is asked.
    try stage.clicks_with(.right, "three");
    try stage.clicks("Delete");
    try testing.expect(!stage.sees("three"));
    try testing.expect(!stage.sees("Delete folder"));
    const session = &stage.client.session.?;
    const usual = session.entry;
    defer session.entry = usual;
    try session.create("app/start.py", "");
    session.entry = session.find("app/start.py").?.path;
    stage.client.news += 1;
    try stage.hears();
    try stage.run(&.{});
    try stage.clicks_with(.right, "app");
    try stage.expect_seen("The run starts here, so it stays put.");
    try stage.clicks("Delete");
    try stage.clicks_with(.right, "app");
    try stage.clicks("Rename");
    try testing.expect(session.find("app/start.py") != null);
    try testing.expectEqual(.none, stage.ui.read(stage.page).?.data.draft.kind);
}

test "a file with another name keeps its undo, unless it is of another language now" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "a = 1\n" }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try stage.clicks("b.py");
    try stage.write("x");
    try testing.expectEqualStrings("xb = 1\n", stage.client.session.?.find("b.py").?.source);
    try stage.clicks("Tree actions");
    try stage.clicks("Rename file");
    try stage.press("ctrl+a");
    try stage.write("d.py");
    try stage.press("enter");
    try stage.expect_seen("tab d.py");
    try stage.press("ctrl+z");
    try testing.expectEqualStrings("b = 1\n", stage.client.session.?.find("d.py").?.source);
    try stage.write("y");
    try stage.clicks("Tree actions");
    try stage.clicks("Rename file");
    try stage.press("ctrl+a");
    try stage.write("d.md");
    try stage.press("enter");
    try stage.expect_seen("tab d.md");
    try stage.press("ctrl+z");
    try testing.expectEqualStrings("yb = 1\n", stage.client.session.?.find("d.md").?.source);
}

test "the way back goes to a file that has another name now" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "a = 1\n" }, .{ "b.py", "one\ntwo\n" } });
    defer stage.deinit();
    const files = &stage.files;
    try stage.clicks("b.py");
    try stage.press("down");
    files.leave_mark();
    try files.rename("b.py", "d.py");
    try files.open("main.py");
    try testing.expect(files.go_back());
    try testing.expectEqualStrings("d.py", files.current().path);
    try testing.expectEqual(1, files.current().model.cursor_position().line);
    // Only the last ones are kept.
    for (0..100) |_| files.leave_mark();
    try testing.expectEqual(64, files.trail.items.len);
}

test "each tab keeps its cursor" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "one\ntwo\nthree\n" }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try stage.press("down");
    try stage.press("end");
    try stage.clicks("b.py");
    try stage.expect_seen("1:1");
    try stage.clicks("tab main.py");
    try stage.expect_seen("2:4");
    try stage.write("!");
    try expect_text(stage.model(), "one\ntwo!\nthree\n");
}

test "the layout: zen, the tree, the panel and the bars" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "one = 1\n" }});
    defer stage.deinit();
    try stage.press("ctrl+b");
    try testing.expect(!stage.sees("Tree actions"));
    try stage.press("ctrl+b");
    try stage.expect_seen("Tree actions");
    try stage.press("ctrl+.");
    try testing.expect(!stage.sees("Tree actions") and !stage.sees("Terminal options") and !stage.sees("tab main.py"));
    try stage.press("ctrl+.");
    try stage.expect_seen("tab main.py");
    // Below the text, and beside it again.
    const beside = stage.find("Terminal options").?;
    try stage.clicks("Terminal options");
    try stage.clicks("Dock bottom");
    try testing.expect(stage.find("Terminal options").?.y > beside.y + 200);
    try stage.clicks("Terminal options");
    try stage.clicks("Dock right");
    try testing.expectEqual(beside.y, stage.find("Terminal options").?.y);
    try stage.press("ctrl+,");
    try stage.clicks("Appearance");
    try stage.clicks("Status bar");
    try stage.press("escape");
    try testing.expect(!stage.sees("1:1"));
}

test "a theme is seen under the pointer, and is kept with a press" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "def f():\n    pass\n" }});
    defer stage.deinit();
    const usual = look.now.p;
    try stage.press("ctrl+,");
    try stage.clicks("Appearance");
    const light = for (&look.palettes) |*one| {
        if (one.is_light) break one;
    } else unreachable;
    const place = stage.find(light.label) orelse {
        stage.tell_seen();
        return error.NotSeen;
    };
    const middle: struct { x: f32, y: f32 } = .{ .x = place.x + place.width / 2, .y = place.y + place.height / 2 };
    try stage.run(&.{.{ .pointer_entered = .{ .x = middle.x, .y = middle.y } }});
    try testing.expectEqualStrings(light.id, look.now.p.id);
    try stage.run(&.{.{ .pointer_moved = .{ .x = 5, .y = 5 } }});
    try testing.expectEqualStrings(usual.id, look.now.p.id);
    try stage.clicks_at(.left, middle.x, middle.y);
    try stage.run(&.{.{ .pointer_moved = .{ .x = 5, .y = 5 } }});
    try testing.expectEqualStrings(light.id, look.now.p.id);
    try testing.expectEqualStrings(light.id, stage.client.preferences.now.appearance.theme.slice());
    try testing.expect(letters_in(&stage, light.mauve) >= 3);
    look.use(look.palette_of(usual.id), 13, 0, false);
}

test "another device: how many, its text, and work of here that it does not take away" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "one = 1\n" }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try stage.client.session.?.connected();
    try says(&stage, &.{
        \\{"type":"workspace.peers","count":2}
        ,
        \\{"type":"document.changed","path":"main.py","source":"one = 2\n","revision":4}
        ,
    });
    try stage.expect_seen("2 devices");
    try expect_text(stage.model(), "one = 2\n");
    // It is one step of undo, and what was written before it is still there.
    try stage.press("ctrl+z");
    try expect_text(stage.model(), "one = 1\n");
    try stage.press("ctrl+shift+z");
    try expect_text(stage.model(), "one = 2\n");
    try stage.write("x");
    try says(&stage, &.{
        \\{"type":"document.changed","path":"main.py","source":"one = 3\n","revision":5}
        ,
        \\{"type":"document.conflict","path":"main.py","revision":5}
        ,
    });
    try expect_text(stage.model(), "xone = 2\n");
    try stage.expect_seen("not saved — main.py changed elsewhere");
    try stage.clicks("keep mine");
    try testing.expect(!stage.sees("keep mine"));
    try expect_text(stage.model(), "xone = 2\n");
}

test "another device: its text is taken, and one undo gives back the one of here" {
    // One that goes at once to the session, and one that waits.
    for ([_]usize{ 8, 100_000 }) |size| {
        const text = try testing.allocator.alloc(u8, size);
        defer testing.allocator.free(text);
        @memset(text, 'a');
        var stage: Stage = undefined;
        try stage.offline("py", &.{ .{ "main.py", text }, .{ "b.py", "b = 1\n" } });
        defer stage.deinit();
        try stage.client.session.?.connected();
        try stage.write("x");
        try says(&stage, &.{
            \\{"type":"document.conflict","path":"main.py","revision":4}
            ,
        });
        // Its text did not come yet.
        try stage.expect_seen("keep mine");
        try testing.expect(!stage.sees("take theirs"));
        try says(&stage, &.{
            \\{"type":"document.changed","path":"main.py","source":"theirs\n","revision":4}
            ,
        });
        try stage.clicks("take theirs");
        try expect_text(stage.model(), "theirs\n");
        try testing.expectEqualStrings("theirs\n", stage.client.session.?.find("main.py").?.source);
        try testing.expect(!stage.sees("take theirs") and !stage.sees("keep mine"));
        try stage.press("ctrl+z");
        const mine = try stage.model().whole_text(testing.allocator);
        defer testing.allocator.free(mine);
        try testing.expectEqual(size + 1, mine.len);
        try testing.expect(std.mem.startsWith(u8, mine, "xaa"));
    }
}

test "another device: a large text that is on its way is not written over" {
    const text = try testing.allocator.alloc(u8, 100_000);
    defer testing.allocator.free(text);
    @memset(text, 'a');
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", text }});
    defer stage.deinit();
    try stage.client.session.?.connected();
    try stage.write("x");
    try testing.expect(stage.files.current().is_unsent());
    try says(&stage, &.{
        \\{"type":"document.changed","path":"main.py","source":"theirs\n","revision":4}
        ,
    });
    try testing.expectEqual(100_001, c.blk_text_end(c.blk_document_text(stage.model().document)).byte);
    try stage.expect_seen("not saved — main.py changed elsewhere");
}

test "a language server edits all the files or none" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "one = 1\n" }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    var server: Server = .{ .language = .py, .folder = &.{} };
    try testing.expect(server.open_client());
    defer c.blk_lsp_destroy(server.link.lsp);
    defer server.framing.out.deinit(std.heap.c_allocator);
    // The other file is closed, and the edit opens it.
    try testing.expectEqual(1, stage.files.list.items.len);
    const first =
        \\{"jsonrpc":"2.0","id":1,"method":"workspace/applyEdit","params":{"edit":{"changes":{
        \\"file:///session/src/main.py":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":3}},"newText":"two"}],
        \\"file:///session/src/b.py":[{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":1}},"newText":"c"}
    ;
    // The second one of the last file is over the same text.
    const wrong =
        \\,{"range":{"start":{"line":0,"character":0},"end":{"line":0,"character":2}},"newText":"d"}
    ;
    for ([_][]const u8{ wrong, "" }, [_][2][]const u8{ .{ "one = 1\n", "b = 1\n" }, .{ "two = 1\n", "c = 1\n" } }) |more, texts| {
        const body = try std.mem.concat(gpa, u8, &.{ first, more, "]}}}}" });
        defer gpa.free(body);
        const whole = try std.fmt.allocPrint(gpa, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
        defer gpa.free(whole);
        server.read(&stage.files, whole);
        try testing.expectEqual(2, stage.files.list.items.len);
        for ([_][]const u8{ "main.py", "b.py" }, texts) |path, text| {
            const found = try stage.files.text_of(gpa, path);
            defer gpa.free(found);
            try testing.expectEqualStrings(text, found);
        }
        try testing.expectEqualStrings("main.py", stage.files.current().path);
    }
}

/// The keys that copy in a box, which on a Mac are not the ones of Vim.
const copy_keys = if (action_zig.is_mac) "super+c" else "ctrl+c";

/// The button goes down after the end of a text of the panel, and up before its start.
fn drags_over(stage: *Stage, name: []const u8) !void {
    const place = stage.find(name) orelse return error.NotSeen;
    // The first line of a problem is what it says.
    const y = place.y + 12;
    try stage.run(&.{
        .{ .pointer_entered = .{ .x = place.x + place.width / 2, .y = y } },
        .{ .button_pressed = .left },
        .{ .pointer_moved = .{ .x = place.x + 1, .y = y } },
        .{ .button_released = .left },
    });
}

test "what the program wrote and what is wrong are selected and copied" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", program }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    // Nothing to copy yet.
    try stage.clicks("Terminal options");
    try stage.clicks("Copy output");
    try testing.expectEqualStrings("", stage.app.copied());
    try stage.press("escape");
    try says(&stage, &a_run);
    try says(&stage, &.{
        \\{"type":"output","documentVersion":1,"runId":"r","stream":"stdout","category":"program","chunk":"two words\n"}
        ,
    });
    try stage.press("ctrl+t");
    try stage.clicks("b.py");
    // Going over a text is no press on its row, which goes to a line of the other file.
    try drags_over(&stage, "hello");
    try testing.expectEqualStrings("b.py", stage.files.current().path);
    try testing.expect(boxes_in(&stage, look.now.p.surface1) >= 1);
    try stage.press(copy_keys);
    try testing.expectEqualStrings("hello", stage.app.copied());
    // It is of the same text when others come and the first one goes away.
    try drags_over(&stage, "two words");
    for (0..@import("output.zig").entries_max - 1) |_| try stage.client.run.output.add(.program, "more\n", 0, null);
    try says(&stage, &.{});
    try stage.press("ctrl+c");
    try testing.expectEqualStrings("two words", stage.app.copied());
    try stage.client.run.output.add(.program, "last\n", 0, null);
    try says(&stage, &.{});
    try stage.clicks("Terminal options");
    try stage.clicks("Copy output");
    try testing.expectStringStartsWith(stage.app.copied(), "more\nmore\n");
    try testing.expectStringEndsWith(stage.app.copied(), "more\nlast\n");
    // The problems, one by one and all of them.
    try stage.clicks("Terminal options");
    try stage.clicks("Problems 1");
    const row = "× bad letter src/main.py · atomis-instrumenter · Ln 7, Col 10";
    try drags_over(&stage, row);
    try testing.expectEqualStrings("b.py", stage.files.current().path);
    try stage.press("ctrl+c");
    try testing.expectEqualStrings("bad letter", stage.app.copied());
    try stage.clicks("Terminal options");
    try stage.clicks("Copy problems");
    try testing.expectEqualStrings("src/main.py:7:10: error: bad letter\n", stage.app.copied());
    // A press that stays where it is goes to its line, as before.
    try stage.clicks(row);
    try testing.expectEqualStrings("main.py", stage.files.current().path);
}

test "the output says that its first lines went away" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", program }});
    defer stage.deinit();
    try says(&stage, a_run[0..1]);
    const output = &stage.client.run.output;
    for (0..500) |_| try output.add(.program, "tick\n", 0, .{ .line = 2, .executionIndex = 1 });
    try says(&stage, &.{});
    try stage.expect_seen("▸ trace · line:2 (500 lines) show");
    try testing.expect(!stage.sees("the last 500 of 500"));
    for (0..12_800) |_| try output.add(.program, "tick\n", 0, .{ .line = 2, .executionIndex = 1 });
    try says(&stage, &.{});
    try stage.expect_seen("the last 500 of 13,300");
    try stage.clicks("Terminal options");
    try stage.clicks("Clear output");
    try testing.expect(!stage.sees("the last 500 of 13,300"));
}

test "a box of the panel copies its own text" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", program }});
    defer stage.deinit();
    try says(&stage, &a_run);
    try stage.press("ctrl+t");
    try drags_over(&stage, "hello");
    try stage.clicks("Terminal options");
    try stage.clicks("Input");
    try stage.clicks("Program input");
    try stage.write("7");
    try stage.press("ctrl+a");
    try stage.press(copy_keys);
    try testing.expectEqualStrings("7", stage.app.copied());
}

test "a traceback goes to its line" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "def f():\n    raise ValueError(1)\n\nf()\n" }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try says(&stage, &.{
        a_run[0],
        \\{"type":"output","documentVersion":1,"runId":"r","stream":"stderr","category":"error","chunk":"File \"/s/generated/main.py\", line 2, in f\n"}
        ,
    });
    try stage.clicks("b.py");
    try stage.clicks("File \"/s/generated/main.py\", line 2, in f");
    try testing.expectEqualStrings("main.py", stage.files.current().path);
    try testing.expectEqual(1, stage.model().cursor_position().line);
}

test "the panels of the run and of the packages" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", program }});
    defer stage.deinit();
    try says(&stage, &a_run);
    try says(&stage, &.{
        \\{"type":"deps.catalog","supported":true,"manifest":"requirements.txt","runsUntrustedCode":false,"dependencies":[{"name":"numpy","version":"2.1.0"}]}
        ,
    });
    try stage.press("ctrl+t");
    try stage.clicks("Terminal options");
    try stage.clicks("Runtime");
    for ([_][]const u8{ "error", "Exit code", "2 / 1", "1/2" }) |text| try stage.expect_seen(text);
    try stage.clicks("Terminal options");
    try stage.clicks("Dependencies 1");
    try stage.expect_seen("numpy");
    try stage.expect_seen("2.1.0");
    try stage.expect_seen("Remove numpy");
}

test "to clear a workspace, somebody has to say yes" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "a = 1\n" }, .{ "b.py", "b = 1\n" } });
    defer stage.deinit();
    try stage.clicks("Tree actions");
    try stage.clicks("Clear workspace");
    try stage.expect_seen("Clear the workspace?");
    // What is written goes nowhere, and Escape says no.
    try stage.write("x");
    try stage.press("escape");
    try expect_text(stage.model(), "a = 1\n");
    try testing.expect(!stage.sees("Clear the workspace?") and stage.client.session.?.find("b.py") != null);
    try stage.clicks("Tree actions");
    try stage.clicks("Load demo workspace");
    try stage.expect_seen("Load the demo workspace?");
    try stage.press("enter");
    try testing.expect(!stage.sees("Load the demo workspace?"));
}

test "a run is followed through an edit, and a choice of another device is seen" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", program }});
    defer stage.deinit();
    try says(&stage, &a_run);
    try stage.press("ctrl+home");
    try stage.press("enter");
    try stage.press("enter");
    // The tests that failed opened over the output.
    try stage.press("ctrl+t");
    // It was the second line, and now it is the fourth one.
    try stage.clicks("hello");
    try testing.expectEqual(3, stage.model().cursor_position().line);
    try says(&stage, &.{
        \\{"type":"preferences.changed","origin":"another","preferences":{"atomis.value-fmt.v1":"hex"}}
        ,
    });
    try stage.expect_seen("0x2A : int ×2");
}

test "a new file, the workspaces and the size of the letters have their keys" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "one = 1\n" }});
    defer stage.deinit();
    // Whatever is open goes away first.
    try stage.press("ctrl+k");
    try stage.press("primary+n");
    try stage.write("new.py");
    try stage.press("enter");
    try stage.expect_seen("tab new.py");
    const dialog = "New workspace name";
    try stage.press("primary+o");
    try stage.expect_seen(dialog);
    try stage.press("primary+o");
    try testing.expect(!stage.sees(dialog));
    const size = look.now.size;
    try stage.press("primary+=");
    try stage.press("primary++");
    try testing.expectEqual(size + 2, look.now.size);
    try stage.press("primary+-");
    try testing.expectEqual(size + 1, look.now.size);
    try stage.press("primary+0");
    try testing.expectEqual(size, look.now.size);
    for (0..8) |_| try stage.press("primary+-");
    try testing.expectEqual(10, look.now.size);
}

test "a new file in a thin window is made in the box with the list" {
    var stage: Stage = undefined;
    try stage.offline_in("py", &.{.{ "main.py", "one = 1\n" }}, .{ .width = 430, .height = 932 });
    defer stage.deinit();
    try stage.press("primary+n");
    try stage.write("new.py");
    try stage.press("enter");
    try testing.expectEqualStrings("new.py", stage.files.current().path);
}

test "another size of the letters" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "one = 1\n" }});
    defer stage.deinit();
    const before = .{ stage.model().letter, look.now.row };
    try stage.press("ctrl+,");
    try stage.clicks("Appearance");
    try stage.clicks("18");
    try stage.press("escape");
    try testing.expect(stage.model().letter > before[0]);
    // As in Atomis: 11 more than the letters.
    try testing.expectEqual(29, look.now.row);
    try testing.expectEqual(18, stage.client.preferences.now.appearance.size);
    look.use(look.palette_of(look.now.p.id), 13, 0, false);
}
