//! The window without a screen: what somebody does, and what the graphics card would draw.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const main = @import("main.zig");
const code_zig = @import("code.zig");
const look = @import("look.zig");
const page_zig = @import("page.zig");
const model_zig = @import("model.zig");
const Files = @import("files.zig").Files;
const Model = model_zig.Model;

/// A text many times, and then another one. It is for `free`.
fn repeated(text: []const u8, times: usize, last: []const u8) ![]u8 {
    const made = try std.testing.allocator.alloc(u8, text.len * times + last.len);
    for (0..times) |index| @memcpy(made[index * text.len ..][0..text.len], text);
    @memcpy(made[times * text.len ..], last);
    return made;
}

fn expect_text(model: *const Model, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    const text = c.blk_document_text(model.document);
    const size = c.blk_text_end(text).byte;
    const found = try gpa.alloc(u8, size);
    defer gpa.free(found);
    var at: u64 = 0;
    while (at < size) {
        var bytes: [*c]const u8 = null;
        var count_now: u64 = 0;
        try std.testing.expectEqual(c.BLK_OK, c.blk_text_chunk(text, at, &bytes, &count_now));
        @memcpy(found[at..][0..count_now], bytes[0..count_now]);
        at += count_now;
    }
    try std.testing.expectEqualStrings(expected, found);
}

pub const Stage = struct {
    files: Files,
    /// Of the first file.
    model: *Model,
    ui: gpuzi.Ui,
    page: gpuzi.Entity(page_zig.Page),
    app: gpuzi.testing.HeadlessApp,
    time_ns: u64,

    fn open(stage: *Stage, path: []const u8, text: []const u8) !void {
        const gpa = std.testing.allocator;
        stage.time_ns = 1;
        stage.files = try .init(gpa, std.testing.io, path);
        stage.files.has_servers = false;
        try stage.files.add(path, text);
        stage.files.current().stamp = stage.files.stamp_of(path);
        stage.model = &stage.files.current().model;
        stage.ui = try .init(gpa, main.ui_options);
        stage.page = try page_zig.show(gpa, &stage.ui, &stage.files);
        stage.app = try .init(gpa, .{});
        try stage.run(&.{});
    }

    fn close(stage: *Stage) void {
        stage.app.deinit(std.testing.allocator);
        stage.ui.deinit(std.testing.allocator);
        stage.files.deinit();
    }

    /// Each run is a window of its own, which has the focus only after `focus_gained`. In one of the
    /// empty moments after each input it draws what changed.
    pub fn run(stage: *Stage, inputs: []const gpuzi.testing.Input) !void {
        var moments: [64]gpuzi.testing.Moment = undefined;
        var count_of: u32 = 0;
        for (0..inputs.len + 1) |index| {
            const input = if (index == 0) .focus_gained else inputs[index - 1];
            for (0..6) |later| {
                stage.time_ns += std.time.ns_per_ms;
                moments[count_of] = .{ .time_ns = stage.time_ns };
                if (later == 1) moments[count_of].event = .{ .input = input };
                count_of += 1;
            }
        }
        try stage.app.run(stage.ui.view(), moments[0..count_of]);
    }

    fn count(stage: *const Stage, kind: gpuzi.testing.PrimitiveKind) u32 {
        var found: u32 = 0;
        for (stage.app.shown()) |shape| found += @intFromBool(shape.kind == kind and stage.is_of_text(shape));
        return found;
    }

    /// Below the rows of the text is the line that says how things are.
    fn is_of_text(stage: *const Stage, shape: anytype) bool {
        return shape.bounds[1] < @as(f32, @floatFromInt(stage.model.settings.height));
    }

    fn press(stage: *Stage, comptime name: []const u8) !void {
        const key: gpuzi.testing.Key = @fromBackingInt(1);
        const stroke = gpuzi.testing.stroke(name);
        try stage.run(&.{
            .{ .modifiers_changed = stroke.modifiers },
            .{ .key_pressed = .{ .key = key, .stroke = stroke } },
            .{ .key_released = key },
        });
    }

    pub fn write(stage: *Stage, text: []const u8) !void {
        const key: gpuzi.testing.Key = @fromBackingInt(1);
        try stage.run(&.{
            .{ .key_pressed = .{ .key = key, .text = gpuzi.testing.KeyText.of(text).? } },
            .{ .key_released = key },
        });
    }

    /// An input method goes on with a word that is not written yet.
    pub fn compose(stage: *Stage, text: []const u8) !void {
        var moments: [12]gpuzi.testing.Moment = undefined;
        for (&moments, 0..) |*moment, index| {
            stage.time_ns += std.time.ns_per_ms;
            moment.* = .{ .time_ns = stage.time_ns };
            if (index == 1) moment.event = .{ .input = .focus_gained };
            if (index == 7) moment.event = .{ .composed = .{ .text = text } };
        }
        try stage.app.run(stage.ui.view(), &moments);
    }

    /// As when a server says something, which in a window is `wake_up`.
    fn draw_again(stage: *Stage) !void {
        {
            var page = stage.ui.lease(stage.page).?;
            defer page.release();
            var code = page.context.lease(page.value.state.code).?;
            defer code.release();
            code.value.draw_help(&code.context);
        }
        try stage.run(&.{});
    }

    /// The mouse goes there and stays for half a second.
    pub fn rest(stage: *Stage, at: gpuzi.testing.Point) !void {
        var moments: [60]gpuzi.testing.Moment = undefined;
        for (&moments, 0..) |*moment, index| {
            stage.time_ns += 10 * std.time.ns_per_ms;
            moment.* = .{ .time_ns = stage.time_ns };
            if (index == 0) moment.event = .{ .input = .focus_gained };
            if (index == 3) moment.event = .{ .input = .{ .pointer_entered = at } };
        }
        try stage.app.run(stage.ui.view(), &moments);
    }

    fn caret_top(stage: *const Stage) f32 {
        for (stage.app.shown()) |shape| {
            if (std.meta.eql(shape.color, look.caret_color)) return shape.bounds[1];
        }
        unreachable;
    }

    fn has_caret(stage: *const Stage) bool {
        return stage.caret_x() != null;
    }

    /// From the start of the text.
    fn caret_x(stage: *const Stage) ?f32 {
        for (stage.app.shown()) |shape| {
            if (std.meta.eql(shape.color, look.caret_color)) return shape.bounds[0] - code_zig.gutter;
        }
        return null;
    }

    /// How many colours the letters have.
    fn colors(stage: *const Stage) u32 {
        var seen: [32]gpuzi.Color = undefined;
        var found: u32 = 0;
        for (stage.app.shown()) |shape| {
            if (shape.kind != .letter or !stage.is_of_text(shape)) continue;
            for (seen[0..found]) |one| {
                if (std.meta.eql(one, shape.color)) break;
            } else {
                seen[found] = shape.color;
                found += 1;
            }
        }
        return found;
    }

    fn letter_x(stage: *const Stage, index: u32) f32 {
        var found: u32 = 0;
        for (stage.app.shown()) |shape| {
            if (shape.kind != .letter or !stage.is_of_text(shape)) continue;
            if (found == index) return shape.bounds[0];
            found += 1;
        }
        unreachable;
    }
};

