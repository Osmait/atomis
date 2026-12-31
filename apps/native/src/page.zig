//! The window: the files at the left, the text with its tabs, the panel of the run, and the line of the
//! state below. The parts are drawn by other files, and here is what each press and each key does.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const action_zig = @import("action.zig");
const bars = @import("bars.zig");
const client_zig = @import("client.zig");
const demos = @import("demos.zig");
const dialogs = @import("dialogs.zig");
const find_zig = @import("find.zig");
const hints_zig = @import("hints.zig");
const http_zig = @import("http.zig");
const look = @import("look.zig");
const output_zig = @import("output.zig");
const panel = @import("panel.zig");
const paths = @import("paths.zig");
const quick_zig = @import("quick.zig");
const peek_zig = @import("peek.zig");
const preferences = @import("preferences.zig");
const settings = @import("settings.zig");
const top_zig = @import("top.zig");
const tree = @import("tree.zig");
const ui_zig = @import("ui.zig");
const vim_zig = @import("vim.zig");
const wire = @import("wire.zig");
const Action = action_zig.Action;
const Order = action_zig.Order;
const Code = @import("code.zig").Code;
const Dialog = dialogs.Dialog;
const Files = @import("files.zig").Files;
const Fonts = @import("fonts.zig").Fonts;
const Language = @import("language.zig").Language;
const languages = @import("language.zig").all;
const Model = @import("model.zig").Model;
const Popup = @import("popup.zig").Popup;
const Quick = quick_zig.Quick;
const Shown = @import("shown.zig").Shown;
const Arrival = @import("arrivals.zig").File;

pub const page_key: u64 = 1;
pub const tree_key: u64 = 16;
pub const panel_key: u64 = 32;
pub const menu_key: u64 = 64;

/// Below this the panel is under the text, and below the other one there is no tree.
const narrow_width = 1040;
const tight_width = 780;
const status_ms = 6_000;
const tip_ns = 500 * std.time.ns_per_ms;

pub const Menu = enum(u8) { none, tree, file, panel, method };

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
    take_theirs,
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
    show_target,
    show_workspace,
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
    // The drawer of the tests.
    history,
    test_case,
    // The views of the panel.
    input_mode,
    clear_input,
    send_typed,
    end_typed,
    install,
    remove_package,
    open_manifest,
    serve,
    route,
    route_source,
    method,
    send_http,
    past,
    open_headers,
    open_answer_headers,
    // What opens over the window.
    close_dialog,
    create_workspace,
    open_workspace,
    rename_workspace,
    delete_workspace,
    open_scratch,
    open_demo,
    settings_part,
    toggle,
    format,
    template,
    theme,
    font,
    size,
    leader,
    capture,
};

/// What a click does, and on which thing of its list.
pub const Press = packed struct(u64) { what: What, at: u32 = 0, more: u24 = 0 };

pub const Fields = struct {
    find: gpuzi.Entity(gpuzi.TextField),
    replace: gpuzi.Entity(gpuzi.TextField),
    quick: gpuzi.Entity(gpuzi.TextField),
    draft: gpuzi.Entity(gpuzi.TextField),
    /// What the program that runs is told.
    typed: gpuzi.Entity(gpuzi.TextField),
    package: gpuzi.Entity(gpuzi.TextField),
    path: gpuzi.Entity(gpuzi.TextField),
    workspace: gpuzi.Entity(gpuzi.TextField),
    workspace_name: gpuzi.Entity(gpuzi.TextField),
    demo: gpuzi.Entity(gpuzi.TextField),
    input: gpuzi.Entity(gpuzi.TextArea),
    headers: gpuzi.Entity(gpuzi.TextArea),
    body: gpuzi.Entity(gpuzi.TextArea),
};
const field_names = @typeInfo(Fields).@"struct".field_names;
pub const areas_count = 3;
pub const fields_count = field_names.len - areas_count;

/// The kind of each of them.
fn FieldOf(comptime name: []const u8) type {
    return if (@FieldType(Fields, name) == gpuzi.Entity(gpuzi.TextArea)) gpuzi.TextArea else gpuzi.TextField;
}

/// A name that somebody writes in the tree. `base` is the folder where it goes, or what gets another
/// name.
pub const Draft = struct {
    kind: enum { none, file, folder, rename, rename_folder } = .none,
    base: []u8 = &.{},
    is_wrong: bool = false,
};

/// Something that is asked before it is done.
pub const Question = enum { none, delete_file, delete_folder, clear_workspace, load_demo, delete_workspace };

const area_max = 1 << 20;

/// How each field looks with the theme and the letters of now.
fn options_of(comptime name: []const u8) FieldOf(name).Options {
    const p = &look.now.p;
    const Own = struct { name: []const u8, placeholder: []const u8 = "", bytes_max: u32 = 240, has_box: bool = true, size: f32 = 12.5 };
    const all: struct {
        find: Own = .{ .name = "Find", .placeholder = "Find", .bytes_max = find_zig.bytes_max, .size = 13 },
        replace: Own = .{ .name = "Replace", .placeholder = "Replace", .bytes_max = find_zig.bytes_max, .size = 13 },
        quick: Own = .{ .name = "Go to or run", .placeholder = "search or create a file… (> for commands)", .bytes_max = quick_zig.bytes_max, .has_box = false, .size = 13 },
        draft: Own = .{ .name = "File name", .placeholder = "name.ext", .has_box = false, .size = 13 },
        typed: Own = .{ .name = "Input for the running program", .bytes_max = 4 << 10, .has_box = false },
        package: Own = .{ .name = "Add dependency", .placeholder = "package name" },
        path: Own = .{ .name = "Path", .placeholder = "/items?limit=5", .bytes_max = 4 << 10 },
        workspace: Own = .{ .name = "New workspace name", .placeholder = "name a new workspace…", .has_box = false, .size = 13 },
        workspace_name: Own = .{ .name = "Workspace name", .size = 13 },
        demo: Own = .{ .name = "Filter demos", .placeholder = "Filter: repl, python, rust…", .has_box = false, .size = 13 },
        // Larger than what the server takes, so that who pastes too much sees it here.
        input: Own = .{ .name = "Program input", .placeholder = "3\n5 7 9", .bytes_max = area_max },
        headers: Own = .{ .name = "Request headers", .placeholder = "Authorization: Bearer …\nAccept: application/json", .bytes_max = 16 << 10 },
        body: Own = .{ .name = "Request body", .placeholder = "{ \"name\": \"Ada\" }", .bytes_max = area_max },
    } = .{};
    const own = @field(all, name);
    var style = look.words(own.size, p.text);
    style.wraps = FieldOf(name) == gpuzi.TextArea;
    return .{
        .bytes_max = own.bytes_max,
        .name = own.name,
        .placeholder = own.placeholder,
        .text = style,
        .placeholder_color = p.dim,
        .caret_color = p.mauve,
        .selection_color = p.surface1,
        .border_focused = if (own.has_box) p.mauve else null,
        .box = if (own.has_box) .{
            .style = .{ .padding = ui_zig.edges(5, 8), .grow = if (FieldOf(name) == gpuzi.TextArea) 1 else 0 },
            .fill = if (std.mem.eql(u8, name, "find") or std.mem.eql(u8, name, "replace")) p.mantle else p.surface,
            .radius = 6,
            .border_width = 1,
            .border_color = p.surface0,
        } else .{ .style = .{ .padding = ui_zig.edges(3, 2) } },
    };
}

