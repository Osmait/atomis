//! The settings, in the four parts of Atomis: how things run, the editor, how it looks, and the key
//! that goes before others.
const std = @import("std");
const action_zig = @import("action.zig");
const gpuzi = @import("gpuzi");
const dialogs = @import("dialogs.zig");
const fonts_zig = @import("fonts.zig");
const icons = @import("icons.zig");
const look = @import("look.zig");
const preferences = @import("preferences.zig");
const ui = @import("ui.zig");
const values = @import("values.zig");
const page_zig = @import("page.zig");
const languages = @import("language.zig").all;
const Page = page_zig.Page;
const Press = page_zig.Press;
const Context = gpuzi.Context(Page);

const settings_key: u64 = 50 << 32;
const choice_key: u64 = 51 << 32;
const theme_key: u64 = 52 << 32;
const font_key: u64 = 53 << 32;

pub const Part = enum(u8) {
    run,
    editor,
    appearance,
    keyboard,

    fn label(part: Part) []const u8 {
        return switch (part) {
            .run => "Run",
            .editor => "Editor",
            .appearance => "Appearance",
            .keyboard => "Keyboard",
        };
    }

    fn icon(part: Part) icons.Icon {
        return switch (part) {
            .run => .play,
            .editor => .code,
            .appearance => .palette,
            .keyboard => .keyboard,
        };
    }
};

pub fn part_key(part: Part) u64 {
    return settings_key + 1 + @backingInt(part);
}

/// Something that is on or off.
pub const Toggle = enum(u8) {
    auto_run,
    auto_inspect,
    sandbox,
    network,
    logs,
    vim,
    toolbar,
    status_bar,
    hide_single_tab,
    zen,

    fn part(toggle: Toggle) Part {
        return switch (toggle) {
            .auto_run, .auto_inspect, .sandbox, .network => .run,
            .logs, .vim => .editor,
            .toolbar, .status_bar, .hide_single_tab, .zen => .appearance,
        };
    }

    fn label(toggle: Toggle) []const u8 {
        return switch (toggle) {
            .auto_run => "Auto Run",
            .auto_inspect => "Auto Inspect",
            .sandbox => "Sandbox",
            .network => "Allow network",
            .logs => "Inline logs",
            .vim => "Vim Mode",
            .toolbar => "Toolbar",
            .status_bar => "Status bar",
            .hide_single_tab => "Hide tabs for one file",
            .zen => "Zen Mode",
        };
    }

    fn hint(toggle: Toggle, page: *const Page) []const u8 {
        const client = page.data.files.client;
        const support = client.session.?.made.value.sandboxSupport;
        const is_known = !std.mem.eql(u8, support, "unsupported");
        return switch (toggle) {
            .auto_run => "runs when you stop typing",
            .auto_inspect => "inline values",
            .sandbox => if (!is_known) "needs Linux 6.7+ with Landlock" else if (std.mem.eql(u8, support, "files")) "workspace-only files" else "workspace-only files · no TCP",
            .network => if (!is_known) "your code already runs unconfined here" else if (client.preferences.now.settings.sandbox) "your code may call out; files stay confined" else "sandbox off — the network is already open",
            .logs => "log output next to its line",
            .vim => "",
            .toolbar => "tabs, auto, settings and Run",
            .status_bar => "mode, workspace and cursor along the bottom",
            .hide_single_tab => "the strip appears once a second file opens",
            .zen => action_zig.shown("Ctrl+."),
        };
    }

    pub fn is_on(toggle: Toggle, page: *const Page) bool {
        const client = page.data.files.client;
        const now = &client.preferences.now;
        return switch (toggle) {
            .auto_run => now.settings.autoRun,
            .auto_inspect => now.settings.autoInspect,
            .sandbox => now.settings.sandbox,
            .network => now.settings.network,
            .logs => now.logs,
            .vim => now.vim,
            .toolbar => now.chrome.toolbar,
            .status_bar => now.chrome.statusBar,
            .hide_single_tab => now.chrome.hideSingleTab,
            .zen => client.local.layout.zen,
        };
    }

    pub fn is_off_limits(toggle: Toggle, page: *const Page) bool {
        const client = page.data.files.client;
        const is_known = !std.mem.eql(u8, client.session.?.made.value.sandboxSupport, "unsupported");
        return switch (toggle) {
            .auto_run => page.cannot_run() != null,
            .sandbox => !is_known,
            .network => is_known and !client.preferences.now.settings.sandbox,
            .hide_single_tab => !client.preferences.now.chrome.toolbar,
            else => false,
        };
    }
};