test "a file in colours" {
    var stage: Stage = undefined;
    try stage.open("a.c", "int main(void) {\n\treturn 42; // 中文\n}\n");
    defer stage.close();
    // Four numbers of lines, the arrow of the fold, and the letters without the blanks.
    try std.testing.expectEqual(4 + 1 + 13 + 13 + 1, stage.count(.letter));
    try std.testing.expect(stage.colors() >= 5);
}

test "what is typed is seen" {
    var stage: Stage = undefined;
    try stage.open("a.txt", "b");
    defer stage.close();
    try std.testing.expectEqual(2, stage.count(.letter));
    try stage.write("xyz");
    try std.testing.expectEqual(5, stage.count(.letter));
}

test "each letter is where the font puts it" {
    var stage: Stage = undefined;
    // The letters after the tab, the Chinese ones and the emoji are in texts of their own.
    try stage.open("a.txt", "0\t0000中文0👍0");
    defer stage.close();
    const letter = stage.model.letter;
    try std.testing.expect(letter > 5);
    // The first one is the number of the line. The same letter is drawn at the same distance.
    const start = stage.letter_x(1);
    try std.testing.expectApproxEqAbs(start + 4 * letter, stage.letter_x(2), 0.51);
    try std.testing.expectApproxEqAbs(start + 7 * letter, stage.letter_x(5), 0.51);
}

test "what is not one letter for each code point is where the view says" {
    const samples = [_]struct { []const u8, u32 }{
        .{ "go 🇩🇴 x", 7 },
        .{ "नमस्ते दुनिया", 7 },
        .{ "ภาษาไทยที่นี่", 9 },
        .{ "كَتَبَتْ", 4 },
        .{ "שָׁלוֹם", 4 },
        .{ "e\u{301}\u{301}中👨‍👩‍👧\u{301}", 5 },
        .{ "a\t\u{301}é\t中", 10 },
    };
    for (samples) |sample| {
        errdefer std.debug.print("in {s}\n", .{sample[0]});
        // The same letter after it, and at the start of the next line.
        var room: [128]u8 = undefined;
        var stage: Stage = undefined;
        try stage.open("a.txt", try std.fmt.bufPrint(&room, "{s}x\nx", .{sample[0]}));
        defer stage.close();
        const letter = stage.model.letter;
        const wanted = @as(f32, @floatFromInt(sample[1])) * letter;
        const letters = stage.count(.letter);
        // Before the last one goes the number of its line.
        const start = stage.letter_x(letters - 1);
        try std.testing.expectApproxEqAbs(start + wanted, stage.letter_x(letters - 3), 1.01);
        try stage.press("end");
        try stage.press("left");
        try std.testing.expectApproxEqAbs(wanted, stage.caret_x().?, 0.51);
        // A click there goes to the letter that is painted there.
        const place = stage.model.selected()[0].cursor;
        try std.testing.expectEqual(sample[0].len, place);
        try stage.press("home");
        const at: gpuzi.testing.Point = .{ .x = code_zig.gutter + wanted + 0.1 * letter, .y = 11 };
        try stage.run(&.{ .{ .pointer_entered = at }, .{ .button_pressed = .left }, .{ .button_released = .left } });
        try std.testing.expectEqual(place, stage.model.selected()[0].cursor);
    }
}

test "a row that wraps starts where the view says" {
    var stage: Stage = undefined;
    // More than one row of wide letters, under its own indentation.
    const text = try repeated("中é", 80, "");
    defer std.testing.allocator.free(text);
    @memcpy(text[0..5], "    z");
    try stage.open("a.txt", text);
    defer stage.close();
    const letter = stage.model.letter;
    try stage.press("end");
    const row_end = stage.caret_x().?;
    try std.testing.expect(row_end > 60 * letter);
    try stage.press("right");
    try std.testing.expectEqual(1, stage.model.cursor_row());
    try std.testing.expect(stage.caret_x().? < 8 * letter);
}

test "letters that come together go in once" {
    const lines = try repeated("var a = 1;\n", 2_000, "hello()");
    defer std.testing.allocator.free(lines);
    var model: Model = .{};
    defer model.close();
    try model.open("a.js", lines[0 .. lines.len - "hello()".len]);
    // Without a frame between them, the last line has no colours yet and the bracket waits.
    try std.testing.expect(model.run(c.BLK_DO_BOTTOM, .{}));
    try std.testing.expect(model.run(c.BLK_DO_TYPE, .{ .flags = c.BLK_HOW_KEYBOARD, .text = "hello(" }));
    try expect_text(&model, lines);
}

test "undo comes back from more text than the first reserve" {
    const page = try repeated("some text of a page\n", 5_000, "");
    defer std.testing.allocator.free(page);
    var model: Model = .{};
    defer model.close();
    try model.open("a.txt", "start\n");
    for (0..60) |_| {
        try std.testing.expect(model.run(c.BLK_DO_SELECT_ALL, .{}));
        try std.testing.expect(model.run(c.BLK_DO_PASTE, .{ .text = page }));
    }
    while (model.document_info().can_undo == 1) try std.testing.expect(model.run(c.BLK_DO_UNDO, .{}));
    try expect_text(&model, "start\n");
}

test "a command changes every line of a big file" {
    const lines = try repeated("\tone\n", 40_000, "");
    defer std.testing.allocator.free(lines);
    var model: Model = .{};
    defer model.close();
    try model.open("a.txt", lines);
    try std.testing.expect(model.run(c.BLK_DO_SELECT_ALL, .{}));
    try std.testing.expect(model.run(c.BLK_DO_TAB, .{}));
    try std.testing.expect(model.run(c.BLK_DO_OUTDENT, .{}));
    try expect_text(&model, lines);
}

test "copying or cutting, and pasting over it, changes nothing" {
    for ([_][]const u8{ "copy", "cut" }) |how| {
        const is_cut = std.mem.eql(u8, how, "cut");
        var stage: Stage = undefined;
        // The first cursor is the last one of the text.
        const text = "one\ntwo\nthree";
        try stage.open("a.txt", text);
        defer stage.close();
        try stage.press("ctrl+end");
        try stage.press("ctrl+alt+up");
        try stage.press("ctrl+alt+up");
        try stage.press("shift+home");
        if (is_cut) try stage.press("ctrl+x") else try stage.press("ctrl+c");
        try expect_text(stage.model, if (is_cut) "\n\n" else text);
        try stage.press("ctrl+v");
        try expect_text(stage.model, text);
    }
}

test "each cursor gets its part, also if it has several lines" {
    var stage: Stage = undefined;
    const text = "a\nb\n-\na\nb";
    try stage.open("a.txt", text);
    defer stage.close();
    try stage.press("shift+down");
    try stage.press("shift+end");
    try stage.press("ctrl+d");
    try std.testing.expectEqual(2, stage.model.selected().len);
    try stage.press("ctrl+c");
    try stage.press("ctrl+v");
    try expect_text(stage.model, text);
}

