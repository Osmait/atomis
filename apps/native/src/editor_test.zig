//! The text of a file as somebody uses it: the mouse, the keys and the keys of Vim. The files are of a
//! session that no server knows.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const code_zig = @import("code.zig");
const hints_zig = @import("hints.zig");
const look = @import("look.zig");
const window_test = @import("window_test.zig");
const model_zig = @import("model.zig");
const server_zig = @import("server.zig");
const Model = model_zig.Model;
const Stage = window_test.Stage;
const expect_text = window_test.expect_text;
const testing = std.testing;
const gpa = testing.allocator;

const Point = gpuzi.testing.Point;

/// A text many times, and then another one. It is for `free`.
fn repeated(text: []const u8, times: usize, last: []const u8) ![]u8 {
    const made = try gpa.alloc(u8, text.len * times + last.len);
    for (0..times) |index| @memcpy(made[index * text.len ..][0..text.len], text);
    @memcpy(made[times * text.len ..], last);
    return made;
}

/// Where the text of the editor starts in the window.
fn corner(stage: *Stage) Point {
    const bar = stage.find("Find file").?;
    const tree = stage.find("Tree actions").?;
    std.debug.assert(bar.y < tree.y);
    return .{ .x = 238 + stage.model().gutter(), .y = 39 + code_zig.top_space };
}

fn at(stage: *Stage, row: u32, column: f32) Point {
    const from = corner(stage);
    const high: f32 = @floatFromInt(look.now.row);
    return .{ .x = from.x + column * stage.model().letter, .y = from.y + (@as(f32, @floatFromInt(row)) + 0.5) * high };
}

fn click(stage: *Stage, row: u32, column: f32) !void {
    const place = at(stage, row, column);
    try stage.clicks_at(.left, place.x, place.y);
}

/// A click with a key that is held.
fn click_with(stage: *Stage, modifiers: gpuzi.Modifiers, row: u32, column: f32) !void {
    try stage.run(&.{ .{ .modifiers_changed = modifiers }, .{ .pointer_entered = at(stage, row, column) }, .{ .button_pressed = .left }, .{ .button_released = .left }, .{ .modifiers_changed = .{} } });
}

fn expect_selected(stage: *Stage, anchor: u64, cursor: u64) !void {
    const selected = stage.model().selected()[0];
    try testing.expectEqual(anchor, selected.anchor);
    try testing.expectEqual(cursor, selected.cursor);
}

fn end_of(stage: *Stage) u64 {
    return c.blk_text_end(c.blk_document_text(stage.model().document)).byte;
}

fn letters(stage: *Stage) u32 {
    var count: u32 = 0;
    for (stage.app.shown()) |shape| count += @intFromBool(shape.kind == .letter);
    return count;
}

/// How many letters of the window have a colour.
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

test "the mouse: a place, a word, a line, a drag, shift and another cursor" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "one = two\nthree\nfour\n" }});
    defer stage.deinit();
    try click(&stage, 1, 4.1);
    try expect_selected(&stage, 14, 14);
    // Not so fast that it is a double one.
    try stage.waits(900);
    try click(&stage, 0, 7.1);
    try click(&stage, 0, 7.1);
    try expect_selected(&stage, 6, 9);
    try click(&stage, 0, 7.1);
    try expect_selected(&stage, 0, 10);
    try stage.waits(900);
    try stage.run(&.{ .{ .pointer_entered = at(&stage, 0, 0.1) }, .{ .button_pressed = .left }, .{ .pointer_moved = at(&stage, 1, 3.1) }, .{ .button_released = .left } });
    try expect_selected(&stage, 0, 13);
    try stage.waits(900);
    try click(&stage, 0, 0.1);
    try stage.waits(900);
    try click_with(&stage, .{ .shift = true }, 2, 2.1);
    try expect_selected(&stage, 0, 18);
    try stage.waits(900);
    try click(&stage, 0, 0.1);
    try stage.waits(900);
    try click_with(&stage, .{ .alt = true }, 1, 0.1);
    try testing.expectEqual(2, stage.model().selected().len);
    try stage.write("x");
    try expect_text(stage.model(), "xone = two\nxthree\nfour\n");
    try stage.press("escape");
    try testing.expectEqual(1, stage.model().selected().len);
}