/// The leaders that one press chooses. Any other key can be it too.
pub const leaders = [_][2][]const u8{ .{ " ", "Space" }, .{ ",", "Comma ," }, .{ "\\", "Backslash \\" } };

/// The name that a browser has for a key, which is what the preferences keep. Null for one that cannot
/// be the leader.
pub fn name_of_key(struck: gpuzi.Struck, room: *[12]u8) ?[]const u8 {
    const named = [_][2][]const u8{
        .{ "tab", "Tab" },            .{ "enter", "Enter" }, .{ "backspace", "Backspace" }, .{ "delete", "Delete" },
        .{ "insert", "Insert" },      .{ "home", "Home" },   .{ "end", "End" },             .{ "page_up", "PageUp" },
        .{ "page_down", "PageDown" }, .{ "up", "ArrowUp" },  .{ "down", "ArrowDown" },      .{ "left", "ArrowLeft" },
        .{ "right", "ArrowRight" },   .{ "space", " " },
    };
    inline for (named) |one| if (struck.symbol == gpuzi.testing.stroke(one[0]).symbol) return one[1];
    inline for (1..13) |number| {
        const name = std.fmt.comptimePrint("f{d}", .{number});
        if (struck.symbol == gpuzi.testing.stroke(name).symbol) return std.fmt.bufPrint(room, "F{d}", .{number}) catch null;
    }
    const code: u32 = @backingInt(struck.symbol);
    // From 0xFF00 they are not letters: Escape, Shift and the like, which cannot be it.
    if (code <= ' ' or code == 127 or (code >= 0xFF00 and code <= 0xFFFF) or code > 0x10FFFF) return null;
    const count = std.unicode.utf8Encode(@intCast(code), room) catch return null;
    if (count == 1 and struck.modifiers.shift) room[0] = std.ascii.toUpper(room[0]);
    return if (preferences.is_leader(room[0..count])) room[0..count] else null;
}