/// Makes the window. The files, what is shown of them and the fonts are of who calls, and live longer.
pub fn show(gpa: std.mem.Allocator, ui: *gpuzi.Ui, files: *Files, shown: *Shown, fonts: *const Fonts) !gpuzi.Entity(Page) {
    const model = &files.current().model;
    const popup = try ui.create(Popup, .{ .data = .{ .model = model } });
    const code = try ui.create(Code, .{
        .state = .{ .popup = popup },
        .data = .{ .model = model, .overlay = &shown.overlay },
    });
    var fields: Fields = undefined;
    inline for (field_names) |name| {
        var field: FieldOf(name) = try .init(gpa, options_of(name));
        errdefer field.deinit();
        @field(fields, name) = try ui.create(FieldOf(name), field);
    }
    const page = try ui.create(Page, .{
        .state = .{ .code = code, .fields = fields },
        .data = .{ .gpa = gpa, .files = files, .shown = shown, .fonts = fonts, .peek = .{ .run = &files.client.run } },
    });
    {
        var lease = ui.lease(page).?;
        defer lease.release();
        // Only a Mac has them, over what the app draws.
        lease.context.ask_window(.{ .system_buttons = top_zig.buttons_at });
    }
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
        state.on_leader = page.on(.hear_leader);
        state.on_note = page.on(.press_note);
        state.on_peek = page.on(.press_peek);
        if (files.vim) |*vim| lease.value.data.vim = vim;
    }
    try hear_field(ui, fields.find, page.on(.written), page.on(.submit));
    try hear_field(ui, fields.replace, page.on(.written), page.on(.submit_replace));
    try hear_field(ui, fields.quick, page.on(.write_quick), page.on(.submit_quick));
    try hear_field(ui, fields.draft, page.on(.write_draft), page.on(.submit_draft));
    try hear_field(ui, fields.typed, null, page.on_with(.press, Press{ .what = .send_typed }));
    try hear_field(ui, fields.package, null, page.on_with(.press, Press{ .what = .install }));
    try hear_field(ui, fields.path, null, page.on_with(.press, Press{ .what = .send_http }));
    try hear_field(ui, fields.workspace, page.on(.redraw), page.on_with(.press, Press{ .what = .create_workspace }));
    try hear_field(ui, fields.workspace_name, null, page.on(.submit_workspace_name));
    try hear_field(ui, fields.demo, page.on(.redraw), page.on(.submit_demo));
    try hear_field(ui, fields.input, page.on(.write_input), null);
    try hear_field(ui, fields.headers, page.on(.redraw), null);
    ui.show(page);
    if (action_zig.is_mac) ui.set_menus(@import("menus.zig").menus);
    {
        var own = ui.lease(page).?;
        defer own.release();
        var text = ui.lease(code).?;
        defer text.release();
        text.value.data.leader = &own.value.data.leader;
        text.value.data.peek = &own.value.data.peek;
    }
    ui.ask_focus(code, Code.key_of(model));
    var lease = ui.lease(page).?;
    defer lease.release();
    lease.value.state.timer = lease.context.timers().after(lease.context.on(.tick), 1) catch .none;
    return page;
}