test "what is typed: pairs, indentation, deleting, undo and moving" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "" }});
    defer stage.deinit();
    // It closes the bracket, and goes over it.
    try stage.write("def f(");
    try expect_text(stage.model(), "def f()");
    try stage.write("):");
    try expect_text(stage.model(), "def f():");
    try stage.press("enter");
    try stage.write("return some words");
    try expect_text(stage.model(), "def f():\n    return some words");
    try stage.press("backspace");
    try stage.press("ctrl+backspace");
    try expect_text(stage.model(), "def f():\n    return some ");
    const before = try stage.model().whole_text(gpa);
    defer gpa.free(before);
    try stage.press("ctrl+z");
    try testing.expect(stage.model().document_info().can_redo == 1);
    while (stage.model().document_info().can_redo == 1) try stage.press("ctrl+shift+z");
    try expect_text(stage.model(), before);
    try stage.press("ctrl+/");
    try expect_text(stage.model(), "def f():\n    # return some ");
    try stage.press("ctrl+/");
    try expect_text(stage.model(), before);
    try stage.press("home");
    try stage.press("ctrl+right");
    try testing.expectEqual("def f():\n    return".len, stage.model().selected()[0].cursor);
    try stage.press("alt+up");
    try expect_text(stage.model(), "    return some \ndef f():");
    try stage.press("alt+shift+down");
    try expect_text(stage.model(), "    return some \n    return some \ndef f():");
    try stage.press("ctrl+shift+k");
    try expect_text(stage.model(), "    return some \ndef f():");
    try stage.press("ctrl+a");
    try expect_selected(&stage, 0, end_of(&stage));
}

test "what helps to write a word stays where the word starts" {
    var stage: Stage = undefined;
    try stage.offline("zig", &.{.{ "src/main.zig", "ab std.debug.pri(x)\n" }});
    defer stage.deinit();
    const model = stage.model();
    // One row for each place: after a blank, in a word, at its end, and after a point.
    for ([_][2]u64{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 3, 3 }, .{ 6, 3 }, .{ 7, 7 }, .{ 12, 7 }, .{ 13, 13 }, .{ 16, 13 }, .{ 17, 17 } }) |row| {
        try testing.expectEqual(row[1], model.start_of_written(row[0]));
    }
}

test "going down keeps the column, and a page goes down" {
    const text = try repeated("1234567890\n12\n", 200, "");
    defer gpa.free(text);
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", text }});
    defer stage.deinit();
    try stage.press("end");
    try stage.press("down");
    try testing.expectEqual(13, stage.model().selected()[0].cursor);
    try stage.press("down");
    try testing.expectEqual(24, stage.model().selected()[0].cursor);
    // Only what is on the screen is drawn.
    try testing.expect(letters(&stage) < 1_000);
    try stage.press("page_down");
    try testing.expect(stage.model().cursor_row() > 20);
    try stage.press("ctrl+end");
    try testing.expectEqual(400, stage.model().cursor_row());
    const place = at(&stage, 5, 5);
    try stage.run(&.{ .{ .pointer_entered = place }, .{ .scrolled = .{ .x = 0, .y = -3 } } });
    try testing.expect(letters(&stage) > 100);
}

test "the clipboard: ends of lines of others, a line without a selection, several cursors" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "one\ntwo" }});
    defer stage.deinit();
    try stage.press("ctrl+x");
    try expect_text(stage.model(), "two");
    try stage.press("ctrl+v");
    try expect_text(stage.model(), "one\ntwo");
    try stage.press("ctrl+end");
    try stage.press("ctrl+alt+up");
    try stage.press("shift+home");
    try stage.press("ctrl+x");
    try expect_text(stage.model(), "\n");
    try stage.press("ctrl+v");
    try expect_text(stage.model(), "one\ntwo");
    try testing.expect(stage.model().run(c.BLK_DO_SELECT_ALL, .{}));
    try testing.expect(stage.model().run(c.BLK_DO_PASTE, .{ .text = "a\r\nb\r\n" }));
    try expect_text(stage.model(), "a\nb\n");
}

