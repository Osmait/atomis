//! The files at the left: the workspace, the folder of the sources, and a row for each file.
const std = @import("std");
const action_zig = @import("action.zig");
const gpuzi = @import("gpuzi");
const icons = @import("icons.zig");
const look = @import("look.zig");
const paths = @import("paths.zig");
const top = @import("top.zig");
const ui = @import("ui.zig");
const page_zig = @import("page.zig");
const Page = page_zig.Page;
const Context = gpuzi.Context(Page);

const row_key: u64 = 1 << 32;
const more_key: u64 = 2 << 32;
const add_key: u64 = 3 << 32;
const step = 14;
/// For what is over the tree and over none of its rows.
pub const no_row = std.math.maxInt(u32);
const shown_in = if (action_zig.is_mac) "Show in Finder" else "Show in folder";

pub fn describe(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const has_focus = builder.has_focus(page_zig.tree_key);
    // Where the files that somebody drags would go: a folder, or all of the tree.
    const drop: ?[]const u8 = if (page.state.over_drop) |at| page.folder_of(at) else null;
    const is_drop = if (drop) |folder| folder.len == 0 else false;
    try builder.open(.{
        .key = page_zig.tree_key,
        .fill = p.mantle,
        .border_width = if (has_focus or is_drop) 1 else 0,
        .border_color = if (is_drop) p.mauve else look.now.mauve_border,
        .style = .{ .width = .{ .points = look.scaled(236) }, .shrink = 0 },
        .keys = &.{ .takes_focus = page.state.dialog == .none, .on_key = context.on(.key_in_tree), .on_drop = context.on_with(.drop_files, no_row), .on_drop_over = context.on_hover(.over_drop, no_row) },
    });
    try top.add_side_line(page, context, builder);
    try add_workspace(page, context, builder);
    try builder.open(.{
        .key = page_zig.tree_key + 1,
        .scroll = &.{ .thumb = p.surface1 },
        .style = .{ .grow = 1, .basis = .{ .points = 0 }, .min_height = .{ .points = 0 }, .padding = ui.edges(10, 8), .gap = 2 },
    });
    try add_root(page, context, builder);
    const shown = page.data.shown;
    const draft = &page.data.draft;
    if (draft.kind == .file or draft.kind == .folder) if (draft.base.len == 0) try add_draft(page, builder, 0);
    if (!shown.is_tree_closed) for (shown.tree, 0..) |row, index| {
        if ((draft.kind == .rename or draft.kind == .rename_folder) and std.mem.eql(u8, draft.base, row.path)) {
            try add_draft(page, builder, row.depth);
            continue;
        }
        const is_drop_here = if (drop) |folder| row.is_folder and std.mem.eql(u8, row.path, folder) else false;
        const is_chosen = (has_focus and index == page.state.tree_at) or is_drop_here;
        if (row.is_folder) try add_folder(page, context, builder, row, @intCast(index), is_chosen) else try add_file(page, context, builder, row, @intCast(index), is_chosen);
        const is_here = row.is_folder and (draft.kind == .file or draft.kind == .folder) and std.mem.eql(u8, draft.base, row.path);
        if (is_here) try add_draft(page, builder, row.depth + 1);
    };
    builder.close();
    builder.close();
}

fn add_workspace(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const session = &page.data.files.client.session.?;
    const workspace = session.made.value.workspace;
    try builder.open(.{
        .key = page_zig.tree_key + 2,
        .hovered_fill = look.now.surface0_dim,
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .workspaces }),
        .style = ui.row(7, ui.edges(9, 10)),
        .keys = &.{ .on_hover = context.on_hover(.over, page_zig.tree_key + 2) },
    });
    const name = if (workspace) |own| own.name else "Scratch session";
    try builder.say(.{ .role = .button, .name = name, .description = "Switch workspace" });
    try icons.add(builder, if (workspace == null) .flask_conical else .folder_open, 14, if (workspace == null) p.dim else p.mauve);
    try ui.text_that_fills(builder, name, look.words_in(.bold, 13, if (workspace == null) p.subtext else p.text));
    try icons.add(builder, .chevrons_up_down, 13, p.dim);
    try ui.tip(page, builder, page_zig.tree_key + 2, "Switch workspace");
    builder.close();
    try builder.leaf(.{ .fill = p.base, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
}

fn add_root(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const is_closed = page.data.shown.is_tree_closed;
    try builder.open(.{ .style = ui.row(4, .{ .left = 2, .top = 2, .right = 4, .bottom = 2 }) });
    var style = ui.fills;
    style.min_height = .auto;
    style.direction = .row;
    style.align_items = .center;
    style.gap = 8;
    style.padding = ui.edges(3, 6);
    try builder.open(.{
        .key = page_zig.tree_key + 3,
        .pointer = .pointer,
        .radius = 6,
        .hovered_fill = look.now.surface0_dim,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .fold_tree }),
        .style = style,
    });
    try builder.say(.{ .role = .button, .name = if (is_closed) "Expand src" else "Collapse src" });
    try icons.add(builder, if (is_closed) .chevron_right else .chevron_down, 13, p.overlay);
    try icons.add_kind(builder, if (is_closed) .folder else .folder_open, 15, 1);
    try ui.text(builder, "src", look.words(13, p.text));
    builder.close();
    const is_open = page.state.menu == .tree;
    try ui.icon_button(page, context, builder, .{
        .key = page_zig.tree_key + 4,
        .icon = .ellipsis_vertical,
        .tip = "Tree actions",
        .is_open = is_open,
    }, context.on_with(.press, page_zig.Press{ .what = .menu, .at = @backingInt(page_zig.Menu.tree) }));
    builder.close();
}