fn hear_field(ui: *gpuzi.Ui, field: anytype, on_change: ?gpuzi.Handler, on_submit: ?gpuzi.Handler) !void {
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
        has_history: bool = false,
        /// The two lists of the view of HTTP that open.
        has_headers: bool = false,
        has_answer_headers: bool = false,
        /// The program was waiting for somebody the last time.
        was_reading: bool = false,
        dialog: Dialog = .none,
        settings_part: settings.Part = .run,
        is_capturing: bool = false,
        /// The row of the workspaces that gets another name.
        renamed_workspace: ?u32 = null,
        menu: Menu = .none,
        menu_x: f32 = 0,
        menu_y: f32 = 0,
        is_target_folder: bool = false,
        question: Question = .none,
        /// The row of the tree that the keys choose.
        tree_at: u32 = 0,
        over_tree: ?u32 = null,
        /// The row where files of the computer would fall, or `tree.no_row` for the rest of the tree.
        over_drop: ?u32 = null,
        over_entry: ?u32 = null,
        /// The entry whose place stays marked in the text.
        pinned_entry: ?u32 = null,
        /// What the mouse selected in the panel. Only one of its texts has something.
        selection: gpuzi.TextSelection = .{},
        /// The button went down there and moved, so letting it go is no press on the row.
        is_selecting: bool = false,
        has_leader: bool = false,
        leader_timer: gpuzi.Timer = .none,
        /// What the pointer rests over.
        tip: u32 = 0,
        is_tip_shown: bool = false,
        tip_turn: u32 = 0,
        timer: gpuzi.Timer = .none,
        preview: ?u8 = null,
    };

    pub const Data = struct {
        gpa: std.mem.Allocator,
        files: *Files,
        shown: *Shown,
        fonts: *const Fonts,
        quick: Quick = .{},
        draft: Draft = .{},
        /// The file or the folder that a menu or a question is about.
        target: []u8 = &.{},
        /// The words that a field shows while it is empty, when they are not always the same.
        hint: []u8 = &.{},
        /// The theme and the letters that the fields have.
        leader: vim_zig.Leader = .{},
        peek: peek_zig.Peek,
        dressed: struct { palette: []const u8 = "", size: f32 = 0, font: u8 = 0 } = .{},
        /// The window was asked to close, which nobody can stop. A macro may go on until the next frame.
        is_leaving: bool = false,
    };

    /// The files, the client and what is shown belong to `main`, and went away before.
    pub fn deinit(page: *Page) void {
        const gpa = page.data.gpa;
        page.data.quick.close();
        gpa.free(page.data.target);
        gpa.free(page.data.draft.base);
        gpa.free(page.data.hint);
        gpa.free(page.data.peek.probe);
    }

    /// What is in the corner of the window, where a Mac has its three buttons.
    pub fn corner(page: *const Page, context: *const Context) top_zig.Corner {
        if (!top_zig.is_ours(context)) return .of_system;
        const client = page.data.files.client;
        if (client.session == null) return .alone;
        if (page.is_tree_seen(context)) return .side_bar;
        const layout = &client.local.layout;
        if (layout.zen or !client.preferences.now.chrome.toolbar) return .alone;
        return if (layout.termOpen and layout.termMax) .alone else .tabs;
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
        const help = &page.model_of().help;
        if (help.message.len > 0) client.say_status("{s}", .{help.message});
        help.message = "";
        client.tick() catch |failure| client.say_status("Something could not be sent: {t}", .{failure});
        page.use_look(context);
        page.use_vim(context);
        page.data.shown.want_routes(page.state.view == .http);
        _ = page.data.shown.refresh(files) catch |failure| client.say_status("There is no memory to show the run: {t}", .{failure});
        page.state.tree_at = @min(page.state.tree_at, page.data.shown.tree.len -| 1);
        if (client.run.opens_tests) {
            client.run.opens_tests = false;
            page.state.has_tests = true;
        }
        page.follow_reading(context);
        page.follow_packages(context);
        page.follow_peek(context);
        page.data.leader = .{
            .name = client.preferences.now.appearance.leader.slice(),
            .is_waiting = page.state.has_leader,
            .has_tabs = files.list.items.len > 1,
        };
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

    pub fn tick_work(page: *Page, context: *Context) void {
        page.data.files.work.ask_again();
        page.hear_work(context);
    }

    fn use_look(page: *Page, context: *Context) void {
        const client = page.data.files.client;
        const appearance = &client.preferences.now.appearance;
        const palette = if (page.state.preview) |at| &look.palettes[at] else look.palette_of(appearance.theme.slice());
        look.use(palette, appearance.size, page.data.fonts.place_of(appearance.font.slice()), client.local.layout.zen);
        const dressed = &page.data.dressed;
        if (std.mem.eql(u8, dressed.palette, palette.id) and dressed.size == look.now.size and dressed.font == look.now.font) return;
        dressed.* = .{ .palette = palette.id, .size = look.now.size, .font = look.now.font };
        // The code is drawn apart, and nothing else says to it that its colours are other ones.
        if (context.lease(page.state.code)) |lease| {
            var code = lease;
            defer code.release();
            code.context.notify();
        }
        inline for (field_names) |name| {
            var field = context.lease(@field(page.state.fields, name)) orelse return;
            defer field.release();
            const own = &field.value.data.options;
            const placeholder = own.placeholder;
            own.* = options_of(name);
            own.placeholder = placeholder;
            field.context.notify();
        }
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
            page.state.selection.clear();
            // The text gets the keys of another session, so nothing may stay over it.
            page.state.dialog = .none;
            page.state.preview = null;
            page.state.question = .none;
            page.show_session(context);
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
        page.take_arrivals(context);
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
        page.state.menu = .none;
        if (page.act_in_vim(context, order)) return;
        switch (order) {
            .run => page.run(),
            .zen => page.flip_layout("zen"),
            .tree => page.flip_layout("treeOpen"),
            .terminal => page.flip_layout("termOpen"),
            .palette => if (page.data.quick.is_open) page.close_quick(context) else page.open_quick(context, .files),
            .tests => page.show_tests(!page.state.has_tests),
            .settings => if (page.state.dialog == .settings) page.close_dialog(context) else page.open_dialog(context, .settings),
            .demos => page.open_dialog(context, .demos),
            .workspaces => if (page.state.dialog == .workspaces) page.close_dialog(context) else page.open_dialog(context, .workspaces),
            .new_file => page.start_file(context),
            .larger, .smaller => {
                const sizes = &preferences.font_sizes;
                const at = std.mem.findScalar(u8, sizes, page.data.files.client.preferences.now.appearance.size) orelse return;
                page.set_size(sizes[if (order == .larger) @min(at + 1, sizes.len - 1) else at -| 1]);
            },
            .usual_size => page.set_size((preferences.Appearance{}).size),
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
            .quick_text => page.open_quick(context, .text),
            .quick_symbol => page.open_quick(context, .symbols),
            .project_symbol => page.open_quick(context, .project_symbols),
            .problems => page.open_quick(context, .problems),
            .references => page.open_quick(context, .references),
            .fixes => page.open_quick(context, .fixes),
            .rename => page.open_quick(context, .name),
            .format, .format_selection => {
                const chosen = page.model_of().selected()[0];
                const part: ?c.blk_range = if (order == .format) null else .{ .start = @min(chosen.anchor, chosen.cursor), .end = @max(chosen.anchor, chosen.cursor) };
                // From Insert mode the cursor would be left where nobody put it.
                if (page.data.files.vim) |*vim| if (vim.state(page.model_of())) |now| if (now.mode != c.BLK_VIM_NORMAL) {
                    var code = context.lease(page.state.code) orelse return;
                    defer code.release();
                    _ = code.value.press_vim(&code.context, vim, c.BLK_VIM_KEY_ESCAPE);
                };
                page.format(part);
            },
            .next_file, .previous_file => {
                page.data.files.step(order == .next_file);
                page.show_file(context);
            },
            .close_file => page.close_tab(context, page.data.files.at),
            .close_others => page.close_others(context),
            .go_back => if (page.data.files.go_back()) page.show_file(context),
            .vim => page.flip_vim(context),
            .copy_output => page.copy_whole(context, page.data.files.client.run.output.whole(page.data.gpa) catch return),
            .copy_problems => page.copy_whole(context, panel.text_of_problems(page, page.data.gpa) catch return),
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

    fn format(page: *Page, part: ?c.blk_range) void {
        if (page.data.files.work.ask_format(page.model_of(), part)) return;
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
            .settings => page.open_dialog(context, .settings),
            .workspaces => page.open_dialog(context, .workspaces),
            .demos => page.open_dialog(context, .demos),
            .run => page.run(),
            .stop => client.stop_run(),
            .zen => page.flip_layout("zen"),
            .toggle_tree => page.flip_layout("treeOpen"),
            .toggle_panel => page.flip_layout("termOpen"),
            .load_demo => page.ask_question(context, .load_demo),
            .clear_workspace => page.ask_question(context, .clear_workspace),
            .keep_mine => client.session.?.keep_mine() catch {},
            .take_theirs => page.take_theirs(context),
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
                page.ask_question(context, .delete_file);
            },
            .open_target => page.open_file(context, page.data.target),
            .show_target => page.show_in_folder(context, page.data.target),
            .show_workspace => page.show_in_folder(context, ""),
            .rename_target => page.start_draft(context, if (page.state.is_target_folder) .rename_folder else .rename, page.data.target),
            .delete_target => if (!page.state.is_target_folder)
                page.ask_question(context, .delete_file)
            else if (page.count_in(page.data.target) > 0)
                page.ask_question(context, .delete_folder)
            else
                page.delete_folder(context, page.data.target),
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
            .view => page.show_view(@fromBackingInt(@as(u8, @intCast(what.at)))),
            .clear_output => {
                client.run.output.clear();
                client.news += 1;
                page.state.pinned_entry = null;
            },
            .entry, .problem => {
                const is_selecting = page.state.is_selecting;
                page.state.is_selecting = false;
                if (is_selecting and !page.state.selection.is_empty()) return;
                page.state.selection.clear();
                if (what.what == .entry) page.press_entry(context, what.at) else page.press_problem(context, what.at);
            },
            .fold => {
                if (what.at >= page.data.shown.rows.len) return;
                const row = page.data.shown.rows[what.at];
                if (row == .fold) page.data.shown.toggle_fold(row.fold.number);
            },
            .confirm => page.answer_question(context),
            .refuse => page.refuse(context),
            .retry => {},
            .history => page.state.has_history = what.at == 1,
            .test_case => {
                const tests = client.run.all_tests();
                if (what.at >= tests.len) return;
                const one = &tests[what.at];
                const path = page.keep_text(wire.path_of(one.path, files.entry())) orelse return;
                page.go_to_line(context, path, page.line_now(path, one.line) orelse one.line, 1, c.BLK_ENCODING_UTF8);
            },
            else => page.press_view(context, what) orelse page.press_dialog(context, what),
        }
    }

    // The views of the panel ----------------------------------------------------------------------

    /// What a field has, without the blanks around.
    fn written_in(page: *const Page, context: *const Context, comptime name: []const u8) []const u8 {
        return std.mem.trim(u8, context.read(@field(page.state.fields, name)).?.text(), " \t\r\n");
    }

    fn write_in(page: *Page, context: *Context, comptime name: []const u8, text: []const u8) void {
        var field = context.lease(@field(page.state.fields, name)) orelse return;
        defer field.release();
        field.value.set_text(&field.context, text) catch page.say("It is too long to be shown", .{});
        field.context.notify();
    }

    /// The words of an empty field. The copy lives until there are others.
    fn hint_in(page: *Page, context: *Context, comptime name: []const u8, comptime words: []const u8, parts: anytype) void {
        const gpa = page.data.files.gpa;
        const text = std.fmt.allocPrint(gpa, words, parts) catch return;
        var field = context.lease(@field(page.state.fields, name)) orelse return gpa.free(text);
        defer field.release();
        field.value.data.options.placeholder = text;
        field.context.notify();
        // Another field may still show the ones of before.
        inline for (.{ "package", "workspace" }) |other| if (comptime !std.mem.eql(u8, other, name)) {
            var one = context.lease(@field(page.state.fields, other)) orelse return;
            defer one.release();
            if (one.value.data.options.placeholder.ptr == page.data.hint.ptr) one.value.data.options.placeholder = options_of(other).placeholder;
        };
        gpa.free(page.data.hint);
        page.data.hint = text;
    }

    pub fn redraw(_: *Page, context: *Context) void {
        context.notify();
    }

    /// A session that begins, with what it brings.
    fn show_session(page: *Page, context: *Context) void {
        page.write_in(context, "input", page.data.files.client.input.items);
        page.write_in(context, "path", "/");
        inline for (.{ "headers", "body", "typed", "package" }) |name| page.write_in(context, name, "");
        page.state.was_reading = false;
        if (page.data.files.client.serves) page.state.view = .http;
    }

    pub fn write_input(page: *Page, context: *Context) void {
        const client = page.data.files.client;
        client.set_input(context.read(page.state.fields.input).?.text()) catch {};
        page.settle(context);
    }

    /// The line for the program takes the keys as soon as it is there, and gives them back.
    fn follow_reading(page: *Page, context: *Context) void {
        const is_reading = page.data.files.client.is_reading();
        if (is_reading == page.state.was_reading) return;
        page.state.was_reading = is_reading;
        if (is_reading) {
            page.show_view(.output);
            page.write_in(context, "typed", "");
            page.go_to_box(context, page.state.fields.typed);
            return;
        }
        const focus = context.focus() orelse return;
        if (focus.key == gpuzi.TextField.key and !page.data.quick.is_open and page.state.dialog == .none) page.go_to_text(context);
    }

    pub fn act_in_typed(page: *Page, context: *Context, action: Action) void {
        if (action == .escape) page.go_to_text(context) else page.type_line(context, true);
        page.settle(context);
    }

    fn type_line(page: *Page, context: *Context, is_end: bool) void {
        const client = page.data.files.client;
        const gpa = page.data.files.gpa;
        const text = context.read(page.state.fields.typed).?.text();
        const line = std.fmt.allocPrint(gpa, "{s}{s}", .{ text, if (is_end) "" else "\n" }) catch return;
        defer gpa.free(line);
        client.type_input(line, is_end) catch {};
        client.news += 1;
        page.write_in(context, "typed", "");
    }

    /// What the packages of this language are called, once the server says it.
    fn follow_packages(page: *Page, context: *Context) void {
        if (page.state.view != .dependencies) return;
        const known = &(page.data.files.client.run.dependencies orelse return);
        const words = known.value.inputHint orelse return;
        const field = context.read(page.state.fields.package) orelse return;
        if (!std.mem.eql(u8, field.data.options.placeholder, words)) page.hint_in(context, "package", "{s}", .{words});
    }

    fn show_view(page: *Page, view: panel.View) void {
        const client = page.data.files.client;
        const layout = &client.local.layout;
        page.state.view = view;
        if (view != .output) page.state.has_tests = false;
        if (layout.termOpen and !layout.zen) return;
        layout.termOpen = true;
        layout.zen = false;
        client.save_local();
    }

    /// Null if it is not of these.
    fn press_view(page: *Page, context: *Context, what: Press) ?void {
        const files = page.data.files;
        const client = files.client;
        switch (what.what) {
            .input_mode => {
                client.types = false;
                client.preferences.now.input = if (what.at == 1) .terminal else .text;
                client.choose(.input);
            },
            .clear_input => {
                page.write_in(context, "input", "");
                client.set_input("") catch {};
            },
            .send_typed => page.type_line(context, false),
            .end_typed => page.type_line(context, true),
            .install => {
                const name = page.written_in(context, "package");
                if (name.len == 0) return;
                if (!client_zig.is_package(name)) return page.say("That is not the name of a package", .{});
                client.change_dependency(name, true) catch return;
                page.write_in(context, "package", "");
            },
            .remove_package => {
                const known = &(client.run.dependencies orelse return);
                if (what.at < known.value.dependencies.len) client.change_dependency(known.value.dependencies[what.at].name, false) catch return;
            },
            .open_manifest => page.say("{s} lives in the workspace root", .{(client.run.dependencies orelse return).value.manifest orelse return}),
            .serve => {
                client.set_serving(!client.serves);
                client.ask_run(true);
            },
            .method => {
                client.http.method = @fromBackingInt(@as(@typeInfo(http_zig.Method).@"enum".tag_type, @intCast(what.at)));
            },
            .route => {
                if (what.at >= page.data.shown.routes.len) return;
                const route = &page.data.shown.routes[what.at];
                if (std.meta.stringToEnum(http_zig.Method, route.method)) |method| client.http.method = method;
                page.write_in(context, "path", route.sample);
            },
            .route_source => {
                if (what.at >= page.data.shown.routes.len) return;
                const route = page.data.shown.routes[what.at];
                page.go_to_line(context, page.keep_text(route.file) orelse return, route.line, 1, c.BLK_ENCODING_UTF8);
            },
            .send_http => client.send_http(.{
                .path = context.read(page.state.fields.path).?.text(),
                .head = context.read(page.state.fields.headers).?.text(),
                .body = context.read(page.state.fields.body).?.text(),
            }) catch |failure| page.say("The request cannot be sent: {t}", .{failure}),
            .past => {
                if (what.at >= client.http.past.items.len) return;
                const one = &client.http.past.items[what.at];
                client.http.method = one.method;
                page.write_in(context, "path", one.path);
                page.write_in(context, "headers", one.head);
                page.write_in(context, "body", one.sent);
            },
            .open_headers => page.state.has_headers = !page.state.has_headers,
            .open_answer_headers => page.state.has_answer_headers = !page.state.has_answer_headers,
            else => return null,
        }
    }

    // What opens over the window ------------------------------------------------------------------

    fn open_dialog(page: *Page, context: *Context, dialog: Dialog) void {
        const client = page.data.files.client;
        if (page.data.quick.is_open) page.close_quick(context);
        page.state.dialog = dialog;
        page.state.is_capturing = false;
        page.state.renamed_workspace = null;
        page.state.preview = null;
        switch (dialog) {
            .none => return,
            .workspaces => {
                client.list_workspaces();
                page.hint_in(context, "workspace", "name a new {s} workspace…", .{client.preferences.now.language.pack().label});
                page.write_in(context, "workspace", "");
                page.go_to_box(context, page.state.fields.workspace);
            },
            .demos => {
                page.write_in(context, "demo", "");
                page.go_to_box(context, page.state.fields.demo);
            },
            .settings => context.ask_focus(settings.part_key(page.state.settings_part)),
        }
    }

    fn close_dialog(page: *Page, context: *Context) void {
        page.state.dialog = .none;
        page.state.preview = null;
        page.state.is_capturing = false;
        page.go_to_text(context);
    }

    pub fn act_in_dialog(page: *Page, context: *Context, action: Action) void {
        defer page.settle(context);
        // Only a question asks for this key.
        if (action == .enter) return page.answer_question(context);
        if (page.state.is_capturing) {
            page.state.is_capturing = false;
        } else if (page.state.question != .none) {
            page.refuse(context);
        } else if (page.state.renamed_workspace != null) {
            page.state.renamed_workspace = null;
            page.go_to_box(context, page.state.fields.workspace);
        } else page.close_dialog(context);
    }

    /// While a leader is asked for, any key is one.
    pub fn key_in_dialog(page: *Page, context: *Context, struck: gpuzi.Struck) void {
        if (!page.state.is_capturing or struck.what != .press) return;
        var room: [12]u8 = undefined;
        const name = settings.name_of_key(struck, &room) orelse return;
        page.set_leader(name);
        page.settle(context);
    }

    fn set_leader(page: *Page, name: []const u8) void {
        const client = page.data.files.client;
        page.state.is_capturing = false;
        client.preferences.now.appearance.leader = .of(name);
        client.choose(.appearance);
    }

    pub fn over_theme(page: *Page, context: *Context, hovered: gpuzi.Hovered) void {
        const at: u8 = @intCast(hovered.tag);
        if (hovered.is_over) page.state.preview = at else if (page.state.preview == at) page.state.preview = null;
        page.settle(context);
    }

    pub fn submit_demo(page: *Page, context: *Context) void {
        const demo = dialogs.first_demo(page, context.read(page.state.fields.demo).?.text()) orelse return;
        page.open_demo(context, demo);
        page.settle(context);
    }

    fn open_demo(page: *Page, context: *Context, demo: dialogs.Found) void {
        const client = page.data.files.client;
        const kind = &demos.kinds[demo.kind];
        var file: [1]wire.File = undefined;
        const seed = kind.seed(demo.language, &file) orelse return;
        page.data.files.send(true);
        client.open_seed(&seed);
        page.show_view(if (kind.serves) .http else .output);
        page.close_dialog(context);
    }

    fn workspace_at(page: *const Page, at: u32) ?*const wire.Workspace {
        const list = if (page.data.files.client.workspaces) |*known| known.value.workspaces else return null;
        return if (at < list.len) &list[at] else null;
    }

    pub fn submit_workspace_name(page: *Page, context: *Context) void {
        defer page.settle(context);
        const at = page.state.renamed_workspace orelse return;
        page.state.renamed_workspace = null;
        const name = page.written_in(context, "workspace_name");
        // The list may have changed meanwhile, so it is the one that was asked for by its name.
        if (name.len > 0 and page.workspace_at(at) != null) page.data.files.client.rename_workspace(page.data.target, name);
        page.go_to_box(context, page.state.fields.workspace);
    }

    fn press_dialog(page: *Page, context: *Context, what: Press) void {
        const client = page.data.files.client;
        const now = &client.preferences.now;
        switch (what.what) {
            .close_dialog => page.close_dialog(context),
            .create_workspace => {
                const name = page.written_in(context, "workspace");
                if (name.len == 0) return;
                client.create_workspace(name, now.language);
                page.write_in(context, "workspace", "");
            },
            .open_workspace => {
                const one = page.workspace_at(what.at) orelse return;
                page.data.files.send(true);
                if (!std.mem.eql(u8, one.id, client.local.workspace.slice())) client.open_workspace(one.id);
                page.close_dialog(context);
            },
            .rename_workspace => {
                const one = page.workspace_at(what.at) orelse return;
                page.set_target(one.id);
                page.state.renamed_workspace = what.at;
                page.write_in(context, "workspace_name", one.name);
                page.go_to_box(context, page.state.fields.workspace_name);
            },
            .delete_workspace => {
                const one = page.workspace_at(what.at) orelse return;
                page.set_target(one.id);
                page.ask_question(context, .delete_workspace);
            },
            .open_scratch => {
                page.data.files.send(true);
                client.open_scratch();
                page.close_dialog(context);
            },
            .open_demo => page.open_demo(context, dialogs.demo_at(what.at)),
            .settings_part => page.state.settings_part = @fromBackingInt(@as(u8, @intCast(what.at))),
            .toggle => page.flip_setting(context, @fromBackingInt(@as(u8, @intCast(what.at)))),
            .format => {
                now.format = std.enums.values(@TypeOf(now.format))[what.at];
                client.choose(.format);
            },
            .template => {
                now.language = languages[what.at];
                client.choose(.language);
            },
            .theme => {
                now.appearance.theme = .of(look.palettes[what.at].id);
                client.choose(.appearance);
            },
            .font => {
                now.appearance.font = .of(page.data.fonts.list[what.at].id);
                client.choose(.appearance);
            },
            .size => page.set_size(@intCast(what.at)),
            .leader => page.set_leader(settings.leaders[what.at][0]),
            .capture => {
                page.state.is_capturing = !page.state.is_capturing;
                // The key that comes is not for the button.
                context.ask_focus(dialogs.box_key);
            },
            else => {},
        }
    }

    fn set_size(page: *Page, size: u8) void {
        const client = page.data.files.client;
        client.preferences.now.appearance.size = size;
        client.choose(.appearance);
    }

    fn flip_setting(page: *Page, context: *Context, toggle: settings.Toggle) void {
        const client = page.data.files.client;
        const now = &client.preferences.now;
        if (toggle.is_off_limits(page)) return;
        const is_on = !toggle.is_on(page);
        switch (toggle) {
            .auto_run => now.settings.autoRun = is_on,
            .auto_inspect => now.settings.autoInspect = is_on,
            .sandbox => now.settings.sandbox = is_on,
            .network => now.settings.network = is_on,
            .logs => now.logs = is_on,
            .vim => now.vim = is_on,
            .toolbar => now.chrome.toolbar = is_on,
            .status_bar => now.chrome.statusBar = is_on,
            .hide_single_tab => now.chrome.hideSingleTab = is_on,
            .zen => {
                page.close_dialog(context);
                return page.flip_layout("zen");
            },
        }
        client.choose(switch (toggle) {
            .auto_run, .auto_inspect, .sandbox, .network => .settings,
            .logs => .logs,
            .vim => .vim,
            else => .chrome,
        });
        client.news += 1;
        // The values come with the next run.
        if (toggle == .auto_inspect) client.ask_run(true);
    }

    pub fn press_glyph(page: *Page, context: *Context, line: u32) void {
        const noted = page.data.shown.overlay.at(line) orelse return;
        if (noted.probe.len == 0) return;
        page.data.files.client.toggle_probe(noted.probe) catch {};
        page.settle(context);
    }

    // The inside of a value -----------------------------------------------------------------------

    /// The one that is open closes with a second press.
    pub fn press_note(page: *Page, context: *Context, pressed: Code.Pressed) void {
        defer page.settle(context);
        const noted = page.data.shown.overlay.at(pressed.line) orelse return;
        if (pressed.note >= noted.notes.items.len) return;
        const probe = noted.notes.items[pressed.note].probe;
        const peek = &page.data.peek;
        const is_same = std.mem.eql(u8, probe, peek.probe);
        page.close_peek();
        if (is_same or probe.len == 0) return;
        peek.probe = page.data.files.gpa.dupe(u8, probe) catch return;
    }

    pub fn press_peek(page: *Page, context: *Context, what: u32) void {
        switch (what) {
            peek_zig.press_close => page.close_peek(),
            peek_zig.press_reset => page.data.peek.changed = null,
            else => page.data.peek.flip(@intCast(what - peek_zig.press_bit)),
        }
        page.settle(context);
    }

    fn close_peek(page: *Page) void {
        const peek = &page.data.peek;
        page.data.files.gpa.free(peek.probe);
        peek.probe = &.{};
        peek.changed = null;
    }

    /// It goes away with its value, and when the text changes, as its line may be another one.
    fn follow_peek(page: *Page, context: *Context) void {
        const files = page.data.files;
        const client = files.client;
        const peek = &page.data.peek;
        peek.format = client.preferences.now.format;
        peek.language = client.active_language orelse client.language();
        if (peek.probe.len > 0 and (client.run.is_stale or peek.value() == null)) page.close_peek();
        const line = if (peek.value()) |value| line: {
            const path = wire.path_of(value.path orelse files.entry(), files.entry());
            break :line if (!files.is_empty() and std.mem.eql(u8, path, files.current().path)) value.line else 0;
        } else 0;
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        if (line == code.value.state.peek_line and line == 0) return;
        code.value.state.peek_line = line;
        code.context.notify();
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
        // It ends before a press on the row is heard, so the last one stays.
        if (hovered.is_over) page.state.over_tree = hovered.tag;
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

    /// The place of a file of the session that a text says, for what has no place of its own.
    pub fn mention_in(page: *const Page, text: []const u8) ?output_zig.Mention {
        const session = &(page.data.files.client.session orelse return null);
        for (session.files.items) |*file| if (output_zig.mention_of(text, file.path)) |one| return one;
        return null;
    }

    fn press_entry(page: *Page, context: *Context, at: u32) void {
        const files = page.data.files;
        const entries = files.client.run.output.entries.items;
        if (at >= entries.len) return;
        const place = entries[at].place orelse {
            const said = page.mention_in(entries[at].text) orelse return;
            const own = page.keep_text(said.path) orelse return;
            return page.go_to_line(context, own, page.line_now(own, said.line) orelse said.line, said.column, files.encoding_of(own, .{ .diagnostic = "runtime" }));
        };
        page.state.pinned_entry = at;
        const path = page.keep_text(wire.path_of(place.path, files.entry())) orelse return;
        page.go_to_line(context, path, page.line_now(path, place.line) orelse place.line, place.column, files.encoding_of(path, .probe));
        page.mark_entry(context, at);
    }

    fn press_problem(page: *Page, context: *Context, at: u32) void {
        if (at >= page.data.shown.problems.len) return;
        const place = page.data.files.place_of(&page.data.shown.problems[at]);
        const path = page.keep_text(place.path) orelse return;
        page.go_to_line(context, path, place.line, place.column, place.encoding);
    }

    /// The text of the panel that has this tag, if it is still there.
    fn text_with(page: *const Page, tag: u28) ?[]const u8 {
        for (page.data.files.client.run.output.entries.items) |*entry| if (panel.tag_of_entry(entry) == tag) return entry.text;
        for (page.data.shown.problems) |*problem| if (panel.tag_of_problem(problem) == tag) return problem.own.message;
        return null;
    }

    pub fn point(page: *Page, context: *Context, pointed: gpuzi.Pointed) void {
        page.state.selection.point(pointed, page.text_with(pointed.tag) orelse return);
        page.state.is_selecting = pointed.what != .press or pointed.extends;
        context.notify();
    }

    pub fn copy_selected(page: *Page, context: *Context, _: Action) void {
        const selection = &page.state.selection;
        context.copy(selection.selected(selection.tag, page.text_with(selection.tag) orelse return));
    }

    fn copy_whole(page: *Page, context: *Context, text: []u8) void {
        defer page.data.gpa.free(text);
        if (text.len > 0 and !context.try_copy(text)) page.say("Too long for the clipboard", .{});
    }

    /// The line and the column go from 1, as the server says them.
    fn go_to_line(page: *Page, context: *Context, path: []const u8, line: u32, column: u32, encoding: u32) void {
        const files = page.data.files;
        files.leave_mark();
        files.open(path) catch return page.say("{s} is not in the workspace", .{path});
        files.go_to_position(line -| 1, column -| 1, encoding);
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

    fn show_in_folder(page: *Page, context: *Context, path: []const u8) void {
        const files = page.data.files;
        const place = (files.disk_path(files.gpa, path) catch return) orelse return;
        defer files.gpa.free(place);
        context.show_in_folder(place);
    }

    /// The folder of a row, or of the file that it is of.
    pub fn folder_of(page: *const Page, at: u32) []const u8 {
        const row = page.row_of(at) orelse return "";
        return if (row.is_folder) row.path else std.fs.path.dirname(row.path) orelse "";
    }

    pub fn over_drop(page: *Page, context: *Context, hovered: gpuzi.Hovered) void {
        if (hovered.is_over) page.state.over_drop = hovered.tag else if (page.state.over_drop == hovered.tag) page.state.over_drop = null;
        context.notify();
    }

    /// Files of the computer were let go over a row, or over the rest of the tree.
    pub fn drop_files(page: *Page, context: *Context, at: u32) void {
        const client = page.data.files.client;
        page.state.over_drop = null;
        client.arrivals.start(context.told_paths(), page.folder_of(at), client.sessions) catch |failure| switch (failure) {
            error.OthersAreComing => page.say("Other files are still coming in", .{}),
            else => page.say("Cannot read them: {t}", .{failure}),
        };
        page.settle(context);
    }

    /// The ones that came are in the session, and the first one is seen. Of the others it says one.
    fn take_arrivals(page: *Page, context: *Context) void {
        const files = page.data.files;
        const client = files.client;
        const arrivals = &client.arrivals;
        if (!arrivals.are_here()) return;
        defer arrivals.forget();
        // They were for the files of before.
        if (arrivals.session != client.sessions) return;
        var arena: std.heap.ArenaAllocator = .init(files.gpa);
        defer arena.deinit();
        var first: ?[]const u8 = null;
        var refused: ?*const Arrival = null;
        var why: []const u8 = "";
        var others = arrivals.left_out;
        for (arrivals.files.items) |*one| {
            const failure = one.failure orelse blk: {
                const path = std.fs.path.join(arena.allocator(), &.{ arrivals.folder, one.name() }) catch return;
                break :blk page.take_arrival(arena.allocator(), path, one.text) orelse {
                    first = first orelse path;
                    continue;
                };
            };
            if (refused == null) {
                refused = one;
                why = failure;
            } else others += 1;
        }
        client.flush();
        client.news += 1;
        if (first) |path| page.open_file(context, path);
        const one = refused orelse return;
        if (others == 0) page.say("{s} did not come in: {s}", .{ one.name(), why }) else page.say("{s} and {d} more did not come in: {s}", .{ one.name(), others, why });
    }

    /// Null if it is in the session, or why it is not.
    fn take_arrival(page: *Page, arena: std.mem.Allocator, path: []const u8, text: []const u8) ?[]const u8 {
        const session = &page.data.files.client.session.?;
        const lacks = "there is no memory for it";
        if (!paths.is_good(path)) return "its name cannot be used here";
        const all = session.paths(arena) catch return lacks;
        if (paths.conflict_of(all, path, null) != null) return "there is another one with its name";
        if (all.len >= paths.files_max) return std.fmt.comptimePrint("a project can contain at most {d} files", .{paths.files_max});
        session.create(path, text) catch return lacks;
        return null;
    }

    fn open_file(page: *Page, context: *Context, path: []const u8) void {
        const files = page.data.files;
        files.send(true);
        files.open(path) catch |failure| return page.say("Cannot open it: {t}", .{failure});
        page.state.pinned_entry = null;
        page.show_file(context);
        page.mark_entry(context, null);
    }

    /// From anywhere. A thin window has no tree, and its box makes files too.
    fn start_file(page: *Page, context: *Context) void {
        if (page.state.dialog != .none) page.close_dialog(context);
        if (page.is_tight(context)) return page.open_quick(context, .files);
        if (page.data.quick.is_open) page.close_quick(context);
        page.start_draft(context, .file, "");
    }

    fn start_draft(page: *Page, context: *Context, kind: @FieldType(Draft, "kind"), base: []const u8) void {
        const files = page.data.files;
        const is_renamed = kind == .rename or kind == .rename_folder;
        if (is_renamed and paths.is_of(files.entry(), base)) return page.say("The run starts in {s}, so it keeps its name", .{base});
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
        if (!is_renamed and page.data.shown.closed.has(own)) page.data.shown.toggle_folder(own);
        var field = context.lease(page.state.fields.draft) orelse return;
        defer field.release();
        field.value.set_text(&field.context, if (is_renamed) own else "") catch {};
        field.value.data.options.placeholder = if (kind == .folder or kind == .rename_folder) "folder" else "name.ext";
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
        const path = (if (draft.kind == .rename or draft.kind == .rename_folder or draft.base.len == 0)
            gpa.dupe(u8, text)
        else
            std.fmt.allocPrint(gpa, "{s}/{s}", .{ draft.base, text })) catch return;
        defer gpa.free(path);
        const is_done = switch (draft.kind) {
            .none => unreachable,
            .file => page.create_file(path),
            .folder => page.create_folder(std.mem.trimEnd(u8, path, "/")),
            .rename => page.rename_file(context, draft.base, path),
            .rename_folder => page.rename_folder(context, draft.base, std.mem.trimEnd(u8, path, "/")),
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
        if (paths.conflict_of(all, path, renamed)) |conflict| return page.refuse_name(path, conflict);
        if (renamed == null and all.len >= paths.files_max) {
            page.say("A project can contain at most {d} files", .{paths.files_max});
            return false;
        }
        return true;
    }

    fn refuse_name(page: *Page, path: []const u8, conflict: paths.Conflict) bool {
        switch (conflict) {
            .there => |other| page.say("{s} already exists", .{other}),
            .folder => page.say("{s} is a folder", .{path}),
            .file => |other| page.say("{s} is a file, not a folder", .{other}),
        }
        return false;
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

    pub fn count_in(page: *const Page, folder: []const u8) u32 {
        var count: u32 = 0;
        for (page.data.files.client.session.?.files.items) |*file| count += @intFromBool(paths.is_of(file.path, folder));
        return count;
    }

    fn rename_folder(page: *Page, context: *Context, path: []const u8, other: []const u8) bool {
        if (std.mem.eql(u8, path, other)) return true;
        const files = page.data.files;
        const shown = page.data.shown;
        const session = &files.client.session.?;
        // Each file has a longer path now, maybe one that cannot be.
        const is_good = paths.is_good(other) and for (session.files.items) |*file| {
            if (!paths.is_of(file.path, path)) continue;
            const own = paths.moved(files.gpa, file.path, path, other) catch break false;
            defer files.gpa.free(own);
            if (!paths.is_good(own)) break false;
        } else true;
        if (!is_good) {
            page.say("Invalid folder name", .{});
            return false;
        }
        if (paths.is_of(other, path)) {
            page.say("A folder cannot be inside of itself", .{});
            return false;
        }
        var arena: std.heap.ArenaAllocator = .init(files.gpa);
        defer arena.deinit();
        const all = session.paths(arena.allocator()) catch return false;
        if (paths.conflict_of_folder(all, shown.folders.slice(), path, other)) |conflict| return page.refuse_name(other, conflict);
        const before = page.model_of().selected()[0];
        const number = page.let_go(context);
        files.rename_folder(path, other) catch |failure| page.say("Cannot rename it: {t}", .{failure});
        for ([_]*paths.List{ &shown.folders, &shown.closed }) |list| list.move(files.gpa, path, other) catch {};
        shown.turn += 1;
        files.client.news += 1;
        page.take_back(context, number, before);
        return true;
    }

    fn delete_folder(page: *Page, context: *Context, path: []const u8) void {
        const files = page.data.files;
        const shown = page.data.shown;
        if (paths.is_of(files.entry(), path)) return;
        const before = page.model_of().selected()[0];
        const is_active = paths.is_of(files.current().path, path);
        const number = page.let_go(context);
        files.delete_folder(path) catch |failure| page.say("Cannot delete it: {t}", .{failure});
        for ([_]*paths.List{ &shown.folders, &shown.closed }) |list| list.remove_folder(files.gpa, path);
        shown.turn += 1;
        files.client.news += 1;
        files.follow() catch {};
        if (is_active) files.open(files.entry()) catch {};
        page.take_back(context, number, before);
    }

    /// It is one step of undo, as any text of another device.
    fn take_theirs(page: *Page, context: *Context) void {
        const files = page.data.files;
        const before = page.model_of().selected()[0];
        const number = page.let_go(context);
        files.client.session.?.take_theirs() catch |failure| page.say("Cannot take it: {t}", .{failure});
        files.client.run.is_stale = true;
        files.client.news += 1;
        files.follow() catch {};
        page.take_back(context, number, before);
    }

    /// The keys are for it until somebody answers: Enter says yes, as in Atomis, and Escape says no.
    fn ask_question(page: *Page, context: *Context, question: Question) void {
        page.state.question = question;
        context.ask_focus(menu_key + 33);
    }

    fn refuse(page: *Page, context: *Context) void {
        page.state.question = .none;
        if (page.state.dialog == .none) page.go_to_text(context) else page.go_to_box(context, page.state.fields.workspace);
    }

    fn answer_question(page: *Page, context: *Context) void {
        const question = page.state.question;
        page.state.question = .none;
        const client = page.data.files.client;
        switch (question) {
            .none => {},
            .delete_file => page.delete_file(context, page.data.target),
            .delete_folder => page.delete_folder(context, page.data.target),
            .clear_workspace, .load_demo => {
                const before = page.model_of().selected()[0];
                const number = page.let_go(context);
                client.session.?.reset(if (question == .load_demo) "demo" else "minimal") catch {};
                client.flush();
                client.news += 1;
                page.data.files.follow() catch {};
                page.take_back(context, number, before);
            },
            .delete_workspace => {
                client.delete_workspace(page.data.target);
                return page.go_to_box(context, page.state.fields.workspace);
            },
        }
        page.go_to_text(context);
    }

    pub fn key_in_tree(page: *Page, context: *Context, struck: gpuzi.Struck) void {
        if (struck.what == .release or page.data.draft.kind != .none) return;
        if (action_zig.is_command(struck.modifiers)) return;
        if (page.lead_with(context, struck)) return;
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
        if (struck.what == .release or action_zig.is_command(struck.modifiers)) return;
        if (page.lead_with(context, struck)) return;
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

    // The leader, and the parts of the window that have the keyboard -------------------------------

    const leader_wait_ns = 1_500 * std.time.ns_per_ms;
    const Zone = enum { text, tree, panel };

    fn zone_of(context: *const Context) Zone {
        const focus = context.focus() orelse return .text;
        return if (focus.key == tree_key) .tree else if (focus.key == panel_key) .panel else .text;
    }

    /// From the text: the leader, a key after it, or `H` and `L`. Zero is a leader with a long name.
    pub fn hear_leader(page: *Page, context: *Context, letter: u32) void {
        defer page.settle(context);
        var room: [4]u8 = undefined;
        const name = if (letter == 0) page.data.leader.name else room[0 .. std.unicode.utf8Encode(@intCast(letter), &room) catch return];
        _ = page.lead(context, name, .text);
    }

    /// The same from the tree or from the panel. False if the key is of them.
    fn lead_with(page: *Page, context: *Context, struck: gpuzi.Struck) bool {
        if (struck.what != .press) return false;
        var room: [12]u8 = undefined;
        const name = settings.name_of_key(struck, &room) orelse {
            page.end_leader(context);
            return false;
        };
        if (!page.lead(context, name, zone_of(context))) return false;
        page.settle(context);
        return true;
    }

    fn end_leader(page: *Page, context: *Context) void {
        _ = context.timers().cancel(page.state.leader_timer);
        page.state.leader_timer = .none;
        page.state.has_leader = false;
    }

    pub fn forget_leader(page: *Page, context: *Context) void {
        page.end_leader(context);
        page.settle(context);
    }

    fn lead(page: *Page, context: *Context, name: []const u8, zone: Zone) bool {
        const files = page.data.files;
        const layout = &files.client.local.layout;
        if (page.state.has_leader) {
            page.end_leader(context);
            if (name.len != 1) return false;
            switch (std.ascii.toLower(name[0])) {
                'e' => if (zone == .tree) page.hide_zone(context, "treeOpen") else page.go_to_tree(context),
                't' => if (zone == .panel and layout.termOpen) page.hide_zone(context, "termOpen") else page.go_to_panel(context),
                'h' => switch (zone) {
                    .panel => page.go_to_text(context),
                    .text => page.go_to_tree(context),
                    .tree => {},
                },
                'l' => switch (zone) {
                    .tree => page.go_to_text(context),
                    .text => page.go_to_panel(context),
                    .panel => {},
                },
                'o' => page.close_others(context),
                else => return false,
            }
            return true;
        }
        if (std.mem.eql(u8, name, files.client.preferences.now.appearance.leader.slice())) {
            page.state.has_leader = true;
            page.state.leader_timer = context.timers().after(context.on(.forget_leader), leader_wait_ns) catch .none;
            return true;
        }
        const is_next = std.mem.eql(u8, name, "L");
        if ((!is_next and !std.mem.eql(u8, name, "H")) or files.list.items.len < 2) return false;
        files.send(false);
        files.step(is_next);
        page.show_file(context);
        if (zone != .text) context.ask_focus(if (zone == .tree) tree_key else panel_key);
        return true;
    }

    fn hide_zone(page: *Page, context: *Context, comptime name: []const u8) void {
        const client = page.data.files.client;
        @field(client.local.layout, name) = false;
        client.save_local();
        page.go_to_text(context);
    }

    fn open_zone(page: *Page, comptime name: []const u8) void {
        const client = page.data.files.client;
        const layout = &client.local.layout;
        if (@field(layout, name) and !layout.zen) return;
        @field(layout, name) = true;
        layout.zen = false;
        client.save_local();
    }

    fn go_to_tree(page: *Page, context: *Context) void {
        // A thin window has no room for it.
        if (page.is_tight(context)) return page.go_to_text(context);
        page.open_zone("treeOpen");
        const path = page.data.files.current().path;
        page.state.tree_at = for (page.data.shown.tree, 0..) |row, at| {
            if (!row.is_folder and std.mem.eql(u8, row.path, path)) break @intCast(at);
        } else 0;
        page.set_box(context, null);
        context.ask_focus(tree_key);
    }

    fn go_to_panel(page: *Page, context: *Context) void {
        page.open_zone("termOpen");
        page.set_box(context, null);
        context.ask_focus(panel_key);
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
                c.BLK_VIM_REQUEST_COMMAND => is_failed = !page.command_of_vim(context, name, vim_zig.slice_of(event.text), &event),
                else => {},
            }
            if (!waits) continue;
            const still = if (page.data.files.vim) |*same| same else return;
            still.answer_shown(page.model_of(), event.request_number, is_failed, now_ms(context));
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
    fn command_of_vim(page: *Page, context: *Context, name: []const u8, text: []const u8, event: *const c.blk_vim_event) bool {
        const Known = enum { write, wall, update, quit, wq, xit, exit, qall, quitall, wqall, xall, edit, split, tabedit, Open, buffer, bnext, bprevious, bNext, bdelete, only };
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
            // The text may be of anybody, so only what a browser shows safely goes out.
            .Open => {
                if (!std.mem.startsWith(u8, rest, "https://") and !std.mem.startsWith(u8, rest, "http://")) {
                    page.say("Only http:// and https:// open here", .{});
                    return false;
                }
                context.open_link(rest);
            },
            // There is one editor, so each file is a tab of it.
            .edit, .buffer, .split, .tabedit => {
                if (rest.len == 0) {
                    page.open_quick(context, .files);
                    return true;
                }
                var room: [512]u8 = undefined;
                const is_of_keys = event.flags & c.BLK_VIM_EVENT_OF_KEYS != 0;
                const own = page.path_named(rest, &room);
                if (own == null and is_of_keys) {
                    page.say("There is no {s} in the workspace", .{rest});
                    return false;
                }
                const path = own orelse rest;
                files.leave_mark();
                if (own == null and (known == .buffer or !page.create_file(path))) return false;
                files.open(path) catch |failure| {
                    page.say("Cannot open it: {t}", .{failure});
                    return false;
                };
                if (event.flags & c.BLK_VIM_EVENT_HAS_COUNT != 0) {
                    files.go_to_position(event.count -| 1, event.column, c.BLK_ENCODING_UTF8);
                }
                page.show_file(context);
            },
        }
        return true;
    }

    /// A file of the session with the name that a text gives it: from the root, or beside the file of now.
    fn path_named(page: *const Page, name: []const u8, room: []u8) ?[]const u8 {
        const files = page.data.files;
        const session = &(files.client.session orelse return null);
        if (session.find(name)) |file| return file.path;
        const folder = std.fs.path.dirnamePosix(files.current().path) orelse "";
        for ([_][]const u8{ folder, "" }) |base| {
            var count: usize = 0;
            const parts = [_][]const u8{ base, name };
            for (parts) |part| {
                var pieces = std.mem.tokenizeScalar(u8, part, '/');
                while (pieces.next()) |piece| {
                    if (std.mem.eql(u8, piece, ".")) continue;
                    if (std.mem.eql(u8, piece, "..")) {
                        if (count == 0) return null;
                        count = std.mem.findScalarLast(u8, room[0..count], '/') orelse 0;
                        continue;
                    }
                    if (count + piece.len + 1 > room.len) return null;
                    if (count > 0) {
                        room[count] = '/';
                        count += 1;
                    }
                    @memcpy(room[count..][0..piece.len], piece);
                    count += piece.len;
                }
            }
            if (session.find(room[0..count])) |file| return file.path;
        }
        return null;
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

    pub fn go_to_box(page: *Page, context: *Context, box: gpuzi.Entity(gpuzi.TextField)) void {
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
        const text = switch (kind) {
            .name => page.name_at_cursor(&room),
            .text => page.selected_text(&room),
            else => kind.sign(),
        };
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

    /// What is selected in one line, to look for it in all the files, after the sign of that list.
    fn selected_text(page: *Page, room: *[quick_zig.bytes_max]u8) []const u8 {
        const model = page.model_of();
        const sign = quick_zig.Kind.text.sign();
        @memcpy(room[0..sign.len], sign);
        const first = model.selected()[0];
        const start = @min(first.anchor, first.cursor);
        const size = @max(first.anchor, first.cursor) - start;
        const rest = room[sign.len..];
        var count: u64 = 0;
        const text = c.blk_document_text(model.document);
        if (size > rest.len or c.blk_text_read(text, start, rest.ptr, size, &count) != c.BLK_OK) return sign;
        if (std.mem.findAny(u8, rest[0..count], "\r\n") != null) return sign;
        return room[0 .. sign.len + count];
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
        if (quick.kind == .text) {
            const files = page.data.files;
            // What was written a moment ago is searched too.
            files.send(true);
            if (files.client.session) |*session| quick.search(session.files.items, letters) catch |failure| page.say("Cannot search: {t}", .{failure});
        } else quick.fill(page.data.files, page.data.shown) catch |failure| page.say("Cannot make the list: {t}", .{failure});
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
        if (is_other or quick.kind == .project_symbols or quick.kind == .text) page.fill_quick(text) else quick.ask(text);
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
        const runs = action_zig.is_primary(context.modifiers());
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
                // What is typed takes its place.
                field.value.act(&field.context, .select_all);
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
            .later => {
                _ = context.timers().after(context.on(.tick_work), hints_zig.wait_ns) catch work.cancel();
                return;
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
        if (page.corner(context) == .alone) {
            const fill = if (client.session == null) look.now.p.base else if (layout.zen) look.now.editor else look.now.p.mantle;
            try top_zig.add_line(context, builder, fill);
        }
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
        const has_state = !layout.zen and client.preferences.now.chrome.statusBar;
        if (has_state) try bars.add_state(page, context, builder) else try bars.add_vim_alone(page, builder);
        if (layout.zen) try bars.add_pill(page, context, builder);
        switch (page.state.menu) {
            .none, .method => {},
            .tree => try tree.add_menu(page, context, builder),
            .file => try tree.add_file_menu(page, context, builder),
            .panel => {
                const size = context.size_of(page_key) orelse .{ 1000, 700 };
                const own = context.size_of(panel_key) orelse .{ 340, 260 };
                const high = 368;
                const top: f32 = if (is_below) @max(size[1] - own[1] - 28 - high, 8) else if (top_zig.is_ours(context)) top_zig.line_height else 38;
                try panel.add_menu(page, context, builder, page.is_narrow(context), .{ .right = .{ .points = 10 }, .top = .{ .points = top } });
            },
        }
        switch (page.state.dialog) {
            .none => {},
            .workspaces => try dialogs.add_workspaces(page, context, builder),
            .demos => try dialogs.add_demos(page, context, builder),
            .settings => try settings.describe(page, context, builder),
        }
        if (page.data.quick.is_open) try page.data.quick.describe(context, builder, page.state.fields.quick.view());
        if (page.state.question != .none) try page.add_question(context, builder);
        builder.close();
    }

    fn add_editor(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        const layout = &page.data.files.client.local.layout;
        var style = ui_zig.fills;
        if (layout.zen) {
            // The line of the buttons of a Mac is as high.
            style.padding = .{ .top = if (top_zig.taken(context) > 0) 0 else 40 };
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
        var other_room: [100]u8 = undefined;
        const words: struct { []const u8, []const u8, []const u8 } = switch (page.state.question) {
            .none => return,
            .delete_file => .{
                std.fmt.bufPrint(&room, "Delete src/{s}?", .{page.data.target}) catch "Delete the file?",
                "The file is removed from the workspace. This cannot be undone.",
                "Delete file",
            },
            .delete_folder => .{
                std.fmt.bufPrint(&room, "Delete src/{s}?", .{page.data.target}) catch "Delete the folder?",
                switch (page.count_in(page.data.target)) {
                    1 => "Its file is removed from the workspace. This cannot be undone.",
                    else => |count| std.fmt.bufPrint(&other_room, "Its {d} files are removed from the workspace. This cannot be undone.", .{count}) catch unreachable,
                },
                "Delete folder",
            },
            .clear_workspace => .{ "Clear the workspace?", "Every file is removed, and only an empty entry file stays. This cannot be undone.", "Clear workspace" },
            .delete_workspace => .{
                for (0..1000) |at| {
                    const one = page.workspace_at(@intCast(at)) orelse break "Delete this workspace?";
                    if (std.mem.eql(u8, one.id, page.data.target)) break std.fmt.bufPrint(&room, "Delete “{s}”?", .{one.name}) catch "Delete this workspace?";
                } else "Delete this workspace?",
                "The workspace and every file in it are deleted. This cannot be undone.",
                "Delete workspace",
            },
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
            .keys = &.{
                .takes_focus = true,
                .skips_tab = true,
                .groups_tabs = true,
                .answers = context.answers(Action, &.{ .escape, .enter }, .act_in_dialog),
            },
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
        const session = &(client.session orelse return .{ "", false });
        if (session.made.value.degraded_by("workspace")) |why| return .{ why, true };
        const language = files.current().language orelse return .{ "", false };
        return .{ session.made.value.has_no_server(language) orelse "", false };
    }
};