test "what is copied in a file is pasted in another as it was" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "one\ntwo\n" }, .{ "b.py", "1234\n5678\n" } });
    defer stage.deinit();
    // A line without a selection goes above the one of the cursor.
    try stage.press("ctrl+c");
    try stage.clicks("b.py");
    try stage.press("right");
    try stage.press("ctrl+v");
    try expect_text(stage.model(), "one\n1234\n5678\n");
    // And each cursor gets its part.
    try testing.expect(stage.model().run(c.BLK_DO_SELECT_ALL, .{}));
    try testing.expect(stage.model().run(c.BLK_DO_PASTE, .{ .text = "a\nb" }));
    try stage.press("ctrl+alt+up");
    try stage.press("shift+home");
    try stage.press("ctrl+c");
    try stage.clicks("main.py");
    try stage.press("ctrl+home");
    try stage.press("ctrl+alt+down");
    try stage.press("ctrl+v");
    try expect_text(stage.model(), "aone\nbtwo\n");
}

test "what cannot be done is said" {
    const text = try testing.allocator.alloc(u8, @import("model.zig").copied_bytes_max + 2);
    defer testing.allocator.free(text);
    @memset(text, '\n');
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "one\n" }, .{ "long.py", text } });
    defer stage.deinit();
    try stage.press("f12");
    try stage.expect_seen("No language server for this");
    try stage.clicks("long.py");
    inline for (.{ "ctrl+c", "ctrl+x" }) |keys| {
        stage.client.say_status("", .{});
        try stage.press("ctrl+a");
        try stage.press(keys);
        try stage.expect_seen("Too long for the clipboard");
        try testing.expectEqual(text.len, c.blk_text_end(c.blk_document_text(stage.model().document)).byte);
    }
}

test "a file keeps the ends of its lines and its mark" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{ .{ "main.py", "a\r\nb\r\n" }, .{ "b.py", "\u{FEFF}c\nd\n" }, .{ "c.py", "\u{FEFF}e\r\n" } });
    defer stage.deinit();
    const session = &stage.client.session.?;
    try stage.write("x");
    try expect_text(stage.model(), "xa\nb\n");
    try testing.expectEqualStrings("xa\r\nb\r\n", session.find("main.py").?.source);
    for ([_][2][]const u8{ .{ "b.py", "\u{FEFF}xc\nd\n" }, .{ "c.py", "\u{FEFF}xe\r\n" } }) |pair| {
        try stage.clicks(pair[0]);
        try stage.write("x");
        try testing.expectEqualStrings(pair[1], session.find(pair[0]).?.source);
    }
    // One that comes from outside does not put them in the text.
    try testing.expect(stage.model().replace_text("\u{FEFF}xe\r\nf\r\n"));
    try expect_text(stage.model(), "xe\nf\n");
}

test "the next one that is the same, a surround and a tab" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "ab cd ab\n" }});
    defer stage.deinit();
    try stage.press("ctrl+d");
    try stage.press("ctrl+d");
    try testing.expectEqual(2, stage.model().selected().len);
    try stage.write("(");
    try expect_text(stage.model(), "(ab) cd (ab)\n");
    try stage.press("escape");
    try stage.press("escape");
    try stage.press("tab");
    try testing.expect(stage.model().document_info().can_undo == 1);
    try stage.press("ctrl+a");
    try stage.press("tab");
    try stage.press("shift+tab");
    try stage.press("ctrl+z");
    try stage.press("ctrl+z");
}

test "an input method: its word is seen before it is in the text" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "ab" }});
    defer stage.deinit();
    try stage.press("end");
    const before = letters(&stage);
    try compose(&stage, .{ .composed = .{ .text = "xyz" } });
    try testing.expectEqual(before + 3, letters(&stage));
    try expect_text(stage.model(), "ab");
}

fn compose(stage: *Stage, event: gpuzi.testing.Event) !void {
    var moments: [12]gpuzi.testing.Moment = undefined;
    for (&moments, 0..) |*moment, index| {
        stage.time_ns += std.time.ns_per_ms;
        moment.* = .{ .time_ns = stage.time_ns };
        if (index == 1) moment.event = .{ .input = .focus_gained };
        if (index == 7) moment.event = event;
    }
    try stage.app.run(stage.ui.view(), &moments);
}

