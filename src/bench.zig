//! How long Blinky works for each frame of the window: the same calls that the window does for
//! a key or for a scroll, without gpuzi, over a file of the repository that is repeated.
//!
//! atomis_bench FILE LINES
const std = @import("std");
const c = @import("blinky");
const look = @import("look.zig");
const model_zig = @import("model.zig");
const Model = model_zig.Model;

const rows = 60;
const keys = 4_000;

fn now_ns() u64 {
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.THREAD_CPUTIME_ID, &time) != 0) unreachable;
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

/// How many screens had some colours that were not the right ones yet. After each of them the window
/// colours for some milliseconds more, `Model.step_colours`, which is not counted here.
var late: u32 = 0;

/// What `Code.describe` asks for.
fn draw(model: *Model, first: u32) void {
    _ = model.count_rows();
    _ = model.step_folds();
    _ = model.step_brackets();
    _ = model.find.step();
    // The list of gpuzi describes some rows more than the ones that are seen.
    var next = first;
    const end = @min(first + rows + 8, model.rows_count());
    while (next < end) {
        const frame = model.frame(next, end) orelse return;
        if (frame.is_late != 0) late += 1;
        _ = model.guides_of(&frame);
        for (frame.rows[0..frame.rows_count]) |row| {
            if (row.row != next) continue;
            _ = model.letters_of(row) orelse return;
            _ = model.fold_at(row.line);
            next += 1;
        }
    }
    const sticky = model.sticky_frame(@as(u64, first) * look.now.row) orelse return;
    for (sticky.rows[0..sticky.rows_count]) |row| _ = model.sticky_letters_of(row);
}

fn report(name: []const u8, times: []u64) void {
    std.mem.sortUnstable(u64, times, {}, std.sort.asc(u64));
    const us = std.time.ns_per_us;
    std.debug.print("{s: <22} p50 {d: >5} us   p95 {d: >5} us   p99 {d: >5} us   worst {d: >6} us   late {d}\n", .{
        name, times[times.len / 2] / us, times[times.len * 95 / 100] / us, times[times.len * 99 / 100] / us, times[times.len - 1] / us, late,
    });
    late = 0;
}

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    if (arguments.len != 3) return error.WrongArguments;
    const wanted = try std.fmt.parseInt(usize, arguments[2], 10);
    const piece = try std.Io.Dir.cwd().readFileAlloc(init.io, arguments[1], init.gpa, .limited(1 << 28));
    defer init.gpa.free(piece);
    const lines = std.mem.countScalar(u8, piece, '\n');
    const times_of = (wanted + lines - 1) / lines;
    const text = try init.gpa.alloc(u8, piece.len * times_of);
    defer init.gpa.free(text);
    for (0..times_of) |index| @memcpy(text[index * piece.len ..][0..piece.len], piece);

    var model: Model = .{};
    // The window makes them once, for all of its files.
    const languages = try model_zig.create_languages();
    defer c.blk_languages_destroy(languages);
    model.languages = languages;
    defer model.close();
    const start = now_ns();
    try model.open(arguments[1], text);
    model.letter = 9;
    model.resize(1_200, rows, 9);
    draw(&model, 0);
    std.debug.print("{d} lines, opened and drawn in {d} us\n", .{ lines * times_of, (now_ns() - start) / 1000 });
    // What a window does while nobody touches it.
    while (!model.count_rows()) {}
    while (model.step_brackets()) {}
    while (model.step_folds()) {}

    var times: [keys]u64 = undefined;
    const middle: u64 = c.blk_text_end(c.blk_document_text(model.document)).byte / 2;
    _ = model.run(c.BLK_DO_MOVE_TO, .{ .place = middle });
    _ = model.run(c.BLK_DO_END, .{});
    const letters = "value = other(1, 2);\n";
    for (&times, 0..) |*time, index| {
        const from = now_ns();
        const at = index % letters.len;
        _ = model.run(c.BLK_DO_TYPE, .{ .flags = c.BLK_HOW_KEYBOARD, .text = letters[at..][0..1] });
        model.help.follow(&model);
        model.find.follow(true);
        draw(&model, model.cursor_row() -| rows / 2);
        time.* = now_ns() - from;
    }
    report("a letter", &times);
    for (&times, 0..) |*time, index| {
        const from = now_ns();
        draw(&model, @intCast((index * 3) % (model.rows_count() - rows)));
        time.* = now_ns() - from;
    }
    report("a turn of the wheel", &times);
    var prng: std.Random.DefaultPrng = .init(1);
    for (&times) |*time| {
        const row = prng.random().uintLessThan(u32, model.rows_count() - rows);
        const from = now_ns();
        draw(&model, row);
        time.* = now_ns() - from;
    }
    report("a jump", &times);
}