test "cutting takes out what is in the clipboard, and no more" {
    const gpa = std.testing.allocator;
    var stage: Stage = undefined;
    try stage.open("a.txt", "one\ntwo");
    defer stage.close();
    // Without a selection it is the line, which goes back above.
    try stage.press("ctrl+x");
    try expect_text(stage.model, "two");
    try stage.press("ctrl+v");
    try expect_text(stage.model, "one\ntwo");

    // One byte more than what is copied: it says so, and leaves everything where it is.
    std.testing.log_level = .err;
    const long = try gpa.alloc(u8, model_zig.copied_bytes_max + 1);
    defer gpa.free(long);
    for (long, 0..) |*byte, index| byte.* = if (index % 20 == 19) '\n' else 'x';
    var other: Stage = undefined;
    try other.open("a.txt", long);
    defer other.close();
    try other.press("ctrl+a");
    try other.press("ctrl+x");
    try expect_text(other.model, long);
    // Without the last letter it fits, and all of it goes away and comes back.
    try other.press("shift+left");
    try other.press("ctrl+x");
    try expect_text(other.model, long[long.len - 1 ..]);
    try other.press("ctrl+v");
    try expect_text(other.model, long);
}

test "a click puts the cursor, and shift selects" {
    var stage: Stage = undefined;
    try stage.open("a.txt", "one\ntwo\nthree\n");
    defer stage.close();
    const letter = stage.model.letter;
    const at: gpuzi.testing.Point = .{ .x = code_zig.gutter + 2.1 * letter, .y = 22 + 11 };
    try stage.run(&.{ .{ .pointer_entered = at }, .{ .button_pressed = .left }, .{ .button_released = .left } });
    try std.testing.expectEqual(6, stage.model.selected()[0].cursor);
    try stage.press("shift+left");
    try stage.press("shift+left");
    const main_one = stage.model.selected()[0];
    try std.testing.expectEqual(6, main_one.anchor);
    try std.testing.expectEqual(4, main_one.cursor);
}

test "a long file is only drawn where it is seen" {
    const gpa = std.testing.allocator;
    const text = try gpa.alloc(u8, 200_000);
    defer gpa.free(text);
    for (text, 0..) |*byte, index| byte.* = if (index % 20 == 19) '\n' else 'x';
    var stage: Stage = undefined;
    try stage.open("a.txt", text);
    defer stage.close();
    try std.testing.expect(stage.count(.letter) < 2_000);
    try stage.press("ctrl+end");
    try std.testing.expectEqual(10_000, stage.model.cursor_row());
    try std.testing.expect(stage.has_caret());
}

test "a file is saved whole, with its permissions, also through a link" {
    const io = std.testing.io;
    var folder = std.testing.tmpDir(.{});
    defer folder.cleanup();
    try folder.dir.writeFile(io, .{ .sub_path = "real.txt", .data = "one\r\ntwo\r\n" });
    try folder.dir.setFilePermissions(io, "real.txt", .fromMode(0o640), .{});
    try folder.dir.symLink(io, "real.txt", "link.txt", .{});
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const at = room[0..try folder.dir.realPath(io, &room)];
    var path_room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_room, "{s}/link.txt", .{at});
    var stage: Stage = undefined;
    try stage.open(path, "one\r\ntwo\r\n");
    defer stage.close();
    try stage.write("x");
    try stage.press("ctrl+s");
    const saved = try folder.dir.readFileAlloc(io, "real.txt", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings("xone\r\ntwo\r\n", saved);
    const real = try folder.dir.statFile(io, "real.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(0o640, real.permissions.toMode() & 0o777);
    const link = try folder.dir.statFile(io, "link.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(.sym_link, link.kind);
}

test "find goes from one match to the next, and replaces them all" {
    var stage: Stage = undefined;
    try stage.open("a.txt", "one two\none two\none\n");
    defer stage.close();
    try stage.press("ctrl+f");
    try stage.press("ctrl+a");
    try stage.write("two");
    try std.testing.expectEqual(2, stage.model.find.state().count);
    try std.testing.expectEqual(4, stage.model.selected()[0].anchor);
    try stage.press("enter");
    try std.testing.expectEqual(12, stage.model.selected()[0].anchor);
    try stage.press("ctrl+h");
    try stage.write("2");
    try stage.press("ctrl+alt+enter");
    try expect_text(stage.model, "one 2\none 2\none\n");
    // The keys are for the text again.
    try stage.press("escape");
    try std.testing.expect(!stage.model.find.is_open);
    try stage.press("ctrl+z");
    try expect_text(stage.model, "one two\none two\none\n");
}

test "a fold hides its lines, and opens again" {
    var stage: Stage = undefined;
    try stage.open("a.c", "void f(void) {\n    a();\n    b();\n}\n");
    defer stage.close();
    const rows = stage.model.rows_count();
    try stage.press("ctrl+shift+[");
    try std.testing.expectEqual(rows - 2, stage.model.rows_count());
    // Its arrow, beside the number of the line.
    const at: gpuzi.testing.Point = .{ .x = code_zig.gutter - 10, .y = 11 };
    try stage.run(&.{ .{ .pointer_entered = at }, .{ .button_pressed = .left }, .{ .button_released = .left } });
    try std.testing.expectEqual(rows, stage.model.rows_count());
}

test "a fold whose lines were deleted has no arrow" {
    var model: Model = .{};
    defer model.close();
    try model.open("a.c", "void f(void) {\n    a();\n    b();\n}\n");
    var state: u32 = c.BLK_FOLDS_MORE;
    while (state == c.BLK_FOLDS_MORE) try model_zig.check(c.blk_folds_step(model.folds, &state));
    try std.testing.expect(model.fold_at(0) != null);
    try std.testing.expect(model.edit(&.{.{ .start = 13, .end = 34, .text = null, .text_bytes = 0 }}));
    try std.testing.expectEqual(null, model.fold_at(0));
}

test "two clicks select a word, and three a line" {
    var stage: Stage = undefined;
    try stage.open("a.txt", "one two\nthree\n");
    defer stage.close();
    const at: gpuzi.testing.Point = .{ .x = code_zig.gutter + 5.2 * stage.model.letter, .y = 11 };
    const click = [_]gpuzi.testing.Input{ .{ .pointer_entered = at }, .{ .button_pressed = .left }, .{ .button_released = .left } };
    try stage.run(&click);
    try stage.run(&click);
    var selected = stage.model.selected()[0];
    try std.testing.expectEqual(4, selected.anchor);
    try std.testing.expectEqual(7, selected.cursor);
    try stage.run(&click);
    selected = stage.model.selected()[0];
    try std.testing.expectEqual(0, selected.anchor);
    try std.testing.expectEqual(8, selected.cursor);
}

/// A folder with some files, and the window over the first one.
pub const Project = struct {
    folder: std.testing.TmpDir,
    room: [std.Io.Dir.max_path_bytes]u8,
    at: []const u8,
    command: [std.Io.Dir.max_path_bytes + 1]u8,
    stage: Stage,

    pub fn open(own: *Project, files: []const [2][]const u8) !void {
        own.folder = std.testing.tmpDir(.{});
        errdefer own.folder.cleanup();
        for (files) |one| try own.write(one[0], one[1]);
        own.at = own.room[0..try own.folder.dir.realPath(std.testing.io, &own.room)];
        // A project of its own: without it the window would work on the repository that it is in.
        const made = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "git", "init", "-q", own.at } });
        defer std.testing.allocator.free(made.stdout);
        defer std.testing.allocator.free(made.stderr);
        try std.testing.expectEqualStrings("", made.stderr);
        var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try own.stage.open(try std.fmt.bufPrint(&room, "{s}/nothing", .{own.at}), "");
        own.stage.files.has_servers = true;
        // It runs in the folder of the project, so it is a whole path.
        const pretend = @import("test_paths").pretend_server;
        const size = try std.Io.Dir.cwd().realPathFile(std.testing.io, pretend, own.command[0 .. own.command.len - 1]);
        own.command[size] = 0;
        own.stage.files.command = own.command[0..size :0];
        try own.show(files[0][0]);
        try std.testing.expectEqualStrings(own.at, own.stage.files.folder);
        // The one that no file has goes away.
        own.stage.files.remove(0);
    }

    fn write(own: *Project, name: []const u8, text: []const u8) !void {
        try own.folder.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = text });
    }

    /// Opens it and puts it in the window.
    pub fn show(own: *Project, name: []const u8) !void {
        var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
        try own.stage.files.open(try std.fmt.bufPrint(&room, "{s}/{s}", .{ own.at, name }));
        own.stage.model = &own.stage.files.current().model;
        // The window goes from the one before it to it.
        own.stage.files.step(false);
        try own.stage.press("ctrl+tab");
    }

    pub fn start_vim(own: *Project) !void {
        try own.stage.press("ctrl+shift+p");
        try own.stage.write("vim");
        try own.stage.press("enter");
        try std.testing.expect(own.stage.files.vim != null);
    }

    pub fn close(own: *Project) void {
        own.stage.close();
        own.folder.cleanup();
    }
};