test "find, replace, and folds" {
    var stage: Stage = undefined;
    try stage.offline("c", &.{.{ "main.c", "void one(void) {\n    two();\n    two();\n}\n" }});
    defer stage.deinit();
    try stage.press("ctrl+f");
    try stage.write("two");
    try testing.expectEqual(2, stage.model().find.state().count);
    try stage.press("enter");
    try stage.press("ctrl+h");
    try stage.write("six");
    try stage.press("ctrl+alt+enter");
    try expect_text(stage.model(), "void one(void) {\n    six();\n    six();\n}\n");
    try stage.press("escape");
    try testing.expect(!stage.model().find.is_open);
    try stage.press("ctrl+z");
    try expect_text(stage.model(), "void one(void) {\n    two();\n    two();\n}\n");
    const rows = stage.model().rows_count();
    try stage.press("ctrl+home");
    try stage.press("ctrl+shift+[");
    try testing.expectEqual(rows - 2, stage.model().rows_count());
    try stage.press("ctrl+shift+]");
    try testing.expectEqual(rows, stage.model().rows_count());
}

test "a file has the colours of its language, and its brackets the ones of their depth" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "def f():\n    return (1, (2, \"text\"))\n" }});
    defer stage.deinit();
    for (0..4) |_| try stage.run(&.{});
    var seen: u32 = 0;
    for (look.now.pairs) |color| seen += @intFromBool(letters_in(&stage, color) >= 2);
    try testing.expect(seen >= 2);
    // `def` and `return`.
    try testing.expect(letters_in(&stage, look.now.p.mauve) >= 9);
    try testing.expect(letters_in(&stage, look.now.p.green) >= 6);
}

test "a file of 50,000 lines takes every change" {
    const text = try repeated("    some words of a line\n", 50_000, "");
    defer gpa.free(text);
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", text }});
    defer stage.deinit();
    try stage.press("ctrl+a");
    try stage.press("tab");
    try stage.press("shift+tab");
    try expect_text(stage.model(), text);
    try stage.press("ctrl+z");
    try stage.press("ctrl+z");
    try expect_text(stage.model(), text);
    try stage.press("ctrl+end");
    try stage.write("x");
    try testing.expectEqual(text.len + 1, end_of(&stage));
}

// The keys of Vim ---------------------------------------------------------------------------------

fn vim_stage(stage: *Stage, name: []const u8, text: []const u8) !void {
    try stage.offline("py", &.{.{ name, text }});
    errdefer stage.deinit();
    stage.client.preferences.now.vim = true;
    try stage.hears();
    try stage.run(&.{});
    try stage.expect_seen("NORMAL");
}

test "Vim: moving, inserting, objects, repeating and undoing" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.zig", "const a = 1;\nconst b = 2;\nfn add(one: u8) void {\n    call(\"text\");\n}\n");
    defer stage.deinit();
    const start = "const a = 1;\nconst b = 2;\n";
    // A block is the cursor, and a bar in Insert mode.
    try stage.write("gg2jw");
    try testing.expectEqual(start.len + 3, stage.model().selected()[0].cursor);
    try stage.write("f(");
    try testing.expectEqual(start.len + 6, stage.model().selected()[0].cursor);
    try stage.write("ci(");
    try stage.expect_seen("INSERT");
    try stage.write("two");
    try stage.press("escape");
    try stage.expect_seen("NORMAL");
    try testing.expect(try has(&stage, "fn add(two) void"));
    try stage.write("jf\"di\"");
    try testing.expect(try has(&stage, "call(\"\")"));
    try stage.write("uu");
    try testing.expect(try has(&stage, "fn add(one: u8) void"));
    // As in Neovim, the column stays.
    try stage.write("gg0wcwname");
    try stage.press("escape");
    try stage.write("j0w.");
    try testing.expect(try has(&stage, "const name = 1;\nconst name = 2;\n"));
    try stage.write("uu");
    try stage.write("ggyyP");
    try testing.expect(try has(&stage, "const a = 1;\nconst a = 1;\n"));
    try stage.write("$");
    try testing.expectEqual(11, stage.model().selected()[0].cursor);
    try stage.write("0dw");
    try testing.expect(try has(&stage, "a = 1;\nconst a = 1;\n"));
}