fn add_folder(page: *const Page, context: *const Context, builder: *gpuzi.Builder, row: paths.Row, at: u32, is_chosen: bool) !void {
    const p = &look.now.p;
    _ = page;
    try open_row(context, builder, row, at, 10, .{ .is_active = false, .is_chosen = is_chosen });
    try ui.text(builder, if (row.is_closed) "▸" else "▾", look.words(10, p.mauve));
    try icons.add_kind(builder, if (row.is_closed) .folder else .folder_open, 15, 1);
    try ui.text_that_fills(builder, row.name(), look.words(13, p.subtext));
    if (row.fails > 0) try add_badge(builder, row.fails);
    try builder.leaf(.{
        .key = add_key + at,
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .add_in_folder, .at = at }),
        .paint = &.{ .hovered_color = p.mauve },
        .text = .{ .bytes = "＋", .style = look.words(11, p.dim) },
        .style = .{ .shrink = 0 },
    });
    try builder.say(.{ .role = .button, .name = "New file in this folder" });
    builder.close();
}

fn add_badge(builder: *gpuzi.Builder, fails: u32) !void {
    var room: [12]u8 = undefined;
    const text = std.fmt.bufPrint(&room, "{d}", .{fails}) catch unreachable;
    try ui.text(builder, text, look.words(11, look.now.p.red));
    var name: [40]u8 = undefined;
    try builder.say(.{ .role = .status, .name = std.fmt.bufPrint(&name, "{d} failed {s}", .{ fails, if (fails == 1) "test" else "tests" }) catch unreachable });
}

fn add_file(page: *const Page, context: *const Context, builder: *gpuzi.Builder, row: paths.Row, at: u32, is_chosen: bool) !void {
    const p = &look.now.p;
    const is_active = std.mem.eql(u8, page.data.files.current().path, row.path);
    try open_row(context, builder, row, at, 22, .{ .is_active = is_active, .is_chosen = is_chosen });
    try icons.add_kind(builder, .of(row.path), 15, 1);
    try ui.text_that_fills(builder, row.name(), look.words(13, if (is_active) p.text else p.subtext));
    if (row.fails > 0) try add_badge(builder, row.fails) else if (is_active) try ui.text(builder, "✓", look.words(11, p.green));
    // It is seen with the pointer over the row.
    try builder.open(.{
        .key = more_key + at,
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .file_menu, .at = at }),
        .style = .{ .shrink = 0 },
    });
    try builder.say(.{ .role = .button, .name = "File actions" });
    try icons.add(builder, .ellipsis_vertical, 14, if (is_active or is_chosen) p.overlay else p.surface1);
    builder.close();
    builder.close();
}

fn open_row(context: *const Context, builder: *gpuzi.Builder, row: paths.Row, at: u32, left: f32, state: struct { is_active: bool, is_chosen: bool }) !void {
    const p = &look.now.p;
    var style = ui.row(8, .{ .left = left + step * @as(f32, @floatFromInt(row.depth)), .top = 5, .right = 10, .bottom = 5 });
    style.shrink = 0;
    try builder.open(.{
        .key = row_key + at,
        .radius = 8,
        .fill = if (state.is_active) p.surface0 else if (state.is_chosen) look.now.surface0_dim else .transparent,
        .hovered_fill = if (state.is_active) p.surface0 else look.now.surface0_dim,
        .border_width = if (state.is_active or state.is_chosen) 1 else 0,
        .border_color = if (state.is_chosen) p.mauve else p.surface1,
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .tree_row, .at = at }),
        .style = style,
        .keys = &.{ .on_other_press = context.on(.press_other_in_tree), .on_hover = context.on_hover(.over_tree, at), .on_drop = context.on_with(.drop_files, at), .on_drop_over = context.on_hover(.over_drop, at) },
    });
    try builder.say(.{ .role = .tree_item, .name = row.path, .states = .{ .is_chosen = state.is_active } });
}

