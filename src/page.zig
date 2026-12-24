//! The window: the files at the left, the text with its tabs, the panel of the run, and the line of the
//! state below. The parts are drawn by other files, and here is what each press and each key does.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const action_zig = @import("action.zig");
const bars = @import("bars.zig");
const find_zig = @import("find.zig");
const look = @import("look.zig");
const panel = @import("panel.zig");
const paths = @import("paths.zig");
const quick_zig = @import("quick.zig");
const tree = @import("tree.zig");
const ui_zig = @import("ui.zig");
const vim_zig = @import("vim.zig");
const wire = @import("wire.zig");
const Action = action_zig.Action;
const Order = action_zig.Order;
const Code = @import("code.zig").Code;
const Files = @import("files.zig").Files;
const Fonts = @import("fonts.zig").Fonts;
const Language = @import("language.zig").Language;
const Model = @import("model.zig").Model;
const Popup = @import("popup.zig").Popup;
const Quick = quick_zig.Quick;
const Shown = @import("shown.zig").Shown;

pub const page_key: u64 = 1;
pub const tree_key: u64 = 16;
pub const panel_key: u64 = 32;
pub const menu_key: u64 = 64;

/// Below this the panel is under the text, and below the other one there is no tree.
const narrow_width = 1040;
const tight_width = 780;
const status_ms = 6_000;
const tip_ns = 500 * std.time.ns_per_ms;

pub const Menu = enum(u8) { none, tree, file, panel };

pub const What = enum(u8) {
    close_menu,
    menu,
    tab,
    close_tab,
    palette,
    auto,
    settings,
    run,
    stop,
    zen,
    toggle_tree,
    toggle_panel,
    workspaces,
    demos,
    load_demo,
    clear_workspace,
    keep_mine,
    fold_tree,
    tree_row,
    add_in_folder,
    file_menu,
    new_file,
    new_folder,
    rename_active,
    delete_active,
    open_target,
    rename_target,
    delete_target,
    new_file_at_target,
    new_folder_at_target,
    dock_right,
    dock_bottom,
    maximize,
    tests,
    view,
    clear_output,
    entry,
    fold,
    problem,
    confirm,
    refuse,
    retry,
};

/// What a click does, and on which thing of its list.
pub const Press = packed struct(u64) { what: What, at: u32 = 0, more: u24 = 0 };

pub const Fields = struct {
    find: gpuzi.Entity(gpuzi.TextField),
    replace: gpuzi.Entity(gpuzi.TextField),
    quick: gpuzi.Entity(gpuzi.TextField),
    draft: gpuzi.Entity(gpuzi.TextField),
};
pub const fields_count = @typeInfo(Fields).@"struct".field_names.len;

/// A name that somebody writes in the tree. `base` is the folder where it goes, or the file that gets
/// another name.
pub const Draft = struct {
    kind: enum { none, file, folder, rename } = .none,
    base: []u8 = &.{},
    is_wrong: bool = false,
};

/// Something that is asked before it is done.
pub const Question = enum { none, delete_file, clear_workspace, load_demo };

fn options_of(name: []const u8, placeholder: []const u8, bytes_max: u32, has_box: bool) gpuzi.TextField.Options {
    const p = &look.now.p;
    return .{
        .bytes_max = bytes_max,
        .name = name,
        .placeholder = placeholder,
        .text = look.words(13, p.text),
        .placeholder_color = p.dim,
        .caret_color = p.mauve,
        .selection_color = p.surface1,
        .border_focused = if (has_box) p.mauve else null,
        .box = if (has_box) .{
            .style = .{ .padding = ui_zig.edges(5, 8) },
            .fill = p.mantle,
            .radius = 6,
            .border_width = 1,
            .border_color = p.surface0,
        } else .{ .style = .{ .padding = ui_zig.edges(3, 2) } },
    };
}

fn create_field(gpa: std.mem.Allocator, ui: *gpuzi.Ui, options: gpuzi.TextField.Options) !gpuzi.Entity(gpuzi.TextField) {
    var field: gpuzi.TextField = try .init(gpa, options);
    errdefer field.deinit();
    return ui.create(gpuzi.TextField, field);
}

/// Makes the window. The files, what is shown of them and the fonts are of who calls, and live longer.
pub fn show(gpa: std.mem.Allocator, ui: *gpuzi.Ui, files: *Files, shown: *Shown, fonts: *const Fonts) !gpuzi.Entity(Page) {
    const model = &files.current().model;
    const popup = try ui.create(Popup, .{ .data = .{ .model = model } });
    const code = try ui.create(Code, .{
        .state = .{ .popup = popup },
        .data = .{ .model = model, .overlay = &shown.overlay },
    });
    const fields: Fields = .{
        .find = try create_field(gpa, ui, options_of("Find", "Find", find_zig.bytes_max, true)),
        .replace = try create_field(gpa, ui, options_of("Replace", "Replace", find_zig.bytes_max, true)),
        .quick = try create_field(gpa, ui, options_of("Go to or run", "search or create a file… (> for commands)", quick_zig.bytes_max, false)),
        .draft = try create_field(gpa, ui, options_of("File name", "name.ext", 240, false)),
    };
    const page = try ui.create(Page, .{
        .state = .{ .code = code, .fields = fields },
        .data = .{ .files = files, .shown = shown, .fonts = fonts },
    });
    // They are made before the page, so each one hears of it here.
    {
        var lease = ui.lease(popup).?;
        defer lease.release();
        lease.value.state.on_choose = code.on(.choose);
    }
    {
        var lease = ui.lease(code).?;
        defer lease.release();
        const state = &lease.value.state;
        state.on_change = page.on(.follow);
        state.on_escape = page.on(.close_find);
        state.on_press = page.on(.leave_quick);
        state.on_glyph = page.on(.press_glyph);
        if (files.vim) |*vim| lease.value.data.vim = vim;
    }
    try hear_field(ui, fields.find, page.on(.written), page.on(.submit));
    try hear_field(ui, fields.replace, page.on(.written), page.on(.submit_replace));
    try hear_field(ui, fields.quick, page.on(.write_quick), page.on(.submit_quick));
    try hear_field(ui, fields.draft, page.on(.write_draft), page.on(.submit_draft));
    ui.show(page);
    ui.ask_focus(code, Code.key_of(model));
    var lease = ui.lease(page).?;
    defer lease.release();
    lease.value.state.timer = lease.context.timers().after(lease.context.on(.tick), 1) catch .none;
    return page;
}

fn hear_field(ui: *gpuzi.Ui, field: gpuzi.Entity(gpuzi.TextField), on_change: gpuzi.Handler, on_submit: gpuzi.Handler) !void {
    var lease = ui.lease(field).?;
    defer lease.release();
    lease.value.state.on_change = on_change;
    lease.value.state.on_submit = on_submit;
}