fn has(stage: *Stage, words: []const u8) !bool {
    const text = try stage.model().whole_text(gpa);
    defer gpa.free(text);
    if (std.mem.find(u8, text, words) != null) return true;
    std.debug.print("no \"{s}\" in:\n{s}\n", .{ words, text });
    return false;
}

test "Vim: a block, macros, the line of commands, searching and replacing" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.py", "one total\ntwo total\nthree\n");
    defer stage.deinit();
    try stage.press("ctrl+q");
    try stage.write("2j0I# ");
    try stage.press("escape");
    try testing.expect(try has(&stage, "# one total\n# two total\n# three\n"));
    try stage.write("u");
    try stage.write("ggqa");
    try stage.expect_seen("@a");
    try stage.write("A!");
    try stage.press("escape");
    try stage.write("jq2@a");
    try testing.expect(try has(&stage, "one total!\ntwo total!\nthree!\n"));
    try stage.write("gg02d");
    try stage.expect_seen("2d");
    try stage.press("escape");
    try stage.write("/tot");
    // The matches are seen while it is written.
    try stage.expect_seen("COMMAND");
    try testing.expect(boxes_in(&stage, look.now.match) + boxes_in(&stage, look.now.match_current) >= 1);
    try stage.press("enter");
    try testing.expectEqual(4, stage.model().selected()[0].cursor);
    try testing.expectEqual(1, boxes_in(&stage, look.now.match_current));
    try stage.write("n");
    try testing.expectEqual(15, stage.model().selected()[0].cursor);
    try stage.write(":noh");
    try stage.press("enter");
    try stage.run(&.{});
    try testing.expectEqual(0, boxes_in(&stage, look.now.match));
    try stage.write(":%s/total/sum/g");
    try stage.press("enter");
    try testing.expect(try has(&stage, "one sum!\ntwo sum!\nthree!\n"));
    try stage.write(":nosuch");
    try stage.press("enter");
    try stage.waits(10);
    var said = false;
    for ([_][]const u8{ "E492: Not an editor command: nosuch", "Not an editor command: nosuch", "Not a command: nosuch" }) |words| said = said or stage.sees(words);
    if (!said) stage.tell_seen();
    try testing.expect(said);
}

test "Vim: the clipboard, the folds, the commands of files and the tabs" {
    var stage: Stage = undefined;
    try stage.offline("zig", &.{ .{ "main.zig", "fn a() void {\n    b();\n}\nlast\n" }, .{ "two.zig", "two\n" } });
    defer stage.deinit();
    stage.client.preferences.now.vim = true;
    try stage.hears();
    try stage.run(&.{});
    const rows = stage.model().rows_count();
    try stage.write("zc");
    try testing.expect(stage.model().rows_count() < rows);
    try stage.write("zo");
    try testing.expectEqual(rows, stage.model().rows_count());
    try stage.write("\"+yyG\"+P");
    try testing.expect(try has(&stage, "last\nfn a() void {\n"));
    try stage.write(":e two.zig");
    try stage.press("enter");
    try stage.waits(10);
    try expect_text(stage.model(), "two\n");
    try stage.expect_seen("tab two.zig");
    try stage.write(":only");
    try stage.press("enter");
    try stage.waits(10);
    try testing.expect(!stage.sees("tab main.zig"));
    try stage.write(":e main.zig");
    try stage.press("enter");
    try stage.waits(10);
    try stage.expect_seen("tab main.zig");
    try stage.write(":bd");
    try stage.press("enter");
    try stage.waits(10);
    try testing.expect(!stage.sees("tab main.zig"));
    try stage.write(":e");
    try stage.press("enter");
    try stage.waits(10);
    try stage.expect_seen("Go to or run");
}