/// The box to write the name of a new file, or another one for a file.
fn add_draft(page: *const Page, builder: *gpuzi.Builder, depth: u32) !void {
    const draft = &page.data.draft;
    try builder.open(.{
        .key = page_zig.tree_key + 5,
        .radius = 8,
        .fill = look.now.p.base,
        .border_width = 1,
        .border_color = if (draft.is_wrong) look.now.p.red else look.now.mauve_border,
        .style = ui.row(8, .{ .left = 10 + step * @as(f32, @floatFromInt(depth)), .top = 2, .right = 6, .bottom = 2 }),
    });
    try icons.add_kind(builder, if (draft.kind == .folder or draft.kind == .rename_folder) .folder else .file, 15, 1);
    var style = ui.fills;
    style.min_height = .auto;
    try builder.leaf(.{ .style = style, .view = page.state.fields.draft.view() });
    builder.close();
}

/// The files of a scratch session are in a folder that goes away with it.
fn has_place(page: *const Page) bool {
    return page.data.files.client.session.?.made.value.workspace != null;
}

/// The menu of the folder of the sources, under its button.
pub fn add_menu(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const Action = page_zig.What;
    const files = page.data.files;
    const is_entry = std.mem.eql(u8, files.current().path, files.entry()) or files.is_empty();
    try ui.open_menu(builder, .{ .left = .{ .points = look.scaled(18) }, .top = .{ .points = look.scaled(72) } }, context.on_with(.press, page_zig.Press{ .what = .close_menu }));
    const items = [_]?struct { icons.Icon, []const u8, Action, bool }{
        .{ .file_plus, "New file", .new_file, false },
        .{ .folder_plus, "New folder", .new_folder, false },
        null,
        .{ .pencil, "Rename file", .rename_active, is_entry },
        .{ .trash_2, "Delete file", .delete_active, is_entry },
        null,
        .{ .folder_plus, "Switch workspace…", .workspaces, false },
        .{ .flask_conical, "Load demo workspace", .load_demo, false },
        .{ .play, "Open a demo…", .demos, false },
        .{ .eraser, "Clear workspace", .clear_workspace, false },
        .{ .folder_open, shown_in, .show_workspace, !has_place(page) },
        null,
        .{ .panel_left_close, "Hide tree", .toggle_tree, false },
    };
    for (items, 0..) |item, index| {
        const one = item orelse {
            try ui.line_across(builder);
            continue;
        };
        try ui.menu_item(builder, page_zig.menu_key + index, .{
            .icon = one[0],
            .label = one[1],
            .note = switch (one[2]) {
                .toggle_tree => action_zig.shown("Ctrl+B"),
                .new_file => action_zig.shown("Ctrl+N"),
                .workspaces => action_zig.shown("Ctrl+O"),
                else => "",
            },
            .on_click = if (one[3]) null else context.on_with(.press, page_zig.Press{ .what = one[2] }),
        });
    }
    builder.close();
}

/// The menu of a file or of a folder, where it was asked for.
pub fn add_file_menu(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const target = page.data.target;
    const is_folder = page.state.is_target_folder;
    // A file, or a folder with the one where the run starts.
    const is_entry = paths.is_of(page.data.files.entry(), target);
    try ui.open_menu(builder, .{
        .left = .{ .points = page.state.menu_x },
        .top = .{ .points = page.state.menu_y },
    }, context.on_with(.press, page_zig.Press{ .what = .close_menu }));
    var key: u64 = page_zig.menu_key;
    if (target.len > 0) {
        const items = [_]struct { ?icons.Icon, []const u8, page_zig.What, bool }{
            .{ .code, "Open", .open_target, false },
            .{ .pencil, "Rename", .rename_target, is_entry },
            .{ .trash_2, "Delete", .delete_target, is_entry },
            // A folder without files is only in this window.
            .{ .folder_open, shown_in, .show_target, !has_place(page) or page.count_in(target) == 0 },
        };
        for (items[@intFromBool(is_folder)..]) |one| {
            try ui.menu_item(builder, key, .{
                .icon = one[0],
                .label = one[1],
                .is_wrong = one[2] == .delete_target,
                .on_click = if (one[3]) null else context.on_with(.press, page_zig.Press{ .what = one[2] }),
            });
            key += 1;
        }
        if (is_entry) try builder.leaf(.{
            .style = .{ .padding = ui.edges(4, 8) },
            .text = .{ .bytes = "The run starts here, so it stays put.", .style = look.wrapped(look.words(11, p.dim)) },
        });
        try ui.line_across(builder);
    }
    for ([_]struct { icons.Icon, []const u8, page_zig.What }{
        .{ .file_plus, "New file", .new_file_at_target },
        .{ .folder_plus, "New folder", .new_folder_at_target },
    }) |one| {
        try ui.menu_item(builder, key, .{ .icon = one[0], .label = one[1], .on_click = context.on_with(.press, page_zig.Press{ .what = one[2] }) });
        key += 1;
    }
    builder.close();
}