fn open_section(builder: *gpuzi.Builder, words: []const u8, is_first: bool) !void {
    if (!is_first) try builder.leaf(.{ .fill = look.now.p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    try builder.open(.{ .style = .{ .padding = ui.edges(14, 16), .gap = 11, .shrink = 0 } });
    try ui.text(builder, words, look.words(11, look.now.p.overlay));
}

const grid: gpuzi.Style = .{ .direction = .row, .wrap = true, .gap = 6 };
const card: gpuzi.Length = .{ .points = 144 };

pub fn describe(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    try dialogs.open_box(context, builder, "Settings", 482, 84);
    var top = ui.row(10, ui.edges(12, 16));
    top.shrink = 0;
    try builder.open(.{ .style = top });
    try icons.add(builder, .settings, 15, p.overlay);
    try ui.text(builder, "Settings", look.words(13, p.text));
    try ui.space(builder);
    try ui.icon_button(page, context, builder, .{ .key = settings_key, .icon = .x, .tip = "Close" }, context.on_with(.press, Press{ .what = .close_dialog }));
    builder.close();
    try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    try builder.open(.{ .style = .{ .direction = .row, .gap = 2, .padding = ui.edges(0, 10), .shrink = 0 } });
    for (std.enums.values(Part)) |part| {
        const is_on = page.state.settings_part == part;
        const key = part_key(part);
        try builder.open(.{
            .key = key,
            .pointer = .pointer,
            .on_click = context.on_with(.press, Press{ .what = .settings_part, .at = @backingInt(part) }),
            .keys = &.{ .takes_focus = true },
        });
        try builder.say(.{ .role = .tab, .name = part.label(), .states = .{ .is_chosen = is_on } });
        try builder.open(.{ .style = ui.row(6, ui.edges(9, 11)) });
        const color = if (is_on or builder.has_focus(key)) p.text else p.overlay;
        try icons.add(builder, part.icon(), 13, color);
        try ui.text(builder, part.label(), look.words(12, color));
        builder.close();
        try builder.leaf(.{ .fill = if (is_on) p.mauve else .transparent, .style = .{ .height = .{ .points = 2 } } });
        builder.close();
    }
    builder.close();
    try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    try builder.open(.{
        .key = settings_key + 16 + @backingInt(page.state.settings_part),
        .scroll = &.{ .thumb = p.surface1 },
        .style = .{ .shrink = 1, .min_height = .{ .points = 0 } },
    });
    switch (page.state.settings_part) {
        .run => try add_run(page, context, builder),
        .editor => try add_editor(page, context, builder),
        .appearance => try add_appearance(page, context, builder),
        .keyboard => try add_keyboard(page, context, builder),
    }
    builder.close();
    dialogs.close_box(builder);
}

fn add_toggles(page: *const Page, context: *const Context, builder: *gpuzi.Builder, part: Part) !void {
    const p = &look.now.p;
    for (std.enums.values(Toggle)) |toggle| {
        if (toggle.part() != part) continue;
        const key = settings_key + 32 + @backingInt(toggle);
        const is_on = toggle.is_on(page);
        const is_off_limits = toggle.is_off_limits(page);
        var style = ui.row(12, .all(0));
        style.shrink = 0;
        try builder.open(.{
            .key = key,
            .opacity = if (is_off_limits) 0.5 else 1,
            .pointer = if (is_off_limits) .default else .pointer,
            .on_click = if (is_off_limits) null else context.on_with(.press, Press{ .what = .toggle, .at = @backingInt(toggle) }),
            .style = style,
            .keys = &.{ .takes_focus = !is_off_limits },
        });
        try builder.say(.{ .role = .switch_, .name = toggle.label(), .states = .{ .is_checked = is_on, .is_disabled = is_off_limits } });
        try ui.text(builder, toggle.label(), look.words(12.5, if (builder.has_focus(key)) p.mauve else p.text));
        try ui.text_that_fills(builder, toggle.hint(page), look.words(11, p.dim));
        try builder.open(.{
            .fill = if (is_on) p.mauve else p.surface1,
            .radius = 9,
            .style = .{ .width = .{ .points = 32 }, .height = .{ .points = 18 }, .shrink = 0, .padding = .{ .left = if (is_on) 16 else 2, .top = 2 } },
        });
        try builder.leaf(.{ .fill = if (is_on) p.base else p.text, .radius = 7, .style = .{ .width = .{ .points = 14 }, .height = .{ .points = 14 } } });
        builder.close();
        builder.close();
    }
}

fn add_run(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    try open_section(builder, "BEHAVIOUR", true);
    try add_toggles(page, context, builder, .run);
    builder.close();
    try open_section(builder, "INLINE VALUES", false);
    try builder.open(.{ .style = grid });
    for (std.enums.values(values.Format)) |format| try ui.pill(builder, .{
        .key = choice_key + @backingInt(format),
        .label = @tagName(format),
        .is_on = page.data.files.client.preferences.now.format == format,
    }, context.on_with(.press, Press{ .what = .format, .at = @backingInt(format) }));
    builder.close();
    builder.close();
}

fn add_editor(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const now = &page.data.files.client.preferences.now;
    try open_section(builder, "DEFAULT TEMPLATE", true);
    try ui.hint(builder, "Used for new scratch sessions and named workspaces. Existing files stay unchanged.");
    try builder.open(.{ .style = grid });
    for (languages) |language| {
        const pack = language.pack();
        const is_on = now.language == language;
        try ui.open_choice(builder, .{ .key = choice_key + 16 + @backingInt(language), .label = pack.label, .is_on = is_on, .padding = ui.edges(12, 8), .width = card }, context.on_with(.press, Press{ .what = .template, .at = @backingInt(language) }));
        try ui.text_that_fills(builder, pack.label, look.words_in(.bold, 12, if (is_on) p.text else p.subtext));
        try ui.text(builder, pack.entry, look.words(10.5, p.dim));
        builder.close();
    }
    builder.close();
    builder.close();
    try open_section(builder, "EDITOR", false);
    try add_toggles(page, context, builder, .editor);
    builder.close();
}

fn add_appearance(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const own = &page.data.files.client.preferences.now.appearance;
    try open_section(builder, "THEME", true);
    try add_preview(builder);
    try builder.open(.{ .style = grid });
    for (&look.palettes, 0..) |*palette, index| {
        const is_on = std.mem.eql(u8, palette.id, own.theme.slice());
        const key = theme_key + index;
        const what: ui.Pill = .{ .key = key, .label = palette.label, .is_on = is_on, .padding = ui.edges(7, 9), .width = card };
        try builder.open(.{ .key = key + (1 << 16), .keys = &.{ .on_inside = context.on_hover(.over_theme, @intCast(index)) } });
        try ui.open_choice(builder, what, context.on_with(.press, Press{ .what = .theme, .at = @intCast(index) }));
        try builder.open(.{ .radius = 3, .clips = true, .border_width = 1, .border_color = p.surface1, .style = .{ .direction = .row, .width = .{ .points = 30 }, .height = .{ .points = 14 }, .shrink = 0 } });
        for ([_]gpuzi.Color{ palette.surface, palette.mauve, palette.green, palette.peach }) |color| {
            try builder.leaf(.{ .fill = color, .style = .{ .grow = 1, .basis = .{ .points = 0 } } });
        }
        builder.close();
        try ui.text_that_fills(builder, palette.label, look.words(12, if (is_on) p.text else p.overlay));
        builder.close();
        builder.close();
    }
    builder.close();
    builder.close();

    try open_section(builder, "TYPOGRAPHY", false);
    try builder.open(.{ .style = grid });
    const fonts = page.data.fonts;
    for (fonts.list, 0..) |*font, index| {
        const is_on = std.mem.eql(u8, font.id, own.font.slice());
        try ui.open_choice(builder, .{ .key = font_key + index, .label = font.label, .is_on = is_on, .padding = ui.edges(6, 10), .width = card }, context.on_with(.press, Press{ .what = .font, .at = @intCast(index) }));
        var style = look.words(12, if (is_on) p.text else p.overlay);
        style.family = @intCast(index * look.faces);
        try ui.text_that_fills(builder, font.label, style);
        builder.close();
    }
    builder.close();
    var room: [80]u8 = undefined;
    const missing = fonts_zig.most - fonts.list.len;
    if (missing > 0) try ui.hint(builder, std.fmt.bufPrint(&room, "{d} more fonts that Atomis knows are not installed here.", .{missing}) catch "");
    try builder.open(.{ .style = grid });
    for (preferences.font_sizes, 0..) |size, index| {
        try ui.pill(builder, .{ .key = font_key + 64 + index, .label = std.fmt.bufPrint(&room, "{d}", .{size}) catch "", .is_on = own.size == size, .padding = ui.edges(3, 9) }, context.on_with(.press, Press{ .what = .size, .at = size }));
    }
    builder.close();
    builder.close();

    try open_section(builder, "WINDOW", false);
    try add_toggles(page, context, builder, .appearance);
    builder.close();
}

/// A small editor with the colours of the theme that is on the screen.
fn add_preview(builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    try builder.open(.{ .fill = p.base, .radius = 6, .border_width = 1, .border_color = p.surface0, .clips = true, .style = .{ .direction = .row, .padding = .all(5), .gap = 5, .shrink = 0 } });
    try builder.open(.{ .fill = p.mantle, .radius = 3, .style = .{ .width = .{ .points = 42 }, .padding = ui.edges(7, 6), .gap = 6, .shrink = 0 } });
    for ([_]struct { f32, gpuzi.Color }{ .{ 30, p.surface1 }, .{ 22, p.surface0 }, .{ 17, p.surface0 } }) |bar| {
        try builder.leaf(.{ .fill = bar[1], .radius = 2, .style = .{ .width = .{ .points = bar[0] }, .height = .{ .points = 5 } } });
    }
    builder.close();
    var style = ui.fills;
    style.min_height = .auto;
    style.padding = ui.edges(8, 9);
    style.gap = 5;
    try builder.open(.{ .fill = p.surface, .radius = 3, .style = style });
    const rows = [_][]const struct { []const u8, gpuzi.Color, look.Face }{
        &.{ .{ "1", p.dim, .plain }, .{ "const", p.mauve, .bold }, .{ "std", p.text, .plain }, .{ "=", p.sky, .plain }, .{ "@import", p.peach, .plain }, .{ "\"std\"", p.green, .plain } },
        &.{ .{ "2", p.dim, .plain }, .{ "fn", p.mauve, .bold }, .{ "main", p.blue, .plain }, .{ "!void", p.yellow, .plain } },
        &.{ .{ "3", p.dim, .plain }, .{ "// inline values", p.overlay_dim, .italic }, .{ "42", p.teal, .plain } },
        &.{ .{ "4", p.dim, .plain }, .{ "error", p.red, .plain }, .{ "warn", p.yellow, .plain }, .{ "ok", p.subtext, .plain } },
    };
    for (rows) |row| {
        try builder.open(.{ .style = .{ .direction = .row, .gap = 7 } });
        for (row) |part| try ui.text(builder, part[0], look.words_in(part[2], 10, part[1]));
        builder.close();
    }
    builder.close();
    builder.close();
}

fn add_keyboard(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const leader = page.data.files.client.preferences.now.appearance.leader;
    const now = leader.slice();
    try open_section(builder, "LEADER KEY", true);
    var room: [64]u8 = undefined;
    const name = if (std.mem.eql(u8, now, " ")) "Space" else now;
    const label = if (page.state.is_capturing) "Press any key…" else std.fmt.bufPrint(&room, "Leader is {s}", .{name}) catch "";
    try builder.open(.{ .style = ui.row(10, .all(0)) });
    try ui.pill(builder, .{ .key = settings_key + 60, .label = label, .is_on = page.state.is_capturing, .padding = ui.edges(7, 12) }, context.on_with(.press, Press{ .what = .capture }));
    if (page.state.is_capturing) try ui.text(builder, "Esc to keep the current one", look.words(11, p.dim));
    builder.close();
    try builder.open(.{ .style = grid });
    for (leaders, 0..) |one, index| try ui.pill(builder, .{
        .key = settings_key + 61 + index,
        .label = one[1],
        .is_on = std.mem.eql(u8, one[0], now),
    }, context.on_with(.press, Press{ .what = .leader, .at = @intCast(index) }));
    builder.close();
    try ui.hint(builder, "leader+e tree · leader+t terminal · leader+h/l switches panel · leader+o closes the other tabs · Shift+H/L cycles tabs · j/k navigate");
    builder.close();
}

test "the name of a key is the one of a browser" {
    var room: [12]u8 = undefined;
    const Case = struct { []const u8, ?[]const u8 };
    inline for ([_]Case{ .{ "space", " " }, .{ "f5", "F5" }, .{ ",", "," }, .{ "tab", "Tab" }, .{ "escape", null } }) |one| {
        const struck: gpuzi.Struck = .{ .symbol = gpuzi.testing.stroke(one[0]).symbol, .place = 0, .modifiers = .{}, .what = .press };
        const name = name_of_key(struck, &room);
        if (one[1]) |expected| try std.testing.expectEqualStrings(expected, name.?) else try std.testing.expectEqual(null, name);
    }
}