test "Vim: the file under the cursor, and a mark that goes from one file to another" {
    var stage: Stage = undefined;
    const main = "// see lib/two.zig:2, ./lib/two.zig and no.zig\nlast\n";
    try stage.offline("zig", &.{ .{ "main.zig", main }, .{ "lib/two.zig", "two\n// ../main.zig three.zig\n" }, .{ "lib/three.zig", "three\n" } });
    defer stage.deinit();
    stage.client.preferences.now.vim = true;
    try stage.hears();
    try stage.run(&.{});
    try stage.write("jlmAgg7lgF");
    try stage.waits(10);
    try expect_text(stage.model(), "two\n// ../main.zig three.zig\n");
    try testing.expectEqual(1, stage.model().cursor_position().line);
    // Beside the file where it is written.
    try stage.write("$gf");
    try stage.waits(10);
    try expect_text(stage.model(), "three\n");
    // To the letter of the mark.
    try stage.write("`A");
    try stage.waits(10);
    try expect_text(stage.model(), main);
    try testing.expectEqual(std.mem.find(u8, main, "ast").?, stage.model().selected()[0].cursor);
    // One that is not there is not made.
    try stage.write("gg$gf");
    try stage.waits(10);
    try expect_text(stage.model(), main);
    try stage.expect_seen("There is no no.zig in the workspace");
}

test "Vim: a new line has the indentation of the language and of the file" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.py", "def f():\n  a\n");
    defer stage.deinit();
    try stage.write("ggoif a:");
    try stage.press("enter");
    try stage.write("b");
    try stage.press("escape");
    try testing.expect(try has(&stage, "def f():\n  if a:\n    b\n  a\n"));
    try stage.write(">>");
    try testing.expect(try has(&stage, "  if a:\n      b\n"));
}

test "Vim: a bracket that closes goes back" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.cpp", "int f() {");
    defer stage.deinit();
    try stage.write("oa;");
    try stage.press("enter");
    try stage.write("}");
    try stage.press("escape");
    try expect_text(stage.model(), "int f() {\n    a;\n}");
}

test "Vim: what opens closes by itself" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.cpp", "");
    defer stage.deinit();
    try stage.write("if(\"a");
    try expect_text(stage.model(), "f(\"a\")");
    try stage.write("\");");
    try expect_text(stage.model(), "f(\"a\");");
    try stage.write("[");
    try stage.press("backspace");
    try expect_text(stage.model(), "f(\"a\");");
    try stage.write("{");
    try stage.press("enter");
    try stage.write("b");
    try expect_text(stage.model(), "f(\"a\");{\n    b\n}");
}

test "Vim: one that is off lets the keys write" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.py", "a\n");
    defer stage.deinit();
    stage.client.preferences.now.vim = false;
    try stage.hears();
    try stage.run(&.{});
    try stage.write("dd");
    try expect_text(stage.model(), "dda\n");
    try testing.expect(!stage.sees("NORMAL"));
}

fn wide_in(stage: *Stage, color: gpuzi.Color) u32 {
    var count: u32 = 0;
    for (stage.app.shown()) |shape| count += @intFromBool(shape.kind != .letter and shape.bounds[2] > 3 and std.meta.eql(shape.color, color));
    return count;
}

test "the marks of a selection, of the brackets and beside the scroll bar" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "Total = total\n(a  b)\nif total:\n    if a:\n        b\n" }});
    defer stage.deinit();
    const p = &look.now.p;
    // Two that are the same as the word that is selected, and the word itself under its selection.
    const same = boxes_in(&stage, p.surface0);
    try stage.waits(900);
    try click(&stage, 0, 9.1);
    try click(&stage, 0, 9.1);
    try expect_selected(&stage, 8, 13);
    try testing.expectEqual(same + 3, boxes_in(&stage, p.surface0));
    // The brackets of the cursor, both of them.
    try stage.waits(900);
    try click(&stage, 2, 0.1);
    try stage.run(&.{});
    // The guides of the block of the cursor have the same colour, and are one pixel wide.
    try testing.expectEqual(0, wide_in(&stage, p.surface1));
    try testing.expect(boxes_in(&stage, p.surface1) >= 1);
    try stage.waits(900);
    try click(&stage, 1, 0.1);
    try stage.run(&.{});
    try testing.expectEqual(2, wide_in(&stage, p.surface1));
    // The blanks that are selected are seen.
    const before = letters(&stage);
    try stage.waits(900);
    try click(&stage, 1, 2.1);
    try stage.run(&.{});
    try stage.press("shift+right");
    try stage.press("shift+right");
    try testing.expectEqual(before + 2, letters(&stage));
    // What is found has a mark beside the bar too, and the guides are down the blocks.
    const marks = boxes_in(&stage, look.now.match);
    try stage.press("ctrl+f");
    try stage.press("ctrl+a");
    try stage.write("a:");
    for (0..3) |_| try stage.run(&.{});
    try testing.expectEqual(1, stage.model().find.state().count);
    try testing.expectEqual(marks + 2, boxes_in(&stage, look.now.match) + boxes_in(&stage, look.now.match_current));
}