pub const Page = struct {
    pub const Context = gpuzi.Context(Page);

    state: State,
    data: Data,

    pub const State = struct {
        code: gpuzi.Entity(Code),
        fields: Fields,
        has_replace: bool = false,
        view: panel.View = .output,
        has_tests: bool = false,
        menu: Menu = .none,
        menu_x: f32 = 0,
        menu_y: f32 = 0,
        is_target_folder: bool = false,
        question: Question = .none,
        /// The row of the tree that the keys choose.
        tree_at: u32 = 0,
        over_tree: ?u32 = null,
        over_entry: ?u32 = null,
        /// The entry whose place stays marked in the text.
        pinned_entry: ?u32 = null,
        has_leader: bool = false,
        /// What the pointer rests over.
        tip: u32 = 0,
        is_tip_shown: bool = false,
        tip_turn: u32 = 0,
        timer: gpuzi.Timer = .none,
        preview: ?u8 = null,
    };

    pub const Data = struct {
        files: *Files,
        shown: *Shown,
        fonts: *const Fonts,
        quick: Quick = .{},
        draft: Draft = .{},
        /// The file or the folder that a menu or a question is about.
        target: []u8 = &.{},
        /// The window was asked to close, which nobody can stop. A macro may go on until the next frame.
        is_leaving: bool = false,
    };

    pub fn deinit(page: *Page) void {
        const gpa = page.data.files.gpa;
        page.data.quick.close();
        gpa.free(page.data.target);
        gpa.free(page.data.draft.base);
        // The files belong to `main`.
    }

    fn model_of(page: *const Page) *Model {
        return &page.data.files.current().model;
    }

    pub fn is_narrow(_: *const Page, context: *const Context) bool {
        const size = context.size_of(page_key) orelse return false;
        return size[0] <= narrow_width;
    }

    pub fn is_tight(_: *const Page, context: *const Context) bool {
        const size = context.size_of(page_key) orelse return false;
        return size[0] <= tight_width;
    }

    pub fn is_tree_seen(page: *const Page, context: *const Context) bool {
        const layout = &page.data.files.client.local.layout;
        return layout.treeOpen and !layout.zen and !page.is_tight(context);
    }

    /// Why the file on the screen cannot run, or null.
    pub fn cannot_run(page: *const Page) ?[]const u8 {
        const client = page.data.files.client;
        const session = &(client.session orelse return "there is no session");
        return session.made.value.degraded_by(@tagName(client.active_language orelse client.language()));
    }

    // After anything ------------------------------------------------------------------------------

    /// Everything ends here: what is written goes to the session, what is shown is made again, and a
    /// timer waits for what comes next.
    fn settle(page: *Page, context: *Context) void {
        const files = page.data.files;
        const client = files.client;
        files.send(false);
        client.tick() catch |failure| client.say_status("Something could not be sent: {t}", .{failure});
        page.use_look();
        page.use_vim(context);
        _ = page.data.shown.refresh(files) catch |failure| client.say_status("There is no memory to show the run: {t}", .{failure});
        page.state.tree_at = @min(page.state.tree_at, page.data.shown.tree.len -| 1);
        if (client.run.opens_tests) {
            client.run.opens_tests = false;
            page.state.has_tests = true;
        }
        const time = client.now();
        var wait = client.wait_ms();
        if (files.send_ms) |at| wait = @min(wait orelse std.math.maxInt(u64), at -| time);
        // The words of the state go away.
        if (client.status.len > 0 and time -| client.status_ms < status_ms) {
            wait = @min(wait orelse std.math.maxInt(u64), client.status_ms + status_ms - time);
        }
        _ = context.timers().cancel(page.state.timer);
        page.state.timer = .none;
        if (wait) |ms| {
            page.state.timer = context.timers().after(context.on(.tick), (ms + 1) * std.time.ns_per_ms) catch .none;
        }
        context.notify();
    }

    pub fn tick(page: *Page, context: *Context) void {
        page.state.timer = .none;
        page.settle(context);
    }

    fn use_look(page: *const Page) void {
        const client = page.data.files.client;
        const appearance = &client.preferences.now.appearance;
        const palette = if (page.state.preview) |at| &look.palettes[at] else look.palette_of(appearance.theme.slice());
        look.use(palette, appearance.size, page.data.fonts.place_of(appearance.font.slice()), client.local.layout.zen);
    }

    /// The threads say that there is something.
    pub fn wake_up(page: *Page, context: *Context, news: gpuzi.ChannelNews) void {
        if (news == .closed) return;
        page.hear(context);
    }

    pub fn hear(page: *Page, context: *Context) void {
        const files = page.data.files;
        const before = page.model_of().selected()[0];
        const sessions = files.sessions;
        files.client.hear_all(files);
        const number = page.let_go(context);
        files.follow() catch |failure| files.client.say_status("Cannot open the files: {t}", .{failure});
        if (files.sessions != sessions) {
            page.data.shown.forget();
            page.state.pinned_entry = null;
        }
        page.take_back(context, number, before);
        const went = files.follow_elsewhere() catch |failure| blk: {
            switch (failure) {
                error.OutOfTheSession => files.client.say_status("It is defined out of the workspace", .{}),
                else => files.client.say_status("Cannot open where it is defined: {t}", .{failure}),
            }
            break :blk false;
        };
        if (went) page.show_file(context);
        page.hear_work(context);
        page.settle(context);
    }

    /// The text looks at nothing while the files change, because some of them may go away.
    fn let_go(page: *Page, context: *Context) u32 {
        const number = page.model_of().number;
        var code = context.lease(page.state.code) orelse return number;
        defer code.release();
        code.value.rest_on(&page.data.files.blank.model, &code.context);
        return number;
    }

    fn take_back(page: *Page, context: *Context, number: u32, before: c.blk_selection) void {
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        const model = page.model_of();
        const is_same = model.number == number;
        code.value.show(model, &code.context, is_same);
        if (is_same) return code.value.heard(before, &code.context);
        code.context.ask_focus(Code.key_of(model));
    }

    // Orders --------------------------------------------------------------------------------------

    pub fn act(page: *Page, context: *Context, order: Order) void {
        defer page.settle(context);
        // Without a session there is only the button to try again.
        if (page.data.files.client.session == null) return;
        if (page.act_in_vim(context, order)) return;
        switch (order) {
            .run => page.run(),
            .zen => page.flip_layout("zen"),
            .tree => page.flip_layout("treeOpen"),
            .terminal => page.flip_layout("termOpen"),
            .palette => if (page.data.quick.is_open) page.close_quick(context) else page.open_quick(context, .files),
            .tests => page.show_tests(!page.state.has_tests),
            .settings, .demos, .workspaces => page.say("Not here yet", .{}),
            .new_file => page.start_draft(context, .file, ""),
            .format_dec, .format_hex, .format_bin, .format_oct, .format_chr => {
                page.data.files.client.preferences.now.format = switch (order) {
                    .format_dec => .dec,
                    .format_hex => .hex,
                    .format_bin => .bin,
                    .format_oct => .oct,
                    else => .chr,
                };
                page.data.files.client.choose(.format);
            },
            .find, .replace => page.open_find(context, order == .replace),
            .find_next => page.go(context, c.BLK_FINDING_NEXT),
            .find_previous => page.go(context, c.BLK_FINDING_PREVIOUS),
            .replace_all => page.go(context, c.BLK_FINDING_REPLACE_ALL),
            .find_case => page.flip(context, c.BLK_FINDING_MATCHING_CASE),
            .find_word => page.flip(context, c.BLK_FINDING_WHOLE_WORD),
            .find_regex => page.flip(context, c.BLK_FINDING_REGEX),
            .find_scope => {
                page.model_of().find.scope();
                page.found(context);
            },
            .quick_line => page.open_quick(context, .line),
            .quick_command => page.open_quick(context, .commands),
            .quick_symbol => page.open_quick(context, .symbols),
            .project_symbol => page.open_quick(context, .project_symbols),
            .problems => page.open_quick(context, .problems),
            .references => page.open_quick(context, .references),
            .fixes => page.open_quick(context, .fixes),
            .rename => page.open_quick(context, .name),
            .format => page.format(context),
            .next_file, .previous_file => {
                page.data.files.step(order == .next_file);
                page.show_file(context);
            },
            .close_file => page.close_tab(context, page.data.files.at),
            .close_others => page.close_others(context),
            .go_back => if (page.data.files.go_back()) page.show_file(context),
            .vim => page.flip_vim(context),
        }
    }

    fn run(page: *Page) void {
        if (page.cannot_run()) |why| return page.say("Run is disabled: {s}", .{why});
        page.data.files.send(true);
        page.data.files.client.ask_run(true);
    }

    fn flip_layout(page: *Page, comptime name: []const u8) void {
        const client = page.data.files.client;
        const layout = &client.local.layout;
        // In the zen mode the first key only leaves it.
        if (!std.mem.eql(u8, name, "zen") and layout.zen) {
            layout.zen = false;
            @field(layout, name) = true;
        } else @field(layout, name) = !@field(layout, name);
        client.save_local();
    }

    fn show_tests(page: *Page, is_on: bool) void {
        const client = page.data.files.client;
        page.state.has_tests = is_on;
        if (!is_on) return;
        page.state.view = .output;
        if (client.local.layout.termOpen and !client.local.layout.zen) return;
        client.local.layout.termOpen = true;
        client.local.layout.zen = false;
        client.save_local();
    }

    fn format(page: *Page, context: *Context) void {
        _ = context;
        if (page.data.files.work.ask_format(page.model_of())) return;
        page.say("No language server formats this", .{});
    }

    pub fn press(page: *Page, context: *Context, what: Press) void {
        defer page.settle(context);
        const files = page.data.files;
        const client = files.client;
        const menu = page.state.menu;
        page.state.menu = .none;
        page.state.is_tip_shown = false;
        if (what.what == .retry) {
            client.retry_now();
            return;
        }
        if (client.session == null) return;
        const layout = &client.local.layout;
        switch (what.what) {
            .close_menu => {},
            .menu => {
                const asked: Menu = @fromBackingInt(@as(u8, @intCast(what.at)));
                page.state.menu = if (menu == asked) .none else asked;
            },
            .tab => if (what.at < files.list.items.len) page.open_file(context, files.list.items[what.at].path),
            .close_tab => page.close_tab(context, what.at),
            .palette => page.open_quick(context, .files),
            .auto => {
                client.preferences.now.settings.autoRun = !client.preferences.now.settings.autoRun;
                client.choose(.settings);
            },
            .settings, .workspaces, .demos => page.say("Not here yet", .{}),
            .run => page.run(),
            .stop => client.stop_run(),
            .zen => page.flip_layout("zen"),
            .toggle_tree => page.flip_layout("treeOpen"),
            .toggle_panel => page.flip_layout("termOpen"),
            .load_demo => page.state.question = .load_demo,
            .clear_workspace => page.state.question = .clear_workspace,
            .keep_mine => client.session.?.keep_mine() catch {},
            .fold_tree => {
                page.data.shown.is_tree_closed = !page.data.shown.is_tree_closed;
            },
            .tree_row => {
                const row = page.row_of(what.at) orelse return;
                page.state.tree_at = what.at;
                if (row.is_folder) page.data.shown.toggle_folder(row.path) else page.open_file(context, row.path);
            },
            .add_in_folder => {
                const row = page.row_of(what.at) orelse return;
                page.start_draft(context, .file, row.path);
            },
            .file_menu => {
                const row = page.row_of(what.at) orelse return;
                page.open_file_menu(row, look.scaled(120), page.top_of_row(what.at) + 26);
            },
            .new_file => page.start_draft(context, .file, ""),
            .new_folder => page.start_draft(context, .folder, ""),
            .rename_active => page.start_draft(context, .rename, files.current().path),
            .delete_active => {
                page.set_target(files.current().path);
                page.state.question = .delete_file;
            },
            .open_target => page.open_file(context, page.data.target),
            .rename_target => page.start_draft(context, .rename, page.data.target),
            .delete_target => page.state.question = .delete_file,
            .new_file_at_target, .new_folder_at_target => {
                const base = if (page.state.is_target_folder) page.data.target else std.fs.path.dirname(page.data.target) orelse "";
                page.start_draft(context, if (what.what == .new_file_at_target) .file else .folder, base);
            },
            .dock_right, .dock_bottom => {
                layout.dock = if (what.what == .dock_right) .right else .bottom;
                layout.termMax = false;
                client.save_local();
            },
            .maximize => {
                layout.termMax = !layout.termMax;
                client.save_local();
            },
            .tests => page.show_tests(!page.state.has_tests),
            .view => page.state.view = @fromBackingInt(@as(u8, @intCast(what.at))),
            .clear_output => {
                client.run.output.clear();
                client.news += 1;
                page.state.pinned_entry = null;
            },
            .entry => page.press_entry(context, what.at),
            .fold => {
                if (what.at >= page.data.shown.rows.len) return;
                const row = page.data.shown.rows[what.at];
                if (row == .fold) page.data.shown.toggle_fold(row.fold.number);
            },
            .problem => {
                if (what.at >= page.data.shown.problems.len) return;
                const own = page.data.shown.problems[what.at].own;
                const path = page.keep_text(wire.path_of(own.path, files.entry())) orelse return;
                page.go_to_line(context, path, own.line, own.column);
            },
            .confirm => page.answer_question(context),
            .refuse => page.state.question = .none,
            .retry => {},
        }
    }

    pub fn press_glyph(page: *Page, context: *Context, line: u32) void {
        const noted = page.data.shown.overlay.at(line) orelse return;
        if (noted.probe.len == 0) return;
        page.data.files.client.toggle_probe(noted.probe) catch {};
        page.settle(context);
    }

    /// The text of something that is about to go away.
    fn keep_text(page: *Page, text: []const u8) ?[]const u8 {
        page.set_target(text);
        return page.data.target;
    }

    fn set_target(page: *Page, path: []const u8) void {
        const gpa = page.data.files.gpa;
        const own = gpa.dupe(u8, path) catch return;
        gpa.free(page.data.target);
        page.data.target = own;
        page.state.is_target_folder = false;
    }

    // Tips and what is under the pointer ----------------------------------------------------------

    pub fn over(page: *Page, context: *Context, hovered: gpuzi.Hovered) void {
        page.state.tip_turn +%= 1;
        if (hovered.is_over) {
            page.state.tip = hovered.tag;
            _ = context.timers().after(context.on_with(.show_tip, page.state.tip_turn), tip_ns) catch {};
        } else if (page.state.tip == hovered.tag) page.state.is_tip_shown = false;
        if (!hovered.is_over) context.notify();
    }

    pub fn show_tip(page: *Page, context: *Context, turn: u32) void {
        if (turn != page.state.tip_turn) return;
        page.state.is_tip_shown = true;
        context.notify();
    }

    pub fn over_tree(page: *Page, _: *Context, hovered: gpuzi.Hovered) void {
        if (hovered.is_over) page.state.over_tree = hovered.tag else if (page.state.over_tree == hovered.tag) page.state.over_tree = null;
    }

    pub fn over_entry(page: *Page, context: *Context, hovered: gpuzi.Hovered) void {
        if (hovered.is_over) page.state.over_entry = hovered.tag else if (page.state.over_entry == hovered.tag) page.state.over_entry = null;
        page.mark_entry(context, page.state.over_entry orelse page.state.pinned_entry);
        context.notify();
    }

    // The output ----------------------------------------------------------------------------------

    /// Marks in the text the line that wrote an entry, and its loop.
    fn mark_entry(page: *Page, context: *Context, at: ?u32) void {
        var lines: [2]u32 = .{ 0, 0 };
        const files = page.data.files;
        const entries = files.client.run.output.entries.items;
        if (at) |index| if (index < entries.len) if (entries[index].place) |*place| {
            if (std.mem.eql(u8, wire.path_of(place.path, files.entry()), files.current().path)) {
                lines[0] = page.line_now(files.current().path, place.line) orelse 0;
                if (place.loop) |*loop| lines[1] = page.line_now(files.current().path, loop.line) orelse 0;
            }
        };
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        code.value.mark_lines(lines, &code.context);
    }

    /// Where a line of the text that ran is now.
    fn line_now(page: *const Page, path: []const u8, line: u32) ?u32 {
        const client = page.data.files.client;
        const file = client.session.?.find(path) orelse return null;
        return file.moves.now_of(client.run.version, line);
    }

    fn press_entry(page: *Page, context: *Context, at: u32) void {
        const files = page.data.files;
        const entries = files.client.run.output.entries.items;
        if (at >= entries.len) return;
        const place = entries[at].place orelse return;
        page.state.pinned_entry = at;
        const path = page.keep_text(wire.path_of(place.path, files.entry())) orelse return;
        page.go_to_line(context, path, page.line_now(path, place.line) orelse place.line, place.column);
        page.mark_entry(context, at);
    }

    /// The line and the column go from 1, as the server says them.
    fn go_to_line(page: *Page, context: *Context, path: []const u8, line: u32, column: u32) void {
        const files = page.data.files;
        files.leave_mark();
        files.open(path) catch return page.say("{s} is not in the workspace", .{path});
        files.go_to_position(line -| 1, column -| 1, c.BLK_ENCODING_UTF16);
        if (files.client.local.layout.termMax) {
            files.client.local.layout.termMax = false;
            files.client.save_local();
        }
        page.show_file(context);
    }

    // The tree ------------------------------------------------------------------------------------

    fn row_of(page: *const Page, at: u32) ?paths.Row {
        const rows = page.data.shown.tree;
        return if (at < rows.len) rows[at] else null;
    }

    fn top_of_row(_: *const Page, at: u32) f32 {
        const high = look.scaled(17) + 12;
        return look.scaled(74) + @as(f32, @floatFromInt(at)) * high;
    }

    fn open_file_menu(page: *Page, row: paths.Row, x: f32, y: f32) void {
        page.set_target(row.path);
        page.state.is_target_folder = row.is_folder;
        page.state.menu = .file;
        page.state.menu_x = x;
        page.state.menu_y = y;
    }

    pub fn press_other_in_tree(page: *Page, context: *Context, pressed: gpuzi.Pressed) void {
        const at = page.state.over_tree orelse return;
        const row = page.row_of(at) orelse return;
        page.open_file_menu(row, pressed.x_points() + 8, page.top_of_row(at) + pressed.y_points());
        context.notify();
    }

    fn open_file(page: *Page, context: *Context, path: []const u8) void {
        const files = page.data.files;
        files.send(true);
        files.open(path) catch |failure| return page.say("Cannot open it: {t}", .{failure});
        page.state.pinned_entry = null;
        page.show_file(context);
        page.mark_entry(context, null);
    }

    fn start_draft(page: *Page, context: *Context, kind: @FieldType(Draft, "kind"), base: []const u8) void {
        const files = page.data.files;
        if (kind == .rename and std.mem.eql(u8, base, files.entry())) return page.say("The run starts in {s}, so it keeps its name", .{base});
        const own = files.gpa.dupe(u8, base) catch return;
        files.gpa.free(page.data.draft.base);
        page.data.draft = .{ .kind = kind, .base = own };
        page.data.shown.is_tree_closed = false;
        const layout = &files.client.local.layout;
        if (!layout.treeOpen or layout.zen) {
            layout.treeOpen = true;
            layout.zen = false;
            files.client.save_local();
        }
        if (page.data.shown.closed.has(own)) page.data.shown.toggle_folder(own);
        var field = context.lease(page.state.fields.draft) orelse return;
        defer field.release();
        field.value.set_text(&field.context, if (kind == .rename) own else "") catch {};
        field.value.data.options.placeholder = if (kind == .folder) "folder" else "name.ext";
        field.context.ask_focus(gpuzi.TextField.key);
        field.context.notify();
    }

    pub fn write_draft(page: *Page, context: *Context) void {
        page.data.draft.is_wrong = false;
        context.notify();
    }

    pub fn submit_draft(page: *Page, context: *Context) void {
        defer page.settle(context);
        const draft = &page.data.draft;
        if (draft.kind == .none) return;
        const text = std.mem.trim(u8, context.read(page.state.fields.draft).?.text(), " ");
        if (text.len == 0) return page.end_draft(context);
        const files = page.data.files;
        const gpa = files.gpa;
        const path = (if (draft.kind == .rename or draft.base.len == 0)
            gpa.dupe(u8, text)
        else
            std.fmt.allocPrint(gpa, "{s}/{s}", .{ draft.base, text })) catch return;
        defer gpa.free(path);
        const is_done = switch (draft.kind) {
            .none => unreachable,
            .file => page.create_file(path),
            .folder => page.create_folder(std.mem.trimEnd(u8, path, "/")),
            .rename => page.rename_file(context, draft.base, path),
        };
        if (!is_done) {
            draft.is_wrong = true;
            return;
        }
        const is_file = draft.kind == .file;
        page.end_draft(context);
        if (is_file) page.open_file(context, path);
    }

    fn end_draft(page: *Page, context: *Context) void {
        page.data.draft.kind = .none;
        page.go_to_text(context);
    }

    /// False if the name cannot be, and why is said.
    fn is_good_name(page: *Page, path: []const u8, renamed: ?[]const u8) bool {
        const files = page.data.files;
        if (!paths.is_good(path)) {
            page.say("Invalid file path", .{});
            return false;
        }
        const session = &files.client.session.?;
        var arena: std.heap.ArenaAllocator = .init(files.gpa);
        defer arena.deinit();
        const all = session.paths(arena.allocator()) catch return false;
        if (paths.conflict_of(all, path, renamed)) |conflict| {
            switch (conflict) {
                .there => |other| page.say("{s} already exists", .{other}),
                .folder => page.say("{s} is a folder", .{path}),
                .file => |other| page.say("{s} is a file, not a folder", .{other}),
            }
            return false;
        }
        if (renamed == null and all.len >= paths.files_max) {
            page.say("A project can contain at most {d} files", .{paths.files_max});
            return false;
        }
        return true;
    }

    fn create_file(page: *Page, path: []const u8) bool {
        if (!page.is_good_name(path, null)) return false;
        const client = page.data.files.client;
        client.session.?.create(path, "") catch return false;
        client.flush();
        client.news += 1;
        return true;
    }

    fn create_folder(page: *Page, path: []const u8) bool {
        if (!paths.is_good(path)) {
            page.say("Invalid folder name", .{});
            return false;
        }
        const shown = page.data.shown;
        shown.folders.add(page.data.files.gpa, path) catch return false;
        shown.turn += 1;
        return true;
    }

    fn rename_file(page: *Page, context: *Context, path: []const u8, other: []const u8) bool {
        if (std.mem.eql(u8, path, other)) return true;
        if (!page.is_good_name(other, path)) return false;
        const files = page.data.files;
        const before = page.model_of().selected()[0];
        const number = page.let_go(context);
        files.rename(path, other) catch |failure| page.say("Cannot rename it: {t}", .{failure});
        files.client.news += 1;
        page.take_back(context, number, before);
        return true;
    }

    fn delete_file(page: *Page, context: *Context, path: []const u8) void {
        const files = page.data.files;
        if (std.mem.eql(u8, path, files.entry())) return;
        const before = page.model_of().selected()[0];
        const is_active = std.mem.eql(u8, files.current().path, path);
        const number = page.let_go(context);
        files.client.session.?.delete(path) catch |failure| page.say("Cannot delete it: {t}", .{failure});
        files.client.flush();
        files.client.news += 1;
        files.follow() catch {};
        if (is_active) files.open(files.entry()) catch {};
        page.take_back(context, number, before);
    }

    fn answer_question(page: *Page, context: *Context) void {
        const question = page.state.question;
        page.state.question = .none;
        const client = page.data.files.client;
        switch (question) {
            .none => {},
            .delete_file => page.delete_file(context, page.data.target),
            .clear_workspace, .load_demo => {
                const before = page.model_of().selected()[0];
                const number = page.let_go(context);
                client.session.?.reset(if (question == .load_demo) "demo" else "minimal") catch {};
                client.flush();
                client.news += 1;
                page.data.files.follow() catch {};
                page.take_back(context, number, before);
            },
        }
        page.go_to_text(context);
    }

    pub fn key_in_tree(page: *Page, context: *Context, struck: gpuzi.Struck) void {
        if (struck.what == .release or page.data.draft.kind != .none) return;
        if (struck.modifiers.ctrl or struck.modifiers.alt) return;
        const rows = page.data.shown.tree;
        const at = page.state.tree_at;
        const Known = enum { none, down, up, open, look, fold, leave };
        const known: Known = if (struck.is("j") or struck.is("down")) .down else if (struck.is("k") or struck.is("up")) .up else if (struck.is("enter")) .open else if (struck.is("l") or struck.is("right")) .look else if (struck.is("h") or struck.is("left")) .fold else if (struck.is("escape")) .leave else .none;
        switch (known) {
            .none => return,
            .down => page.state.tree_at = @min(at + 1, @as(u32, @intCast(rows.len -| 1))),
            .up => page.state.tree_at = at -| 1,
            .open, .look => if (at < rows.len) {
                const row = rows[at];
                if (!row.is_folder) {
                    page.open_file(context, row.path);
                    if (known == .look) context.ask_focus(tree_key);
                } else if (known == .open or row.is_closed) page.data.shown.toggle_folder(row.path);
            },
            .fold => if (at < rows.len) {
                const row = rows[at];
                if (row.is_folder and !row.is_closed) {
                    page.data.shown.toggle_folder(row.path);
                } else if (std.fs.path.dirname(row.path)) |folder| {
                    for (rows, 0..) |one, index| if (one.is_folder and std.mem.eql(u8, one.path, folder)) {
                        page.state.tree_at = @intCast(index);
                    };
                }
            },
            .leave => page.go_to_text(context),
        }
        page.settle(context);
    }

    pub fn key_in_panel(page: *Page, context: *Context, struck: gpuzi.Struck) void {
        if (struck.what == .release) return;
        const size = context.size_of(panel.list_key) orelse return;
        const scroll = context.scroll_of(panel.list_key) orelse return;
        const by: f64 = if (struck.is("j") or struck.is("down"))
            48
        else if (struck.is("k") or struck.is("up")) -48 else if (struck.is("d")) size[1] / 2 else if (struck.is("u")) -size[1] / 2 else if ((struck.is("g") and struck.modifiers.shift) or struck.is("end")) 1e9 else {
            if (struck.is("escape")) page.go_to_text(context);
            return;
        };
        context.scroll_to(panel.list_key, .{ 0, @max(scroll[1] + by, 0) });
        context.notify();
    }

    // The keys of Vim -----------------------------------------------------------------------------

    fn now_ms(context: *const Context) u64 {
        return context.now_ns() / std.time.ns_per_ms;
    }

    /// Some keys of the window are of Vim while the text has the focus.
    fn act_in_vim(page: *Page, context: *Context, order: Order) bool {
        const vim = if (page.data.files.vim) |*vim| vim else return false;
        const focus = context.focus() orelse return false;
        if (page.data.quick.is_open or focus.key != Code.key_of(page.model_of())) return false;
        const held = context.modifiers();
        const key = vim_zig.key_of_order(order, .{ .shift = held.shift, .ctrl = held.ctrl, .alt = held.alt }) orelse return false;
        var code = context.lease(page.state.code) orelse return false;
        defer code.release();
        // Who presses `ctrl+w` for a window of Vim does not want to close the file.
        return code.value.press_vim(&code.context, vim, key) == .used or order == .close_file;
    }

    fn flip_vim(page: *Page, context: *Context) void {
        const client = page.data.files.client;
        client.preferences.now.vim = page.data.files.vim == null;
        client.choose(.vim);
        page.use_vim(context);
    }

    /// The keys are the ones of the preferences.
    fn use_vim(page: *Page, context: *Context) void {
        const files = page.data.files;
        if (files.client.preferences.now.vim == (files.vim != null)) return;
        files.flip_vim() catch |failure| return page.say("Cannot use the keys of Vim: {t}", .{failure});
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        code.value.data.vim = if (files.vim) |*vim| vim else null;
        code.value.changed(&code.context);
    }

    /// What Vim asks of the window.
    fn hear_vim(page: *Page, context: *Context) void {
        for (0..64) |_| {
            // A command may change which keys there are.
            const vim = if (page.data.files.vim) |*vim| vim else return;
            const event = vim.next() orelse {
                if (vim.leaves() and page.data.files.go_back()) page.show_file(context);
                return;
            };
            const waits = event.flags & c.BLK_VIM_EVENT_WAITS != 0;
            const name = vim_zig.slice_of(event.name);
            var is_failed = false;
            switch (event.request) {
                c.BLK_VIM_REQUEST_CLIPBOARD_READ => {
                    vim.paste = event.request_number;
                    context.ask_paste(context.on(.pasted_in_vim));
                    continue;
                },
                // The command waits, and goes on where there is room.
                c.BLK_VIM_REQUEST_ROOM => is_failed = !page.model_of().reserve(@max(event.missing_bytes, Model.room_least)),
                c.BLK_VIM_REQUEST_CLIPBOARD_WRITE => {
                    const text = vim_zig.slice_of(event.text);
                    if (context.try_copy(text)) vim.keep_copied(text, event.text_kind) else page.say("Too long for the clipboard", .{});
                },
                c.BLK_VIM_REQUEST_ACTION => if (vim_zig.plug_of(name)) |asked| {
                    page.run_command(context, asked);
                } else if (std.mem.eql(u8, name, "format")) {
                    page.indent_in_vim(context, event.start, event.end);
                },
                c.BLK_VIM_REQUEST_COMMAND => is_failed = !page.command_of_vim(context, name, vim_zig.slice_of(event.text)),
                else => {},
            }
            if (!waits) continue;
            const still = if (page.data.files.vim) |*same| same else return;
            still.answer(event.request_number, "", is_failed, now_ms(context));
        }
    }

    pub fn pasted_in_vim(page: *Page, context: *Context, answer: gpuzi.PasteAnswer) void {
        const vim = if (page.data.files.vim) |*vim| vim else return;
        vim.give_pasted(if (answer == .pasted) context.told() else null, now_ms(context));
        page.found(context);
        page.settle(context);
    }

    /// `=`: some lines get the indentation of their language.
    fn indent_in_vim(page: *Page, context: *Context, start: u64, end: u64) void {
        const model = page.model_of();
        // The last line of a range ends where the next one starts.
        const last = if (end > start) end - 1 else end;
        _ = model.run(c.BLK_DO_MOVE_TO, .{ .place = start });
        _ = model.run(c.BLK_DO_LAST_MOVE_TO, .{ .place = last, .flags = c.BLK_HOW_SELECTING });
        _ = model.run(c.BLK_DO_REINDENT_SELECTED, .{});
        _ = model.run(c.BLK_DO_MOVE_TO, .{ .place = start });
        page.found(context);
    }

    /// False if it was not done, and then the line below says why.
    fn command_of_vim(page: *Page, context: *Context, name: []const u8, text: []const u8) bool {
        const Known = enum { write, wall, update, quit, wq, xit, exit, qall, quitall, wqall, xall, edit, buffer, bnext, bprevious, bNext, bdelete, only };
        const files = page.data.files;
        const known = std.meta.stringToEnum(Known, name) orelse {
            page.say("There is no :{s} here", .{name});
            return false;
        };
        const rest = std.mem.trim(u8, text, " ");
        switch (known) {
            // The text is always saved, so to write it is to see what it does.
            .write, .wall, .update => page.run(),
            .quit, .bdelete => page.close_tab(context, files.at),
            .wq, .xit, .exit => {
                page.run();
                page.close_tab(context, files.at);
            },
            .qall, .quitall, .wqall, .xall => {
                if (page.data.is_leaving) return false;
                page.data.is_leaving = true;
                context.ask_window(.close);
            },
            .only => page.close_others(context),
            .bnext, .bprevious, .bNext => {
                files.step(known == .bnext);
                page.show_file(context);
            },
            .edit, .buffer => {
                if (rest.len == 0) {
                    page.open_quick(context, .files);
                    return true;
                }
                files.leave_mark();
                const is_new = files.client.session.?.find(rest) == null;
                if (is_new and (known == .buffer or !page.create_file(rest))) return false;
                files.open(rest) catch |failure| {
                    page.say("Cannot open it: {t}", .{failure});
                    return false;
                };
                page.show_file(context);
            },
        }
        return true;
    }

    fn say(page: *Page, comptime words: []const u8, values: anytype) void {
        page.data.files.client.say_status(words, values);
    }

    // Files ---------------------------------------------------------------------------------------

    /// The current one may be another.
    fn show_file(page: *Page, context: *Context) void {
        const model = page.model_of();
        {
            var code = context.lease(page.state.code) orelse return;
            defer code.release();
            code.value.show(model, &code.context, false);
        }
        page.go_to_text(context);
    }

    fn close_tab(page: *Page, context: *Context, at: usize) void {
        const files = page.data.files;
        if (at >= files.list.items.len) return;
        files.send(true);
        const was_active = at == files.at;
        const before = page.model_of().selected()[0];
        const number = page.let_go(context);
        files.close(at);
        // The one that is left at the end, or the entry when none is.
        if (files.is_empty()) files.open(files.entry()) catch {} else if (was_active) {
            files.at = files.list.items.len - 1;
            files.open(files.current().path) catch {};
        }
        page.take_back(context, number, before);
    }

    fn close_others(page: *Page, context: *Context) void {
        const files = page.data.files;
        files.send(true);
        var index = files.list.items.len;
        while (index > 0) {
            index -= 1;
            if (index != files.at) files.close(index);
        }
        context.notify();
    }

    // The box with a list -------------------------------------------------------------------------

    /// The keys that are of the list, and not of the text of its box.
    pub fn act_in_box(page: *Page, context: *Context, action: Action) void {
        switch (action) {
            .up => page.data.quick.move(-1),
            .down => page.data.quick.move(1),
            .page_up => page.data.quick.move(-quick_zig.rows_max),
            .page_down => page.data.quick.move(quick_zig.rows_max),
            else => page.close_quick(context),
        }
        context.notify();
    }

    fn go_to_box(page: *Page, context: *Context, box: gpuzi.Entity(gpuzi.TextField)) void {
        page.set_box(context, box);
        context.ask_focus_of(box, gpuzi.TextField.key);
    }

    fn go_to_text(page: *Page, context: *Context) void {
        page.set_box(context, null);
        context.ask_focus_of(page.state.code, Code.key_of(page.model_of()));
    }

    fn set_box(page: *Page, context: *Context, box: ?gpuzi.Entity(gpuzi.TextField)) void {
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        code.value.state.box = box;
        const is_covered = if (box) |one| std.meta.eql(one, page.state.fields.quick) else false;
        code.value.cover(&code.context, is_covered);
    }

    fn open_quick(page: *Page, context: *Context, kind: quick_zig.Kind) void {
        const quick = &page.data.quick;
        quick.open(page.data.files.gpa, kind);
        var room: [quick_zig.bytes_max]u8 = undefined;
        const text = if (kind == .name) page.name_at_cursor(&room) else kind.sign();
        {
            var field = context.lease(page.state.fields.quick) orelse return;
            defer field.release();
            field.value.set_text(&field.context, text) catch {};
            field.value.data.options.placeholder = kind.title();
            field.context.notify();
        }
        page.go_to_box(context, page.state.fields.quick);
        page.fill_quick(text);
    }

    fn name_at_cursor(page: *Page, room: []u8) []const u8 {
        const model = page.model_of();
        var word: c.blk_range = undefined;
        const place = model.selected()[0].cursor;
        if (c.blk_editor_word(model.editor, place, &word) != c.BLK_OK) return "";
        const text = c.blk_document_text(model.document);
        const size = word.end - word.start;
        var count: u64 = 0;
        if (size > room.len or c.blk_text_read(text, word.start, room.ptr, size, &count) != c.BLK_OK) return "";
        return room[0..count];
    }

    /// The rows of a new list. Some come later from a server.
    fn fill_quick(page: *Page, letters: []const u8) void {
        const quick = &page.data.quick;
        const work = &page.data.files.work;
        const model = page.model_of();
        quick.fill(page.data.files, page.data.shown) catch |failure| page.say("Cannot make the list: {t}", .{failure});
        quick.is_waiting = switch (quick.kind) {
            .symbols => work.ask_symbols(model),
            .project_symbols => work.ask_project_symbols(model, letters[@min(1, letters.len)..]),
            .references => work.ask_references(model),
            .fixes => work.ask_fixes(model),
            else => false,
        };
        const is_of_server = switch (quick.kind) {
            .symbols, .project_symbols, .references, .fixes => true,
            else => false,
        };
        if (is_of_server and !quick.is_waiting) page.say("No language server does this here", .{});
        quick.ask(letters);
    }

    fn close_quick(page: *Page, context: *Context) void {
        const quick = &page.data.quick;
        if (quick.is_waiting) page.data.files.work.cancel();
        quick.close();
        page.go_to_text(context);
    }

    /// Somebody went on in the text.
    pub fn leave_quick(page: *Page, context: *Context) void {
        if (page.data.quick.is_open) page.close_quick(context);
        page.data.draft.kind = .none;
        page.state.menu = .none;
        context.notify();
    }

    pub fn write_quick(page: *Page, context: *Context) void {
        context.notify();
        const quick = &page.data.quick;
        // The last letter may come after it was closed.
        if (!quick.is_open) return;
        const text = context.read(page.state.fields.quick).?.text();
        const is_other = quick.turn(text);
        // The server finds the ones of the project, for each letter.
        if (is_other or quick.kind == .project_symbols) page.fill_quick(text) else quick.ask(text);
    }

    pub fn submit_quick(page: *Page, context: *Context) void {
        defer page.settle(context);
        const quick = &page.data.quick;
        if (!quick.is_open) return;
        const text = context.read(page.state.fields.quick).?.text();
        switch (quick.kind) {
            .line => {
                const place = quick_zig.place_of(text);
                page.close_quick(context);
                page.data.files.leave_mark();
                page.data.files.go_to_position(place[0], place[1], c.BLK_ENCODING_UTF8);
                page.show_file(context);
            },
            .name => {
                const is_asked = text.len > 0 and page.data.files.work.ask_rename(page.model_of(), text);
                page.close_quick(context);
                if (!is_asked) page.say("No language server renames this", .{});
            },
            else => page.choose(context, quick.selected),
        }
    }

    pub fn choose_row(page: *Page, context: *Context, at: u32) void {
        page.choose(context, at);
        page.settle(context);
    }

    fn choose(page: *Page, context: *Context, at: u32) void {
        const goes = page.data.quick.chosen(at) orelse return;
        const runs = context.modifiers().ctrl;
        // Its texts go away with the box, so it is closed at the end.
        switch (goes) {
            .file => |path| {
                const own = page.keep_text(path) orelse return;
                page.close_quick(context);
                page.open_file(context, own);
                if (runs) page.run();
            },
            .create => |path| {
                const own = page.keep_text(path) orelse return;
                page.close_quick(context);
                if (page.create_file(own)) page.open_file(context, own);
            },
            .spot => |spot| {
                const files = page.data.files;
                files.leave_mark();
                if (files.open(spot.path)) |_| {
                    files.go_to_position(spot.line, spot.column, spot.encoding);
                } else |failure| page.say("Cannot open it: {t}", .{failure});
                page.close_quick(context);
                page.show_file(context);
            },
            .fix => |name| {
                const is_asked = page.data.files.work.ask_fix(page.model_of(), name);
                if (!is_asked) page.say("The language server is gone", .{});
                page.close_quick(context);
            },
            .run => |asked| {
                page.close_quick(context);
                page.run_command(context, asked);
            },
        }
    }

    fn run_command(page: *Page, context: *Context, asked: @import("commands.zig").Run) void {
        if (asked == .order) return page.act(context, asked.order);
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        switch (asked) {
            .order => unreachable,
            .action => |action| code.value.act(&code.context, action),
            .edit => |edit| code.value.do(&code.context, edit[0], edit[1]),
            .fold => |kind| code.value.fold(&code.context, kind),
        }
    }

    // Find ----------------------------------------------------------------------------------------

    /// Going on to replace keeps what the box has.
    fn open_find(page: *Page, context: *Context, has_replace: bool) void {
        const model = page.model_of();
        const was_open = model.find.is_open;
        if (!model.find.open(model)) return page.say("Cannot find", .{});
        page.state.has_replace = has_replace;
        if (!has_replace or !was_open) {
            var room: [find_zig.bytes_max]u8 = undefined;
            if (model.find.seed(model, &room)) |text| {
                var field = context.lease(page.state.fields.find) orelse return;
                defer field.release();
                field.value.set_text(&field.context, text) catch {};
                field.context.notify();
            }
        }
        page.ask(context, false);
        const field = if (has_replace and was_open) page.state.fields.replace else page.state.fields.find;
        page.go_to_box(context, field);
    }

    pub fn act_in_find(page: *Page, context: *Context, _: Action) void {
        page.close_find(context);
    }

    pub fn close_find(page: *Page, context: *Context) void {
        page.model_of().find.close();
        page.state.has_replace = false;
        page.go_to_text(context);
        page.found(context);
        context.notify();
    }

    pub fn written(page: *Page, context: *Context) void {
        page.ask(context, true);
        context.notify();
    }

    pub fn submit(page: *Page, context: *Context) void {
        const is_back = context.modifiers().shift;
        page.go(context, if (is_back) c.BLK_FINDING_PREVIOUS else c.BLK_FINDING_NEXT);
        context.notify();
    }

    pub fn submit_replace(page: *Page, context: *Context) void {
        page.go(context, c.BLK_FINDING_REPLACE);
        page.settle(context);
    }

    fn ask(page: *Page, context: *Context, is_moving: bool) void {
        const text = context.read(page.state.fields.find).?.text();
        const replacement = context.read(page.state.fields.replace).?.text();
        page.model_of().find.ask(text, replacement, is_moving);
        page.found(context);
    }

    fn flip(page: *Page, context: *Context, flag: u32) void {
        page.model_of().find.flags ^= flag;
        page.ask(context, true);
    }

    fn go(page: *Page, context: *Context, command: u32) void {
        if (!page.model_of().find.is_open) page.open_find(context, false);
        _ = page.model_of().find.do(page.model_of(), command);
        page.found(context);
    }

    /// The text shows what find did.
    fn found(page: *Page, context: *Context) void {
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        code.value.changed(&code.context);
    }

    /// What a server did of what somebody asked.
    fn hear_work(page: *Page, context: *Context) void {
        const work = &page.data.files.work;
        const quick = &page.data.quick;
        switch (work.take_news()) {
            .nothing => return,
            .rows => if (quick.is_open and quick.is_waiting) {
                quick.give(work.rows.items) catch {};
                quick.ask(context.read(page.state.fields.quick).?.text());
            },
            .said, .edited => {
                page.say("{s}", .{work.said});
                if (quick.is_open and quick.is_waiting) page.close_quick(context);
            },
        }
        // The text may be another one.
        page.found(context);
    }

    /// The code says that something changed.
    pub fn follow(page: *Page, context: *Context) void {
        page.hear_vim(context);
        page.settle(context);
    }

    // Drawing -------------------------------------------------------------------------------------

    pub fn describe(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        // gpuzi runs out of steps while compiling if all of them are in its list.
        var answers = context.answers(Order, &.{.run}, .act);
        answers.actions = (1 << @typeInfo(Order).@"enum".field_names.len) - 1;
        const client = page.data.files.client;
        const layout = &client.local.layout;
        try builder.open(.{
            .key = page_key,
            .fill = if (layout.zen) look.now.p.mantle else look.now.p.base,
            .style = .{ .grow = 1 },
            .keys = &.{ .answers = answers, .measures_size = true },
        });
        if (client.session == null) {
            try page.add_start(context, builder);
            return builder.close();
        }
        const is_below = layout.dock == .bottom or page.is_narrow(context);
        var across = ui_zig.fills;
        across.direction = .row;
        try builder.open(.{ .style = across });
        if (page.is_tree_seen(context)) {
            try tree.describe(page, context, builder);
            try builder.leaf(.{ .fill = look.now.p.base, .style = .{ .width = .{ .points = 1 }, .shrink = 0 } });
        }
        var inner = ui_zig.fills;
        inner.direction = if (is_below) .column else .row;
        try builder.open(.{ .style = inner });
        const has_panel = layout.termOpen and !layout.zen;
        if (!(has_panel and layout.termMax)) try page.add_editor(context, builder);
        if (has_panel) {
            try builder.leaf(.{ .fill = look.now.p.base, .style = if (is_below) .{ .height = .{ .points = 1 }, .shrink = 0 } else .{ .width = .{ .points = 1 }, .shrink = 0 } });
            try panel.describe(page, context, builder, is_below);
        }
        builder.close();
        builder.close();
        if (!layout.zen and client.preferences.now.chrome.statusBar) try bars.add_state(page, context, builder);
        if (layout.zen) try bars.add_pill(page, context, builder);
        switch (page.state.menu) {
            .none => {},
            .tree => try tree.add_menu(page, context, builder),
            .file => try tree.add_file_menu(page, context, builder),
            .panel => {
                const size = context.size_of(page_key) orelse .{ 1000, 700 };
                const own = context.size_of(panel_key) orelse .{ 340, 260 };
                const high = 340;
                const top = if (is_below) @max(size[1] - own[1] - 28 - high, 8) else 38;
                try panel.add_menu(page, context, builder, page.is_narrow(context), .{ .right = .{ .points = 10 }, .top = .{ .points = top } });
            },
        }
        if (page.data.quick.is_open) try page.data.quick.describe(context, builder, page.state.fields.quick.view());
        if (page.state.question != .none) try page.add_question(context, builder);
        builder.close();
    }

    fn add_editor(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        const layout = &page.data.files.client.local.layout;
        var style = ui_zig.fills;
        if (layout.zen) {
            style.padding = .{ .top = 40 };
            style.align_items = .center;
        }
        try builder.open(.{ .fill = look.now.editor, .style = style });
        if (!layout.zen and page.data.files.client.preferences.now.chrome.toolbar) try bars.add_tabs(page, context, builder);
        if (page.model_of().find.is_open) try page.add_find(context, builder);
        var own = ui_zig.fills;
        if (layout.zen) {
            own.width = .{ .percent = 100 };
            own.max_width = .{ .points = 860 };
        }
        try builder.leaf(.{ .style = own, .view = page.state.code.view() });
        builder.close();
    }

    /// Before the first session, and when there is none.
    fn add_start(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        const p = &look.now.p;
        const client = page.data.files.client;
        try builder.open(.{ .style = .{ .grow = 1, .align_items = .center, .justify_content = .center, .gap = 10, .padding = .all(24) } });
        if (client.phase != .failed) {
            try ui_zig.text(builder, "Atomis", look.words_in(.bold, 26, p.mauve));
            try ui_zig.text(builder, if (client.phase == .starting) "Starting the server…" else "Opening the session…", look.words(13, p.subtext));
        } else {
            try ui_zig.text(builder, "Atomis could not start", look.words_in(.bold, 15, p.red));
            try builder.leaf(.{
                .fill = p.surface,
                .radius = 10,
                .border_width = 1,
                .border_color = p.surface0,
                .style = .{ .padding = ui_zig.edges(12, 16), .max_width = .{ .points = 680 } },
                .text = .{ .bytes = client.failure, .style = look.wrapped(look.words(12, p.subtext)) },
            });
            try ui_zig.word_button(builder, menu_key, "Retry", .main, context.on_with(.press, Press{ .what = .retry }));
        }
        builder.close();
    }

    fn add_question(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        const p = &look.now.p;
        var room: [320]u8 = undefined;
        const words: struct { []const u8, []const u8, []const u8 } = switch (page.state.question) {
            .none => return,
            .delete_file => .{
                std.fmt.bufPrint(&room, "Delete src/{s}?", .{page.data.target}) catch "Delete the file?",
                "The file is removed from the workspace. This cannot be undone.",
                "Delete file",
            },
            .clear_workspace => .{ "Clear the workspace?", "Every file is removed, and only an empty entry file stays. This cannot be undone.", "Clear workspace" },
            .load_demo => .{ "Load the demo workspace?", "The files of the workspace are replaced with the ones of the demo. This cannot be undone.", "Load demo" },
        };
        try ui_zig.open_shade(builder, menu_key + 32, context.on_with(.press, Press{ .what = .refuse }));
        try builder.open(.{
            .key = menu_key + 33,
            .fill = p.mantle,
            .radius = 10,
            .border_width = 1,
            .border_color = p.surface1,
            .shadow = look.shadow,
            // A press inside is not one on what is behind.
            .on_click = context.on_with(.press, Press{ .what = .close_menu }),
            .style = .{ .width = .{ .points = 400 }, .margin = .{ .top = 140 }, .padding = .all(18), .gap = 10 },
        });
        try builder.say(.{ .role = .dialog, .name = words[0] });
        try builder.leaf(.{ .text = .{ .bytes = words[0], .style = look.wrapped(look.words_in(.bold, 14, p.text)) } });
        try builder.leaf(.{ .text = .{ .bytes = words[1], .style = look.wrapped(look.words(12, p.subtext)) } });
        try builder.open(.{ .style = .{ .direction = .row, .gap = 8, .justify_content = .end, .margin = .{ .top = 6 } } });
        try ui_zig.word_button(builder, menu_key + 34, "Cancel", .plain, context.on_with(.press, Press{ .what = .refuse }));
        try ui_zig.word_button(builder, menu_key + 35, words[2], .wrong, context.on_with(.press, Press{ .what = .confirm }));
        builder.close();
        builder.close();
        builder.close();
    }

    fn add_find(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        const p = &look.now.p;
        const find = &page.model_of().find;
        // It goes on in the frames of the text, and what it says is here.
        if (find.is_busy or find.is_stale) context.next_frame();
        const keys = context.answers(Action, &.{.escape}, .act_in_find);
        try builder.open(.{ .fill = p.mantle, .keys = &.{ .answers = keys }, .style = .{
            .direction = .row,
            .padding = .all(8),
            .gap = 12,
            .align_items = .center,
        } });
        var style = ui_zig.fills;
        style.min_height = .auto;
        try builder.leaf(.{ .style = style, .view = page.state.fields.find.view() });
        if (page.state.has_replace) try builder.leaf(.{ .style = style, .view = page.state.fields.replace.view() });
        const flags = [_]struct { []const u8, u32, Order }{
            .{ "Aa", c.BLK_FINDING_MATCHING_CASE, .find_case },
            .{ "ab", c.BLK_FINDING_WHOLE_WORD, .find_word },
            .{ ".*", c.BLK_FINDING_REGEX, .find_regex },
        };
        for (flags, 0..) |one, index| try builder.leaf(.{
            .key = 2 + index,
            .pointer = .pointer,
            .on_click = context.on_with(.act, one[2]),
            .text = .{ .bytes = one[0], .style = look.words(12, if (find.has(one[1])) p.mauve else p.overlay) },
        });
        var room: [64]u8 = undefined;
        try ui_zig.text(builder, matches_text(find.state(), &room), look.words(12, p.text));
        builder.close();
    }

    fn matches_text(state: c.blk_finding_state, room: []u8) []const u8 {
        if (state.pattern != c.BLK_PATTERN_GOOD) return "Wrong pattern";
        if (state.count == 0) return "No results";
        const more = if (state.flags & c.BLK_FINDING_IS_CUT != 0) "+" else "";
        return std.fmt.bufPrint(room, "{d} of {d}{s}", .{ state.at, state.count, more }) catch "";
    }

    /// What Vim or the client say, or the problem at the cursor, or why nothing runs here. The second
    /// one says if it is bad.
    pub fn words_below(page: *const Page, _: *const Context) struct { []const u8, bool } {
        const files = page.data.files;
        const client = files.client;
        const model = page.model_of();
        if (files.vim) |*vim| if (vim.state(model)) |now| {
            if (now.message.text_bytes > 0) return .{ vim_zig.slice_of(now.message), false };
        };
        if (client.status.len > 0 and client.now() -| client.status_ms < status_ms) return .{ client.status, false };
        if (model.help.problem_at(model.selected()[0].cursor)) |problem| {
            const end = std.mem.findScalar(u8, problem.message, '\n');
            return .{ problem.message[0 .. end orelse problem.message.len], problem.severity == 4 };
        }
        if (page.cannot_run()) |why| return .{ why, true };
        if (client.session) |*session| if (session.made.value.degraded_by("workspace")) |why| return .{ why, true };
        return .{ "", false };
    }
};
