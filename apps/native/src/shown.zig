//! What the window shows of the last news: the rows of the tree, the notes beside the lines, the
//! problems and the rows of the output. It is made again only when something changed, and lives until
//! the next time.
const std = @import("std");
const http = @import("http.zig");
const output_zig = @import("output.zig");
const overlay_zig = @import("overlay.zig");
const paths = @import("paths.zig");
const run_zig = @import("run.zig");
const wire = @import("wire.zig");
const Files = @import("files.zig").Files;
const Session = @import("session.zig").Session;
const Allocator = std.mem.Allocator;

/// A row of the output. The entries are places in the list of `Output`.
pub const Row = union(enum) {
    command,
    /// The first ones are not here any more.
    cut,
    entry: struct { at: u32, is_child: bool },
    fold: struct { number: u64, start: u32, end: u32, is_panic: bool, is_open: bool },
    /// Nothing was written yet.
    empty,
    /// What the run does now.
    stage,
};

/// A route with a path that can be sent.
pub const Route = struct { method: []const u8, path: []const u8, sample: []const u8, file: []const u8, line: u32 };

const Stamp = struct { news: u32, server_news: u32, file: u32, content: u32, turn: u32 };

pub const Shown = struct {
    arena: std.heap.ArenaAllocator,
    stamp: ?Stamp = null,
    /// It grows when somebody opens or closes something here.
    turn: u32 = 0,
    closed: paths.List = .{},
    /// Folders without files, which only this window knows.
    folders: paths.List = .{},
    is_tree_closed: bool = false,
    open_folds: std.ArrayList(u64) = .empty,

    overlay: overlay_zig.Overlay = .{},
    tree: []const paths.Row = &.{},
    problems: []const run_zig.Problem = &.{},
    rows: []const Row = &.{},
    failing: u32 = 0,
    /// The ones that ran and went well.
    good: u32 = 0,
    /// Of the code, for the view of HTTP. Nobody looks for them while it is not seen.
    routes: []const Route = &.{},
    has_routes: bool = false,

    pub fn init(gpa: Allocator) Shown {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(shown: *Shown) void {
        const gpa = shown.arena.child_allocator;
        shown.closed.deinit(gpa);
        shown.folders.deinit(gpa);
        shown.open_folds.deinit(gpa);
        shown.arena.deinit();
    }

    /// Another session has other files, and nothing of the one of before is of use.
    pub fn forget(shown: *Shown) void {
        const gpa = shown.arena.child_allocator;
        shown.closed.clear(gpa);
        shown.folders.clear(gpa);
        shown.open_folds.clearRetainingCapacity();
        shown.is_tree_closed = false;
        shown.turn += 1;
    }

    pub fn toggle_folder(shown: *Shown, path: []const u8) void {
        shown.closed.toggle(shown.arena.child_allocator, path) catch return;
        shown.turn += 1;
    }

    pub fn toggle_fold(shown: *Shown, number: u64) void {
        shown.turn += 1;
        for (shown.open_folds.items, 0..) |one, index| if (one == number) {
            _ = shown.open_folds.swapRemove(index);
            return;
        };
        shown.open_folds.append(shown.arena.child_allocator, number) catch {};
    }

    /// True if something is another thing.
    pub fn refresh(shown: *Shown, files: *const Files) !bool {
        const model = &files.current().model;
        const stamp: Stamp = .{
            .news = files.client.news,
            .server_news = files.news,
            .file = model.number,
            .content = model.document_info().content,
            .turn = shown.turn,
        };
        if (shown.stamp) |old| if (std.meta.eql(old, stamp)) return false;
        shown.stamp = null;
        shown.overlay = .{};
        shown.tree = &.{};
        shown.problems = &.{};
        shown.rows = &.{};
        shown.routes = &.{};
        _ = shown.arena.reset(.retain_capacity);
        const arena = shown.arena.allocator();
        const client = files.client;
        const session = &(client.session orelse return true);
        const run = &client.run;
        shown.failing = run.failing_count();
        shown.good = run.good_count();
        shown.problems = try files.problems(arena);
        // The paths of the session can go away before the next time.
        const all = try arena.alloc([]const u8, session.files.items.len);
        for (session.files.items, all) |*file, *path| path.* = try arena.dupe(u8, file.path);
        const fails = try run.fails(arena, session.entry);
        shown.tree = try paths.rows_of(arena, all, shown.folders.slice(), shown.closed.slice(), fails);
        shown.rows = try shown.rows_of(arena, files);
        if (shown.has_routes) shown.routes = try routes_of(arena, session);
        if (!files.is_empty()) {
            const one = files.current();
            const file = session.find(one.path) orelse return true;
            const choices = &client.preferences.now;
            shown.overlay = try overlay_zig.make(arena, &.{
                .run = run,
                .moves = &file.moves,
                .path = one.path,
                .entry = session.entry,
                .lines_count = @import("blinky").blk_text_end(@import("blinky").blk_document_text(model.document)).line + 1,
                .problems = shown.problems,
                .chosen = client.probes.slice(),
                .format = choices.format,
                .language = @import("language.zig").Language.of_path(one.path),
                .has_logs = choices.logs,
            });
        }
        shown.stamp = stamp;
        return true;
    }

    pub fn want_routes(shown: *Shown, is_seen: bool) void {
        if (shown.has_routes == is_seen) return;
        shown.has_routes = is_seen;
        shown.turn += 1;
    }

    fn routes_of(arena: Allocator, session: *const Session) ![]Route {
        const sources = try arena.alloc(http.Source, session.files.items.len);
        for (session.files.items, sources) |*file, *source| source.* = .{ .path = file.path, .source = file.source };
        const found = try http.routes_of(arena, sources);
        const routes = try arena.alloc(Route, found.len);
        for (found, routes) |*one, *route| route.* = .{
            .method = one.method,
            .path = one.path,
            .sample = try http.sample_of(arena, one.path),
            .file = one.file,
            .line = one.line,
        };
        return routes;
    }

    fn rows_of(shown: *const Shown, arena: Allocator, files: *const Files) ![]Row {
        const run = &files.client.run;
        var list: std.ArrayList(Row) = .empty;
        try list.append(arena, .command);
        if (run.output.dropped > 0) try list.append(arena, .cut);
        // The lines of a program that reads are not the trace of a loop.
        for (try run.output.rows(arena, files.client.input.items.len == 0)) |row| switch (row) {
            .line => |at| try list.append(arena, .{ .entry = .{ .at = at, .is_child = false } }),
            .fold => |fold| {
                const is_open = std.mem.findScalar(u64, shown.open_folds.items, fold.number) != null;
                try list.append(arena, .{ .fold = .{
                    .number = fold.number,
                    .start = fold.start,
                    .end = fold.end,
                    .is_panic = fold.is_panic,
                    .is_open = is_open,
                } });
                if (is_open) for (fold.start..fold.end) |at| {
                    try list.append(arena, .{ .entry = .{ .at = @intCast(at), .is_child = true } });
                };
            },
        };
        const is_active = run.state.is_active();
        if (run.output.entries.items.len == 0 and !is_active and run.state != .debouncing) try list.append(arena, .empty);
        if (is_active) try list.append(arena, .stage);
        return list.items;
    }
};