const folded = "fn a() void {\n    one();\n    two();\n    six();\n}\nconst last = 1;\n";

test "Vim: a fold that hides the cursor opens, so an operator takes one line and not all of it" {
    // Typed one by one, and together as an input method or a repeated key gives them.
    for ([_]bool{ false, true }) |is_together| {
        var stage: Stage = undefined;
        try vim_stage(&stage, "main.zig", folded);
        defer stage.deinit();
        const rows = stage.model().rows_count();
        try stage.write("zM");
        try testing.expect(stage.model().rows_count() < rows);
        // Moving over it leaves it closed.
        try stage.write("jk");
        try testing.expect(stage.model().rows_count() < rows);
        try stage.write("/two");
        try stage.press("enter");
        try testing.expectEqual(rows, stage.model().rows_count());
        try stage.write("zM");
        try testing.expect(stage.model().rows_count() < rows);
        if (is_together) try stage.gives("ndd") else try stage.write("ndd");
        try expect_text(stage.model(), "fn a() void {\n    one();\n    six();\n}\nconst last = 1;\n");
    }
}

test "a fold that hides the cursor opens after a search, and one that closes over the cursor stays" {
    var stage: Stage = undefined;
    try stage.offline("zig", &.{.{ "main.zig", folded }});
    defer stage.deinit();
    const rows = stage.model().rows_count();
    try stage.press("ctrl+home");
    try stage.press("down");
    try stage.press("ctrl+shift+[");
    try testing.expect(stage.model().rows_count() < rows);
    try stage.press("ctrl+f");
    try stage.write("two");
    try stage.press("enter");
    try testing.expectEqual(rows, stage.model().rows_count());
}

test "Vim: groups in a replacement, marks, the word under the cursor, all the folds, and a letter that is sought" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.zig", "fn a() void {\n    if (b) {\n        c(a);\n    }\n}\nconst a = 1;\n");
    defer stage.deinit();
    const rows = stage.model().rows_count();
    try stage.write("zM");
    try testing.expect(stage.model().rows_count() <= rows - 3);
    try stage.write("zR");
    try testing.expectEqual(rows, stage.model().rows_count());
    try stage.write("ggmaG'a");
    try testing.expectEqual(0, stage.model().cursor_position().line);
    try stage.write("w*");
    try testing.expectEqual(2, stage.model().cursor_position().line);
    try stage.write("N");
    try testing.expectEqual(0, stage.model().cursor_position().line);
    try stage.write("0:noh");
    try stage.press("enter");
    const yellow = letters_in(&stage, look.now.p.yellow);
    try stage.write("f)");
    try stage.write("0f(");
    try testing.expect(letters_in(&stage, look.now.p.yellow) >= yellow);
    try stage.write("G0k:s/\\(const\\) \\(a\\)/\\2 \\1/");
    try stage.press("enter");
    try testing.expect(try has(&stage, "}\na const = 1;"));
}

/// As high as a row: not the lines under the letters, nor the name of the mode.
fn boxes_sought(stage: *Stage) u32 {
    var count: u32 = 0;
    for (stage.app.shown()) |shape| {
        const is_box = shape.kind != .letter and shape.bounds[3] == @as(f32, @floatFromInt(look.now.row));
        count += @intFromBool(is_box and std.meta.eql(shape.color, look.now.p.yellow));
    }
    return count;
}

/// Of the block of Vim, which is as high as a row and as wide as a letter: a button has its colour.
fn caret_left(stage: *Stage) f32 {
    for (stage.app.shown()) |shape| {
        const is_box = shape.kind != .letter and shape.bounds[3] == @as(f32, @floatFromInt(look.now.row));
        if (is_box and shape.bounds[2] < 2 * stage.model().letter and std.meta.eql(shape.color, look.now.caret_block)) return shape.bounds[0];
    }
    return -1;
}