test "several files, each one with its text and its cursor" {
    var own: Project = undefined;
    try own.open(&.{ .{ "one.txt", "one\n" }, .{ "two.txt", "two\n" } });
    defer own.close();
    const stage = &own.stage;
    try stage.press("end");
    try own.show("two.txt");
    try stage.write("x");
    try expect_text(stage.model, "xtwo\n");
    try stage.press("ctrl+tab");
    try std.testing.expectEqual(0, stage.files.at);
    const first = &stage.files.current().model;
    try expect_text(first, "one\n");
    try std.testing.expectEqual(3, first.selected()[0].cursor);
    try stage.write("y");
    try expect_text(first, "oney\n");
    // The first time it says that there are changes, and the second one it closes.
    try stage.press("ctrl+w");
    try std.testing.expectEqual(2, stage.files.list.items.len);
    try stage.press("ctrl+w");
    try std.testing.expectEqual(1, stage.files.list.items.len);
    try expect_text(&stage.files.current().model, "xtwo\n");
    // The window always has one.
    try stage.press("ctrl+w");
    try stage.press("ctrl+w");
    try std.testing.expectEqual(1, stage.files.list.items.len);
}

test "another file is shown where its cursor is" {
    const text = try repeated("some words that go on for a while\n", 900, "");
    defer std.testing.allocator.free(text);
    var own: Project = undefined;
    try own.open(&.{ .{ "one.txt", "one\n" }, .{ "two.txt", text } });
    defer own.close();
    try own.stage.files.open(own.stage.files.current().path);
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try own.stage.files.open(try std.fmt.bufPrint(&room, "{s}/two.txt", .{own.at}));
    own.stage.files.go_to_position(400, 3, c.BLK_ENCODING_UTF8);
    try own.stage.press("ctrl+tab");
    try std.testing.expect(own.stage.has_caret());
    try own.stage.press("ctrl+tab");
    try std.testing.expectEqual(400, own.stage.files.current().model.cursor_row());
    try std.testing.expect(own.stage.has_caret());
}

test "a line by its number, and back" {
    var stage: Stage = undefined;
    const text = try repeated("some words\n", 500, "");
    defer std.testing.allocator.free(text);
    try stage.open("a.txt", text);
    defer stage.close();
    try stage.press("right");
    try stage.press("ctrl+g");
    try stage.write("321");
    try stage.press("enter");
    try std.testing.expectEqual(320 * 11, stage.model.selected()[0].cursor);
    try std.testing.expect(stage.has_caret());
    // It is in the middle, and not in the last row.
    var top: f32 = 0;
    for (stage.app.shown()) |shape| {
        if (std.meta.eql(shape.color, look.caret_color)) top = shape.bounds[1];
    }
    const height: f32 = @floatFromInt(stage.model.settings.height);
    try std.testing.expectApproxEqAbs(height / 2, top, 3 * model_zig.row_height);
    // The keys are for the text again.
    try stage.write("z");
    try std.testing.expectEqual(320 * 11 + 1, stage.model.selected()[0].cursor);
}

test "what somebody else writes is read, and is not lost" {
    var own: Project = undefined;
    try own.open(&.{.{ "one.txt", "one\ntwo\nthree\n" }});
    defer own.close();
    const files = &own.stage.files;
    try std.testing.expectEqual(.nothing, files.look());
    try own.stage.press("ctrl+end");
    try own.write("one.txt", "one\r\n2 and more\r\nthree\r\n");
    try std.testing.expectEqual(.read, files.look());
    try expect_text(own.stage.model, "one\n2 and more\nthree\n");
    try std.testing.expect(!files.current().is_changed());
    // The cursor goes with its text, and what was there comes back with undo.
    try std.testing.expectEqual(21, own.stage.model.selected()[0].cursor);
    try own.stage.press("ctrl+z");
    try expect_text(own.stage.model, "one\ntwo\nthree\n");
    // Now it has changes here, so neither of them is thrown away without saying it.
    try own.write("one.txt", "other");
    try std.testing.expectEqual(.conflict, files.look());
    try std.testing.expectEqual(.nothing, files.look());
    files.current().is_warned = false;
    try std.testing.expectError(error.Changed, files.save());
    try files.save();
    const saved = try own.folder.dir.readFileAlloc(std.testing.io, "one.txt", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", saved);
}

/// Until something is so, because the server is another process.
fn wait_for(own: *Project, comptime is_so: fn (*Project) bool) !void {
    for (0..500) |_| {
        own.stage.files.listen();
        if (is_so(own)) return;
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TooLate;
}

fn has_problem(own: *Project) bool {
    return own.stage.files.current().model.help.problems.items.len == 1;
}

fn has_proposals(own: *Project) bool {
    return own.stage.files.current().model.help.is_open();
}

fn has_words(own: *Project) bool {
    return own.stage.files.current().model.help.words.items.len > 0;
}

fn has_place(own: *Project) bool {
    return own.stage.files.current().model.help.elsewhere != null;
}

test "what was not saved is there the next time" {
    const io = std.testing.io;
    var own: Project = undefined;
    try own.open(&.{ .{ "one.txt", "one\r\ntwo\r\n" }, .{ "two.txt", "same\n" } });
    defer own.close();
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const kept = try std.fmt.bufPrint(&room, "{s}/kept/here", .{own.at});
    own.stage.files.kept = kept;
    try own.show("two.txt");
    try own.show("one.txt");
    try own.stage.write("a");
    try std.testing.expectEqual(1, own.stage.files.keep_unsaved());
    const path = own.stage.files.current().path;

    var later: Files = try .init(std.testing.allocator, io, path);
    defer later.deinit();
    later.has_servers = false;
    later.kept = kept;
    try later.open(path);
    try expect_text(&later.current().model, "aone\ntwo\n");
    try std.testing.expect(later.current().is_changed());
    try std.testing.expect(later.current().restored == .yes);
    // The file is as it was, and somebody writes it before this one is saved.
    try own.write("one.txt", "one\r\ntwo\r\nthree\r\n");
    try std.testing.expectError(error.Changed, later.save());
    try later.save();
    const saved = try own.folder.dir.readFileAlloc(io, "one.txt", std.testing.allocator, .unlimited);
    defer std.testing.allocator.free(saved);
    try std.testing.expectEqualStrings("aone\r\ntwo\r\n", saved);
    // Now nothing waits for the next time.
    try std.testing.expectEqual(0, later.keep_unsaved());
    var last: Files = try .init(std.testing.allocator, io, path);
    defer last.deinit();
    last.has_servers = false;
    last.kept = kept;
    try last.open(path);
    try std.testing.expect(!last.current().is_changed());
}

/// Each letter is a key, as they come from a keyboard.
fn type_keys(stage: *Stage, letters: []const u8) !void {
    for (letters) |letter| try stage.write(&.{letter});
}

fn vim_mode(own: *Project) u32 {
    return own.stage.files.vim.?.state(own.stage.model).?.mode;
}

fn open_with_vim(own: *Project, files: []const [2][]const u8) !void {
    try own.open(files);
    errdefer own.close();
    try own.show(files[0][0]);
    try own.start_vim();
}

test "with the keys of Vim, letters are commands until one inserts" {
    var own: Project = undefined;
    try open_with_vim(&own, &.{.{ "one.zig", "const one = 1;\nconst two = 2;\nconst three = 3;\n" }});
    defer own.close();
    const model = own.stage.model;
    try std.testing.expectEqual(c.BLK_VIM_NORMAL, vim_mode(&own));
    try type_keys(&own.stage, "jwciwfour");
    try std.testing.expectEqual(c.BLK_VIM_INSERT, vim_mode(&own));
    try expect_text(model, "const one = 1;\nconst four = 2;\nconst three = 3;\n");
    try own.stage.press("escape");
    try std.testing.expectEqual(c.BLK_VIM_NORMAL, vim_mode(&own));
    try type_keys(&own.stage, "jb.");
    try expect_text(model, "const one = 1;\nconst four = 2;\nconst four = 3;\n");
    try type_keys(&own.stage, "uu");
    try expect_text(model, "const one = 1;\nconst two = 2;\nconst three = 3;\n");
    try own.stage.press("ctrl+r");
    try expect_text(model, "const one = 1;\nconst four = 2;\nconst three = 3;\n");
    // Enter goes down, and does not write a line.
    try type_keys(&own.stage, "gg");
    try own.stage.press("enter");
    try own.stage.press("tab");
    try expect_text(model, "const one = 1;\nconst four = 2;\nconst three = 3;\n");
    // Macros, and what a click does.
    try type_keys(&own.stage, "ggqqA!");
    try own.stage.press("escape");
    try type_keys(&own.stage, "jq2@q");
    try expect_text(model, "const one = 1;!\nconst four = 2;!\nconst three = 3;!\n");
}

test "Vim goes with the clipboard, the folds, the files and the find of the window" {
    var own: Project = undefined;
    try open_with_vim(&own, &.{ .{ "one.zig", "fn a() void {\n    b();\n}\nlast\n" }, .{ "two.txt", "two\n" } });
    defer own.close();
    const stage = &own.stage;
    const rows = stage.model.rows_count();
    try type_keys(stage, "zc");
    try std.testing.expect(stage.model.rows_count() < rows);
    try type_keys(stage, "zo");
    try std.testing.expectEqual(rows, stage.model.rows_count());
    try type_keys(stage, "\"+yyG\"+P");
    try expect_text(stage.model, "fn a() void {\n    b();\n}\nlast\nfn a() void {\n");
    // The line of commands.
    try type_keys(stage, ":%s/a/x/g");
    try std.testing.expectEqual(c.BLK_VIM_COMMAND_LINE, vim_mode(&own));
    try stage.press("enter");
    try expect_text(stage.model, "fn x() void {\n    b();\n}\nlxst\nfn x() void {\n");
    try type_keys(stage, ":w");
    try stage.press("enter");
    try std.testing.expect(!stage.files.current().is_changed());
    try type_keys(stage, ":e ");
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try type_keys(stage, try std.fmt.bufPrint(&room, "{s}/two.txt", .{own.at}));
    try stage.press("enter");
    stage.model = &stage.files.current().model;
    try expect_text(stage.model, "two\n");
    // It has the keys of Vim too, and closes only if nothing is lost.
    try type_keys(stage, "x:q");
    try stage.press("enter");
    try expect_text(&stage.files.current().model, "wo\n");
    try type_keys(stage, ":q!");
    try stage.press("enter");
    stage.model = &stage.files.current().model;
    try expect_text(stage.model, "fn x() void {\n    b();\n}\nlxst\nfn x() void {\n");
    // `ctrl+f` is a page, and `ctrl+w` never closes the file.
    const count = stage.files.list.items.len;
    try stage.press("ctrl+f");
    try stage.press("ctrl+w");
    try type_keys(stage, "w");
    try std.testing.expect(!stage.model.find.is_open);
    try std.testing.expectEqual(count, stage.files.list.items.len);
}

test "a macro that closes the last file again and again closes the window once" {
    var own: Project = undefined;
    try open_with_vim(&own, &.{.{ "one.txt", "one\n" }});
    defer own.close();
    const stage = &own.stage;
    try type_keys(stage, "qa:q");
    try stage.press("enter");
    try type_keys(stage, "q20@a");
    try expect_text(stage.model, "one\n");
}

test "a command of Vim that needs more room than the document has gets it" {
    var own: Project = undefined;
    const gpa = std.testing.allocator;
    const text = try repeated("one line of some letters\n", 4_000, "last\n");
    defer gpa.free(text);
    try open_with_vim(&own, &.{.{ "long.txt", text }});
    defer own.close();
    const stage = &own.stage;
    // 100 KB, sixty times: more than the MiB that a file has at first.
    try type_keys(stage, "yG60P");
    const lines = c.blk_text_end(c.blk_document_text(stage.model.document)).line;
    // The empty line after the last end of line is one more, as the window shows it.
    try std.testing.expectEqual(4_002 * 61 - 1, lines);
    try type_keys(stage, ":%s/letters/words/g");
    try stage.press("enter");
    try type_keys(stage, "uu");
    try expect_text(stage.model, text);
    try stage.press("ctrl+r");
    try std.testing.expectEqual(lines, c.blk_text_end(c.blk_document_text(stage.model.document)).line);
}

test "ctrl+o goes back in the file, and then to the one before" {
    var own: Project = undefined;
    try open_with_vim(&own, &.{
        .{ "one.txt", "a\nb\nc\n" },
        .{ "two.txt", "one\ntwo\nthree\nfour\nfive\n" },
    });
    defer own.close();
    const stage = &own.stage;
    const files = &stage.files;
    try own.show("one.txt");
    try type_keys(stage, "j");
    // As a definition in another file.
    files.leave_mark();
    try own.show("two.txt");
    files.go_to(8);
    try type_keys(stage, "G");
    try stage.press("ctrl+o");
    try std.testing.expectEqual(8, files.current().model.selected()[0].cursor);
    try stage.press("ctrl+o");
    try std.testing.expectEqualStrings("one.txt", std.fs.path.basename(files.current().name));
    try std.testing.expectEqual(2, files.current().model.selected()[0].cursor);
    // In Insert mode it is another thing.
    try type_keys(stage, "i");
    files.leave_mark();
    try stage.press("ctrl+o");
    try std.testing.expectEqualStrings("one.txt", std.fs.path.basename(files.current().name));
}

test "the settings of Vim of a person, and the usual keys again" {
    var own: Project = undefined;
    try own.open(&.{.{ "one.txt", "One two\nthree\n" }});
    defer own.close();
    const stage = &own.stage;
    try own.show("one.txt");
    stage.files.vim_settings = "\" Mine\n\n:set ignorecase\nset nosuch\nnnoremap <Space>f A!<Esc>\nnnoremap X <Plug>(file-next)\n";
    try std.testing.expectEqual(4, (try stage.files.flip_vim()).?);
    try std.testing.expectEqual(null, try stage.files.flip_vim());
    try std.testing.expectEqual(null, stage.files.vim);
    try own.start_vim();
    try type_keys(stage, "jx f");
    try expect_text(stage.model, "One two\nhree!\n");
    try type_keys(stage, "/one");
    try stage.press("enter");
    try std.testing.expectEqual(0, stage.model.selected()[0].cursor);
    try stage.press("ctrl+shift+p");
    try stage.write("vim");
    try stage.press("enter");
    try std.testing.expectEqual(null, stage.files.vim);
    try type_keys(stage, "dd");
    try expect_text(stage.model, "ddOne two\nhree!\n");
}

test "the keys of Vim move the screen as the ones of the window do" {
    var own: Project = undefined;
    var text: [4 * 400]u8 = undefined;
    for (0..400) |line| _ = std.fmt.bufPrint(text[4 * line ..][0..4], "{d:0>3}\n", .{line}) catch unreachable;
    try open_with_vim(&own, &.{.{ "long.txt", &text }});
    defer own.close();
    const stage = &own.stage;
    try stage.run(&.{});
    try type_keys(stage, "200Gzt");
    try stage.run(&.{});
    const height = stage.model.settings.height;
    try std.testing.expect(cursor_top(stage).? < 2 * model_zig.row_height);
    try type_keys(stage, "zb");
    try stage.run(&.{});
    try std.testing.expect(cursor_top(stage).? > @as(f32, @floatFromInt(height)) - 3 * model_zig.row_height);
    const before = cursor_top(stage).?;
    try stage.press("ctrl+y");
    try stage.press("ctrl+e");
    try stage.press("ctrl+e");
    try stage.run(&.{});
    try std.testing.expectApproxEqAbs(before - model_zig.row_height, cursor_top(stage).?, model_zig.row_height + 1);
}

/// Where the block of the cursor is, from the top of the text.
fn cursor_top(stage: *Stage) ?f32 {
    for (stage.app.shown()) |shape| {
        if (std.meta.eql(shape.color, look.caret_block_color)) return shape.bounds[1];
    }
    return null;
}

test "a kept text does not hide what somebody else wrote after it" {
    const io = std.testing.io;
    var own: Project = undefined;
    try own.open(&.{.{ "one.txt", "one\n" }});
    defer own.close();
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const kept = try std.fmt.bufPrint(&room, "{s}/kept", .{own.at});
    own.stage.files.kept = kept;
    try own.show("one.txt");
    try own.stage.write("a");
    try std.testing.expectEqual(1, own.stage.files.keep_unsaved());
    try io.sleep(.fromMilliseconds(20), .awake);
    try own.write("one.txt", "other\n");

    const path = own.stage.files.current().path;
    var later: Files = try .init(std.testing.allocator, io, path);
    defer later.deinit();
    later.has_servers = false;
    later.kept = kept;
    try later.open(path);
    try expect_text(&later.current().model, "aone\n");
    try std.testing.expectError(error.Changed, later.save());
}

test "a file that is not UTF-8 is not written without saying it" {
    var own: Project = undefined;
    const bytes = "caf\xE9\n";
    try own.open(&.{.{ "latin.txt", bytes }});
    defer own.close();
    try own.show("latin.txt");
    try own.stage.write("a");
    const files = &own.stage.files;
    try std.testing.expectError(error.NotUtf8, files.save());
    var room: [64]u8 = undefined;
    const old = try own.folder.dir.readFile(std.testing.io, "latin.txt", &room);
    try std.testing.expectEqualStrings(bytes, old);
    try files.save();
    try std.testing.expectEqualStrings("acaf\u{FFFD}\n", try own.folder.dir.readFile(std.testing.io, "latin.txt", &room));
    // The file is as the text now.
    try own.stage.write("b");
    try files.save();
}

test "one server helps with two files" {
    var own: Project = undefined;
    try own.open(&.{ .{ "one.c", "x " }, .{ "two.c", "a bad b" } });
    defer own.close();
    const stage = &own.stage;
    const files = &stage.files;
    // What is wrong in the second one is not said of the first one.
    try own.show("two.c");
    try wait_for(&own, has_problem);
    try std.testing.expectEqual(null, stage.model.help.problem_at(0));
    try std.testing.expectEqualStrings("This is bad", stage.model.help.problem_at(3).?.message);
    try std.testing.expectEqual(null, files.servers[1]);
    files.step(true);
    try std.testing.expect(!has_problem(&own));
    // The proposals, and one of them in the text.
    try own.show("one.c");
    try stage.press("end");
    try stage.write("a");
    try stage.press("ctrl+space");
    try wait_for(&own, has_proposals);
    try stage.press("down");
    try stage.press("enter");
    try expect_text(stage.model, "use apricot;\nx apricot");
    try stage.press("ctrl+k");
    try wait_for(&own, has_words);
    try std.testing.expectEqualStrings("It is a fruit\nor a word", stage.model.help.words.items);
    // It says that all is defined in the last file that it was told of, and the editor comes back.
    const before = stage.model.selected()[0].cursor;
    var last: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const address = try std.fmt.bufPrint(&last, "file://{s}/two.c", .{own.at});
    stage.model.help.elsewhere = .{
        .address = try std.heap.c_allocator.dupe(u8, address),
        .line = 0,
        .unit = 4,
        .encoding = c.BLK_ENCODING_UTF8,
    };
    try std.testing.expect(has_place(&own));
    try std.testing.expect(try files.follow_elsewhere());
    try expect_text(&files.current().model, "a bad b");
    try std.testing.expectEqual(4, files.current().model.selected()[0].cursor);
    try std.testing.expect(files.go_back());
    try std.testing.expectEqual(stage.model, &files.current().model);
    try std.testing.expectEqual(before, stage.model.selected()[0].cursor);
}

test "a proposal goes in with all its other edits, or not at all" {
    var own: Project = undefined;
    try own.open(&.{ .{ "one.c", "" }, .{ "two.c", "" } });
    defer own.close();
    const stage = &own.stage;
    const size = std.mem.indexOfScalar(u8, &own.command, 0).?;
    // Another command is another server, for the second file.
    @memcpy(own.command[size..][0..6], " long\x00");
    stage.files.command = own.command[0 .. size + 5 :0];
    try own.show("two.c");
    try stage.write("wro");
    try stage.press("ctrl+space");
    try wait_for(&own, has_proposals);
    try stage.press("enter");
    try expect_text(stage.model, "wro"); // Two of them are over the same letter.
    try stage.press("ctrl+a");
    try stage.write("last250");
    try stage.press("ctrl+space");
    try wait_for(&own, has_proposals);
    try stage.press("enter");
    var room: [512]u8 = undefined;
    var wanted: std.Io.Writer = .fixed(&room);
    for (0..17) |index| try wanted.print("use {d};\n", .{index});
    try wanted.writeAll("last250");
    try expect_text(stage.model, wanted.buffered());
}

test "the box with a list has no help of the mouse over it" {
    var own: Project = undefined;
    try own.open(&.{.{ "one.txt", "one two\n" }});
    defer own.close();
    const stage = &own.stage;
    try own.show("one.txt");
    const help = &stage.model.help;
    help.is_telling = true;
    try help.words.appendSlice(std.heap.c_allocator, "Something");
    try stage.press("ctrl+p");
    try std.testing.expect(!help.is_telling);
    try std.testing.expectEqual(0, help.words.items.len);
}

fn has_answer(own: *Project) bool {
    return own.stage.files.work.news != .nothing;
}

/// What the page does when the server says something, which in a window is `wake_up`.
fn hear(own: *Project) !void {
    try wait_for(own, has_answer);
    {
        var page = own.stage.ui.lease(own.stage.page).?;
        defer page.release();
        _ = try page.context.timers().after(page.context.on(.hear_work), 1);
    }
    try own.stage.run(&.{});
}

fn expect_said(own: *Project, expected: []const u8) !void {
    var page = own.stage.ui.lease(own.stage.page).?;
    defer page.release();
    try std.testing.expectEqualStrings(expected, page.value.data.message);
}

test "another name for something, in every file that has it" {
    var own: Project = undefined;
    try own.open(&.{ .{ "one.c", "x + 1;\n" }, .{ "two.c", "x + 2;\n" } });
    defer own.close();
    const files = &own.stage.files;
    try wait_for(&own, is_ready);
    try own.stage.press("f2");
    try own.stage.press("ctrl+a");
    try own.stage.write("pear");
    try own.stage.press("enter");
    try hear(&own);
    try expect_said(&own, "2 places of 2 files renamed, and not saved");
    // The other file was opened, and the one that is seen is the same.
    try std.testing.expectEqual(2, files.list.items.len);
    try std.testing.expectEqual(0, files.at);
    try expect_text(&files.list.items[0].model, "pear + 1;\n");
    try expect_text(&files.list.items[1].model, "pear + 2;\n");
    try std.testing.expect(files.list.items[1].is_changed());
    try own.stage.press("ctrl+alt+s");
    try std.testing.expect(!files.list.items[0].is_changed() and !files.list.items[1].is_changed());
    // It is one step of undo.
    try own.stage.press("ctrl+z");
    try expect_text(&files.current().model, "x + 1;\n");
}

fn is_ready(own: *Project) bool {
    const server = own.stage.files.current().model.help.server orelse return false;
    return server.link.is_ready;
}

test "the symbols of a file and the places where a name is" {
    var own: Project = undefined;
    try own.open(&.{.{ "one.c", "one two\n  three\n" }});
    defer own.close();
    const model = &own.stage.files.current().model;
    try wait_for(&own, is_ready);
    try own.stage.press("ctrl+shift+o");
    try hear(&own);
    try own.stage.write("pe");
    try own.stage.press("enter");
    try std.testing.expectEqual(3, model.selected()[0].cursor);
    try own.stage.press("shift+f12");
    try hear(&own);
    // They are in the order of the text.
    const rows = own.stage.files.work.rows.items;
    try std.testing.expectEqual(2, rows.len);
    try std.testing.expect(std.mem.endsWith(u8, rows[0].label, "one.c:1"));
    try std.testing.expectEqualStrings("three", rows[1].detail);
    try own.stage.press("down");
    try own.stage.press("enter");
    try std.testing.expectEqual(10, model.selected()[0].cursor);
    try own.stage.press("alt+left");
    try std.testing.expectEqual(3, model.selected()[0].cursor);
}

test "a fix, a command of the server and the format of a file" {
    var own: Project = undefined;
    try own.open(&.{.{ "one.c", "a bad b" }});
    defer own.close();
    const model = &own.stage.files.current().model;
    try wait_for(&own, has_problem);
    try own.stage.press("ctrl+shift+m");
    try own.stage.press("enter");
    try std.testing.expectEqual(2, model.selected()[0].cursor);
    // Without its edit, the server is asked for the rest of it.
    try own.stage.press("ctrl+.");
    try hear(&own);
    try std.testing.expectEqual(2, own.stage.files.work.rows.items.len);
    try own.stage.press("enter");
    try hear(&own);
    try expect_text(model, "a good b");
    try own.stage.press("ctrl+.");
    try hear(&own);
    try own.stage.write("done");
    try own.stage.press("enter");
    try hear(&own);
    try expect_text(model, "done a good b");
    try own.stage.press("alt+shift+f");
    try hear(&own);
    try expect_text(model, "d\nne a good b");
    try expect_said(&own, "Formatted");
}

fn has_arguments(own: *Project) bool {
    return own.stage.files.current().model.help.arguments.state().count > 0;
}

test "the arguments of a function while they are written" {
    var own: Project = undefined;
    try own.open(&.{.{ "one.c", "" }});
    defer own.close();
    const arguments = &own.stage.files.current().model.help.arguments;
    try wait_for(&own, is_ready);
    try own.stage.write("pick");
    try own.stage.write("(");
    var turn: u32 = 0;
    while (turn < 30) : (turn += 1) try own.stage.run(&.{});
    try wait_for(&own, has_arguments);
    try std.testing.expectEqual(1, arguments.state().active);
    try std.testing.expectEqualStrings("pick(int which)", arguments.way(1));
    try std.testing.expectEqualStrings("int which", arguments.way(1)[arguments.now[0]..arguments.now[1]]);
    try own.stage.press("up");
    try std.testing.expectEqual(0, arguments.state().active);
    try own.stage.press("escape");
    try std.testing.expect(!has_arguments(&own));
}

test "a command by its name" {
    var stage: Stage = undefined;
    try stage.open("a.c", "int a[2] = {1, 2};\n");
    defer stage.close();
    try stage.press("ctrl+shift+p");
    try stage.write("upper");
    try stage.press("enter");
    // Nothing is selected, so it is the word.
    try expect_text(stage.model, "INT a[2] = {1, 2};\n");
    // From the files to the commands and back.
    try stage.press("ctrl+p");
    try stage.write(">fold ev");
    try stage.press("escape");
    try stage.write("x");
    try expect_text(stage.model, "xINT a[2] = {1, 2};\n");
}

test "each pair of brackets has the colour of how deep it is" {
    var stage: Stage = undefined;
    try stage.open("a.c", "int a = (1 + (2));\n");
    defer stage.close();
    for (0..4) |_| try stage.run(&.{});
    var found: [look.pair_colors.len]u32 = @splat(0);
    for (stage.app.shown()) |shape| {
        if (shape.kind != .letter or !stage.is_of_text(shape)) continue;
        for (look.pair_colors, &found) |color, *count| count.* += @intFromBool(std.meta.eql(color, shape.color));
    }
    try std.testing.expectEqual(2, found[0]);
    try std.testing.expect(found[1] >= 2);
}

test "the start of a function stays at the top" {
    const lines = try repeated("    a();\n", 200, "}\n");
    defer std.testing.allocator.free(lines);
    const text = try std.mem.concat(std.testing.allocator, u8, &.{ "void f(void) {\n", lines });
    defer std.testing.allocator.free(text);
    var stage: Stage = undefined;
    try stage.open("a.c", text);
    defer stage.close();
    try std.testing.expectEqual(0, stage.model.sticky_count);
    try stage.press("ctrl+g");
    try stage.write("120");
    try stage.press("enter");
    try stage.run(&.{});
    try std.testing.expectEqual(1, stage.model.sticky_count);
    // A click goes there.
    const at: gpuzi.testing.Point = .{ .x = code_zig.gutter + 40, .y = 11 };
    try stage.run(&.{ .{ .pointer_entered = at }, .{ .button_pressed = .left }, .{ .button_released = .left } });
    try std.testing.expectEqual(0, stage.model.selected()[0].cursor);
    try std.testing.expect(stage.has_caret());
}

test "what an input method composes is seen at the cursor, and is not in the text yet" {
    var stage: Stage = undefined;
    try stage.open("a.txt", "ab");
    defer stage.close();
    try stage.press("end");
    const before = stage.count(.letter);
    try stage.compose("xyz");
    try std.testing.expectEqual(before + 3, stage.count(.letter));
    try expect_text(stage.model, "ab");
}

test "what is typed at once after the keys of the box goes to the box" {
    var stage: Stage = undefined;
    try stage.open("a.txt", "one\ntwo\n");
    defer stage.close();
    // Everything comes between two frames.
    const key: gpuzi.testing.Key = @fromBackingInt(1);
    const stroke = gpuzi.testing.stroke("ctrl+g");
    var moments: [8]gpuzi.testing.Moment = undefined;
    const inputs = [_]gpuzi.testing.Input{
        .focus_gained,
        .{ .modifiers_changed = stroke.modifiers },
        .{ .key_pressed = .{ .key = key, .stroke = stroke } },
        .{ .key_released = key },
        .{ .modifiers_changed = .{} },
        .{ .key_pressed = .{ .key = key, .text = gpuzi.testing.KeyText.of("2").? } },
        .{ .key_released = key },
    };
    stage.time_ns += 1;
    for (&moments, 0..) |*moment, index| {
        moment.* = .{ .time_ns = stage.time_ns };
        if (index < inputs.len) moment.event = .{ .input = inputs[index] };
    }
    try stage.app.run(stage.ui.view(), &moments);
    try expect_text(stage.model, "one\ntwo\n");
    try stage.press("enter");
    try std.testing.expectEqual(4, stage.model.selected()[0].cursor);
}

test "the mouse over a name says what it is, and what is wrong with it" {
    var own: Project = undefined;
    try own.open(&.{.{ "one.c", "a bad b" }});
    defer own.close();
    const stage = &own.stage;
    const model = &stage.files.current().model;
    try wait_for(&own, has_problem);
    const at: gpuzi.testing.Point = .{
        .x = code_zig.gutter + 3.5 * model.letter,
        .y = stage.caret_top() + 11,
    };
    const before = stage.count(.letter);
    try stage.rest(at);
    try std.testing.expect(model.help.is_telling);
    // The words of the problem, over the text.
    try std.testing.expect(stage.count(.letter) > before + 5);
    try std.testing.expectEqual(2, model.help.words_place);
    try std.testing.expect(model.help.problem_told().len > 0);
    // It is not the place of the cursor, and it goes away with the mouse.
    try std.testing.expectEqual(0, model.selected()[0].cursor);
    try stage.rest(.{ .x = at.x + 40 * model.letter, .y = at.y });
    try std.testing.expect(!model.help.is_telling);
}

test "the help of a name is seen, in the second file too" {
    var own: Project = undefined;
    try own.open(&.{ .{ "one.c", "a bad b" }, .{ "two.c", "c dog d" } });
    defer own.close();
    const stage = &own.stage;
    try wait_for(&own, is_ready);
    try own.show("two.c");
    try wait_for(&own, is_ready);
    const model = &stage.files.current().model;
    stage.model = model;
    const before = stage.count(.letter);
    try stage.press("ctrl+k");
    try wait_for(&own, has_words);
    try stage.draw_again();
    try std.testing.expectEqual(before + "Itisafruitoraword".len, stage.count(.letter));
    // Other words go in the same box.
    const words = &model.help.words;
    words.shrinkRetainingCapacity("It is".len);
    try stage.draw_again();
    try std.testing.expectEqual(before + "Itis".len, stage.count(.letter));
    try stage.press("escape");
    try std.testing.expectEqual(before, stage.count(.letter));
}

test "the lines at the top follow the wheel" {
    const lines = try repeated("    a();\n", 200, "}\n");
    defer std.testing.allocator.free(lines);
    const text = try std.mem.concat(std.testing.allocator, u8, &.{ "void f(void) {\n", lines });
    defer std.testing.allocator.free(text);
    var stage: Stage = undefined;
    try stage.open("a.c", text);
    defer stage.close();
    const at: gpuzi.testing.Point = .{ .x = 300, .y = 200 };
    try stage.run(&.{ .{ .pointer_entered = at }, .{ .scrolled = .{ .x = 0, .y = 30 } } });
    try std.testing.expectEqual(1, stage.model.sticky_count);
    try stage.run(&.{ .{ .pointer_entered = at }, .{ .scrolled = .{ .x = 0, .y = -30 } } });
    try std.testing.expectEqual(0, stage.model.sticky_count);
}

test "what comes to the text while a box is on its way is for the box" {
    var stage: Stage = undefined;
    try stage.open("a.txt", "one\ntwo\nthree\n");
    defer stage.close();
    for ([_][]const u8{ "2", "3" }, [_]u64{ 4, 8 }) |line, place| {
        try stage.press("ctrl+g");
        {
            var page = stage.ui.lease(stage.page).?;
            defer page.release();
            const code = page.value.state.code;
            const timers = page.context.timers();
            _ = try timers.after(code.on_with(.write, gpuzi.Typed.of(line)), 1);
            _ = try timers.after(code.on_with(.act, .enter), 2);
        }
        try stage.run(&.{});
        try expect_text(stage.model, "one\ntwo\nthree\n");
        try std.testing.expectEqual(place, stage.model.selected()[0].cursor);
    }
    try stage.write("x");
    try expect_text(stage.model, "one\ntwo\nxthree\n");
}