test "Vim: `f` goes on in the other lines, and where `;` can go has a box, until the next key" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.zig", "const a = 1; // aXbXcXd\n// X and X\n");
    defer stage.deinit();
    const before = boxes_sought(&stage);
    // Five in two lines, and the cursor is over one of them.
    try stage.write("fX");
    try testing.expectEqual(before + 4, boxes_sought(&stage));
    try stage.write(";;;");
    try testing.expectEqual(before + 4, boxes_sought(&stage));
    try testing.expectEqual(1, stage.model().cursor_position().line);
    try stage.write("gg");
    // `t` stays beside it, so all of them are seen.
    try stage.write("0tX");
    try testing.expectEqual(before + 5, boxes_sought(&stage));
    try stage.write("l");
    try testing.expectEqual(before, boxes_sought(&stage));
    try stage.write("0vfX");
    try testing.expectEqual(before + 4, boxes_sought(&stage));
    try stage.press("escape");
    try testing.expectEqual(before, boxes_sought(&stage));
}

test "Vim: a hint of the server has no box for the letter of `f`, as no key goes there" {
    var stage: Stage = undefined;
    try vim_stage(&stage, "main.zig", "const a = 1; // aXbXc\n");
    defer stage.deinit();
    const before = boxes_sought(&stage);
    var hint = model_zig.sized(c.blk_hint);
    hint.start = 7;
    hint.end = 7;
    hint.look = hints_zig.look_hint;
    hint.text = server_zig.piece_of(": XX");
    var mark: c.blk_mark = undefined;
    try testing.expectEqual(c.BLK_OK, c.blk_view_hint_add(stage.model().view, &hint, &mark));
    // The cursor is over the first of the two that are in the text.
    try stage.write("fX");
    try testing.expectEqual(before + 1, boxes_sought(&stage));
    // The cursor is over its letter, and not over the hint that goes before it.
    try stage.write("08l");
    const next = caret_left(&stage);
    try stage.write("h");
    try testing.expectApproxEqAbs(next - stage.model().letter, caret_left(&stage), 1);
}

test "the edits of a server: one step of undo, and the cursor comes back" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "a = 1\nprint(a)\n" }});
    defer stage.deinit();
    try click(&stage, 1, 7);
    try expect_selected(&stage, 13, 13);
    const long = "total";
    const edits = [_]c.blk_edit{
        .{ .start = 0, .end = 1, .text = long, .text_bytes = long.len },
        .{ .start = 12, .end = 13, .text = long, .text_bytes = long.len },
    };
    try testing.expect(stage.model().edit(&edits));
    try expect_text(stage.model(), "total = 1\nprint(total)\n");
    try stage.press("home");
    try stage.press("ctrl+z");
    try expect_text(stage.model(), "a = 1\nprint(a)\n");
    try expect_selected(&stage, 13, 13);
}

/// The memory of this process that no other one has, in bytes.
fn memory_own() !u64 {
    var room: [4096]u8 = undefined;
    const seen = try std.Io.Dir.cwd().readFile(std.testing.io, "/proc/self/smaps_rollup", &room);
    const name = "Private_Dirty:";
    const start = (std.mem.find(u8, seen, name) orelse return error.Unknown) + name.len;
    const end = std.mem.findScalarPos(u8, seen, start, 'k') orelse return error.Unknown;
    return 1024 * try std.fmt.parseInt(u64, std.mem.trim(u8, seen[start..end], " "), 10);
}

test "a small file takes little memory" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const models = try std.testing.allocator.alloc(Model, 8);
    defer std.testing.allocator.free(models);
    // As in the window, one of them for all the files of a language.
    var languages: @import("model.zig").Languages = .{};
    defer languages.deinit();
    for (models) |*model| model.* = .{ .languages = try languages.of_file("a.cpp", "int one;\n") };
    defer for (models) |*model| model.close();
    try models[0].open("a.cpp", "int one;\n");
    const before = try memory_own();
    for (models[1..]) |*model| try model.open("a.cpp", "int one;\n");
    const each = (try memory_own() -| before) / (models.len - 1);
    if (each > 3 << 20) std.debug.print("each file takes {d} KB\n", .{each >> 10});
    try std.testing.expect(each <= 3 << 20);
}
