//! The views of the panel that change how the program runs: what it reads, its packages, and the calls
//! to it while it serves. The line where somebody types for the program is here too.
const std = @import("std");
const gpuzi = @import("gpuzi");
const client_zig = @import("client.zig");
const http_zig = @import("http.zig");
const icons = @import("icons.zig");
const look = @import("look.zig");
const ui = @import("ui.zig");
const page_zig = @import("page.zig");
const Action = @import("action.zig").Action;
const Page = page_zig.Page;
const Press = page_zig.Press;
const Context = gpuzi.Context(Page);

const input_key: u64 = 20 << 32;
const deps_key: u64 = 21 << 32;
const http_key: u64 = 22 << 32;
const route_key: u64 = 23 << 32;
const source_key: u64 = 24 << 32;
const past_key: u64 = 25 << 32;
const line_key: u64 = 26 << 32;
const deps_max = 200;

pub fn open_view(builder: *gpuzi.Builder, key: u64) !void {
    var style = ui.fills;
    style.padding = ui.edges(10, 12);
    style.gap = 8;
    try builder.open(.{ .key = key, .scroll = &.{ .thumb = look.now.p.surface1 }, .style = style });
}

/// "3 lines", with a last one that has no end.
pub fn lines_label(room: []u8, text: []const u8) []const u8 {
    if (text.len == 0) return "empty";
    const count = std.mem.countScalar(u8, text, '\n') + @intFromBool(text[text.len - 1] != '\n');
    return std.fmt.bufPrint(room, "{d} line{s}", .{ count, if (count == 1) "" else "s" }) catch "";
}

pub fn size_label(room: []u8, bytes: usize) []const u8 {
    if (bytes < 1024) return std.fmt.bufPrint(room, "{d} B", .{bytes}) catch "";
    return std.fmt.bufPrint(room, "{d:.1} KiB", .{@as(f64, @floatFromInt(bytes)) / 1024}) catch "";
}

// Input -------------------------------------------------------------------------------------------

pub fn add_input(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const client = page.data.files.client;
    const is_typed = client.preferences.now.input == .terminal;
    const text = client.input.items;
    const is_large = text.len > client_zig.input_max;
    try open_view(builder, input_key);
    try builder.open(.{ .style = .{ .direction = .row, .shrink = 0, .gap = 4 } });
    try ui.pill(builder, .{ .key = input_key + 1, .label = "This text", .is_on = !is_typed, .role = .radio_button, .padding = ui.edges(4, 10), .size = 11.5 }, context.on_with(.press, Press{ .what = .input_mode, .at = 0 }));
    try ui.pill(builder, .{ .key = input_key + 2, .label = "Typed in the terminal", .is_on = is_typed, .role = .radio_button, .padding = ui.edges(4, 10), .size = 11.5 }, context.on_with(.press, Press{ .what = .input_mode, .at = 1 }));
    builder.close();
    try ui.hint(builder, if (is_typed)
        "Run waits for what you type under the output, Enter by Enter; Ctrl+D ends it. Auto Run still reads this text — it restarts the program at every edit."
    else
        "Every run reads this on standard input — input(), scanf, read_line, bufio.Scanner… — then end of file.");
    try builder.leaf(.{ .style = .{ .grow = 1, .shrink = 0, .min_height = .{ .points = 96 }, .basis = .{ .points = 96 } }, .view = page.state.fields.input.view() });
    try builder.open(.{ .style = ui.row(12, .all(0)) });
    var room: [40]u8 = undefined;
    try ui.text(builder, lines_label(&room, text), look.words(11, p.dim));
    var both: [64]u8 = undefined;
    const size = std.fmt.bufPrint(&both, "{s} / 512 KiB", .{size_label(&room, text.len)}) catch "";
    try ui.text(builder, size, look.words(11, if (is_large) p.red else p.dim));
    try ui.space(builder);
    if (text.len > 0) try ui.link(builder, input_key + 3, "Clear", look.words(11, p.subtext), context.on_with(.press, Press{ .what = .clear_input }));
    builder.close();
    if (is_large) try builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{
        .bytes = "Too large to send: runs keep reading the last input that fit.",
        .style = look.wrapped(look.words(11.5, p.red)),
    } });
    builder.close();
}

/// Under the output, while the program waits for somebody.
pub fn add_typed(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    var style = ui.row(8, ui.edges(6, 12));
    style.shrink = 0;
    // `ctrl+d` is the end of the input here, as in a terminal.
    const answers = context.answers(Action, &.{ .next_match, .escape }, .act_in_typed);
    try builder.open(.{ .fill = p.mantle, .style = style, .keys = &.{ .answers = answers } });
    try ui.text(builder, "stdin ›", look.words(12, p.mauve));
    var own = ui.fills;
    own.min_height = .auto;
    try builder.leaf(.{ .style = own, .view = page.state.fields.typed.view() });
    try ui.pill(builder, .{ .key = input_key + 8, .label = "Send", .is_on = false, .padding = ui.edges(2, 8), .size = 11.5 }, context.on_with(.press, Press{ .what = .send_typed }));
    try ui.pill(builder, .{ .key = input_key + 9, .label = "EOF", .is_on = false, .padding = ui.edges(2, 8), .size = 11.5 }, context.on_with(.press, Press{ .what = .end_typed }));
    builder.close();
}

// Packages ----------------------------------------------------------------------------------------

pub fn add_dependencies(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const client = page.data.files.client;
    const own = client.language();
    try open_view(builder, deps_key);
    const known = if (client.run.dependencies) |*one| &one.value else null;
    if (known == null or !known.?.supported) {
        var room: [120]u8 = undefined;
        try ui.hint(builder, if (known == null) "asking the server…" else std.fmt.bufPrint(&room, "{s} has no package manager Atomis drives yet — dependencies stay manual here.", .{own.pack().label}) catch "");
        return builder.close();
    }
    const catalog = known.?;
    const state = if (client.run.dependency_state) |*one| one.value.state else .idle;
    const is_busy = state == .installing or state == .removing;
    try builder.open(.{ .style = ui.row(6, .all(0)) });
    var fills = ui.fills;
    fills.min_height = .auto;
    try builder.leaf(.{ .style = fills, .opacity = if (is_busy) 0.5 else 1, .view = page.state.fields.package.view() });
    try ui.word_button(builder, deps_key + 1, if (state == .installing) "⟳ installing" else "install", .main, if (is_busy) null else context.on_with(.press, Press{ .what = .install }));
    builder.close();
    var room: [300]u8 = undefined;
    const is_confined = client.preferences.now.settings.sandbox;
    try ui.hint(builder, std.fmt.bufPrint(&room, "{s}{s}", .{
        if (is_confined) "Installing is the only step allowed online, and only over HTTPS from inside the sandbox." else "Sandbox off: the installer runs with your permissions.",
        if (catalog.runsUntrustedCode) " This manager runs the package's own install scripts." else "",
    }) catch "");
    if (client.run.dependency_state) |*one| if (one.value.@"error") |failure| {
        try builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{ .bytes = failure, .style = look.wrapped(look.words(11, p.red)) } });
    };
    const list = catalog.dependencies[0..@min(catalog.dependencies.len, deps_max)];
    try builder.open(.{ .style = .{ .gap = 2, .shrink = 0 } });
    for (list, 0..) |*one, index| {
        try builder.open(.{ .key = deps_key + 16 + index * 2, .radius = 5, .hovered_fill = look.now.surface0_dim, .style = ui.row(8, ui.edges(3, 6)) });
        try ui.text_that_fills(builder, one.name, look.words(12.5, p.text));
        const version = std.fmt.bufPrint(&room, "{s}{s}", .{ one.version, if (one.indirect orelse false) " indirect" else "" }) catch "";
        try ui.text(builder, version, look.words(11, p.dim));
        var name: [260]u8 = undefined;
        try builder.open(.{
            .key = deps_key + 17 + index * 2,
            .pointer = if (is_busy) .default else .pointer,
            .on_click = if (is_busy) null else context.on_with(.press, Press{ .what = .remove_package, .at = @intCast(index) }),
            .style = .{ .padding = .all(2), .shrink = 0 },
        });
        try builder.say(.{ .role = .button, .name = std.fmt.bufPrint(&name, "Remove {s}", .{one.name}) catch "Remove" });
        try icons.add(builder, .trash_2, 13, p.overlay);
        builder.close();
        builder.close();
    }
    if (list.len == 0 and !is_busy) {
        const text = if (catalog.manifest) |manifest| std.fmt.bufPrint(&room, "no dependencies yet — they live in {s}", .{manifest}) catch "" else "no dependencies yet";
        try builder.leaf(.{ .text = .{ .bytes = text, .style = look.wrapped(look.words(12, p.dim)) } });
    }
    builder.close();
    const said = client.run.dependency_lines.items;
    if (said.len > 0) {
        try builder.open(.{
            .key = deps_key + 2,
            .fill = p.surface,
            .radius = 6,
            .scroll = &.{ .thumb = p.surface1 },
            .style = .{ .max_height = .{ .points = 160 }, .shrink = 0, .padding = .all(8) },
        });
        for (said) |line| try builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{
            .bytes = std.mem.trimEnd(u8, line, "\r\n"),
            .style = look.wrapped(look.words(11, p.subtext)),
        } });
        builder.close();
    }
    if (catalog.manifest) |manifest| {
        try ui.link(builder, deps_key + 3, std.fmt.bufPrint(&room, "open {s}", .{manifest}) catch "", look.words(11, p.overlay), context.on_with(.press, Press{ .what = .open_manifest }));
    }
    builder.close();
}

// HTTP --------------------------------------------------------------------------------------------

fn color_of_method(method: []const u8) gpuzi.Color {
    const p = &look.now.p;
    const Known = enum { GET, POST, PUT, PATCH, DELETE };
    return switch (std.meta.stringToEnum(Known, method) orelse return p.subtext) {
        .GET => p.green,
        .POST => p.yellow,
        .PUT, .PATCH => p.peach,
        .DELETE => p.red,
    };
}

fn color_of_status(status: ?u16) gpuzi.Color {
    const p = &look.now.p;
    const own = status orelse return p.red;
    return if (own < 300) p.green else if (own < 400) p.yellow else if (own < 500) p.peach else p.red;
}

pub fn add_http(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const client = page.data.files.client;
    const http = &client.http;
    const port = client.session.?.made.value.httpPort;
    var room: [400]u8 = undefined;
    try open_view(builder, http_key);
    var line = ui.row(8, .all(0));
    line.shrink = 0;
    try builder.open(.{ .style = line });
    try add_check(builder, http_key + 1, "Run as a server", client.serves, context.on_with(.press, Press{ .what = .serve }));
    try ui.space(builder);
    const state = if (!client.serves) "off" else if (client.is_serving()) std.fmt.bufPrint(&room, "● serving on PORT {d}", .{port}) catch "" else "starting…";
    try ui.text(builder, state, look.words(11, if (client.is_serving()) p.green else p.dim));
    builder.close();
    try ui.hint(builder, if (client.serves)
        std.fmt.bufPrint(&room, "The program keeps running and listens on PORT ({d}) — read it from the environment. An edit restarts it; 15 minutes without a request stops it.", .{port}) catch ""
    else
        "Turn it on to keep the program running as a server on PORT and call it from here.");
    try add_routes(page, context, builder);

    try builder.open(.{ .style = line });
    try builder.open(.{
        .key = http_key + 2,
        .fill = p.surface,
        .radius = 6,
        .border_width = 1,
        .border_color = p.surface0,
        .pointer = .pointer,
        .on_click = context.on_with(.press, Press{ .what = .menu, .at = @backingInt(page_zig.Menu.method) }),
        .style = ui.row(6, ui.edges(6, 9)),
        .keys = &.{ .takes_focus = true },
    });
    try builder.say(.{ .role = .menu_button, .name = "Method" });
    try ui.text(builder, @tagName(http.method), look.words(12, color_of_method(@tagName(http.method))));
    try icons.add(builder, .chevron_down, 11, p.dim);
    if (page.state.menu == .method) {
        try ui.open_menu(builder, .{ .left = .{ .points = 0 }, .top = .{ .percent = 100 } }, context.on_with(.press, Press{ .what = .close_menu }));
        for (std.enums.values(http_zig.Method)) |method| try ui.menu_item(builder, page_zig.menu_key + @backingInt(method), .{
            .label = @tagName(method),
            .is_on = method == http.method,
            .on_click = context.on_with(.press, Press{ .what = .method, .at = @backingInt(method) }),
        });
        builder.close();
    }
    builder.close();
    var fills = ui.fills;
    fills.min_height = .auto;
    try builder.leaf(.{ .style = fills, .view = page.state.fields.path.view() });
    const is_going = http.going != null;
    try ui.word_button(builder, http_key + 3, if (is_going) "…" else "Send", .main, if (is_going) null else context.on_with(.press, Press{ .what = .send_http }));
    builder.close();

    const written = std.mem.trim(u8, context.read(page.state.fields.headers).?.text(), " \n");
    const count = if (written.len == 0) 0 else std.mem.countScalar(u8, written, '\n') + 1;
    try add_opener(builder, http_key + 4, "Headers", count, page.state.has_headers, context.on_with(.press, Press{ .what = .open_headers }));
    if (page.state.has_headers) try builder.leaf(.{ .style = .{ .height = .{ .points = 72 }, .shrink = 0 }, .view = page.state.fields.headers.view() });
    if (http.method != .GET) try builder.leaf(.{ .style = .{ .height = .{ .points = 88 }, .shrink = 0 }, .view = page.state.fields.body.view() });

    if (http.past.items.len > 0) try add_answer(page, context, builder, &http.past.items[0]);
    if (http.past.items.len > 1) {
        try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
        try ui.title(builder, "History");
        for (http.past.items, 0..) |*one, index| {
            var style = ui.row(8, ui.edges(4, 6));
            style.shrink = 0;
            try builder.open(.{
                .key = past_key + index,
                .radius = 4,
                .hovered_fill = look.now.surface0_dim,
                .pointer = .pointer,
                .on_click = context.on_with(.press, Press{ .what = .past, .at = @intCast(index) }),
                .style = style,
            });
            try ui.text(builder, @tagName(one.method), look.words_in(.bold, 12, p.subtext));
            try ui.text_that_fills(builder, one.path, look.words(12, p.subtext));
            try ui.text(builder, if (one.status) |status| std.fmt.bufPrint(&room, "{d}", .{status}) catch "" else "—", look.words(12, color_of_status(one.status)));
            try ui.text(builder, std.fmt.bufPrint(&room, "{d} ms", .{one.ms}) catch "", look.words(12, p.dim));
            builder.close();
        }
    }
    builder.close();
}

pub fn add_check(builder: *gpuzi.Builder, key: u64, label: []const u8, is_on: bool, on_click: gpuzi.Handler) !void {
    const p = &look.now.p;
    try builder.open(.{ .key = key, .pointer = .pointer, .on_click = on_click, .style = ui.row(8, .all(0)), .keys = &.{ .takes_focus = true } });
    try builder.say(.{ .role = .check_box, .name = label, .states = .{ .is_checked = is_on } });
    try builder.leaf(.{
        .fill = if (is_on) p.mauve else .transparent,
        .radius = 3,
        .border_width = 1,
        .border_color = if (is_on or builder.has_focus(key)) p.mauve else p.surface1,
        .style = .{ .width = .{ .points = 14 }, .height = .{ .points = 14 }, .shrink = 0, .padding = .{ .left = 2 } },
        .text = if (is_on) .{ .bytes = "✓", .style = look.words_in(.bold, 9.5, p.base) } else null,
    });
    try ui.text(builder, label, look.words(12.5, p.text));
    builder.close();
}

/// The line that shows or hides what is under it.
fn add_opener(builder: *gpuzi.Builder, key: u64, label: []const u8, count: usize, is_open: bool, on_click: gpuzi.Handler) !void {
    var room: [48]u8 = undefined;
    const sign = if (is_open) "▾" else "▸";
    const words = if (count > 0) std.fmt.bufPrint(&room, "{s} {s} ({d})", .{ sign, label, count }) else std.fmt.bufPrint(&room, "{s} {s}", .{ sign, label });
    try ui.link(builder, key, words catch label, look.words(11.5, look.now.p.subtext), on_click);
}

fn add_routes(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const http = &page.data.files.client.http;
    const routes = page.data.shown.routes;
    var room: [600]u8 = undefined;
    try builder.open(.{ .style = .{ .gap = 2, .shrink = 0 } });
    try ui.title(builder, if (routes.len > 0) std.fmt.bufPrint(&room, "Endpoints ({d})", .{routes.len}) catch "" else "Endpoints");
    if (routes.len == 0) try ui.hint(builder, "None found in the code yet — routes like app.get(\"/items\"), @app.route(\"/items\") or http.HandleFunc(\"GET /items\", …) show up here.");
    for (routes, 0..) |*route, index| {
        const at: u32 = @intCast(index);
        try builder.open(.{ .style = ui.row(0, .all(0)) });
        var style = ui.row(8, ui.edges(4, 6));
        style.grow = 1;
        style.basis = .{ .points = 0 };
        style.min_width = .{ .points = 0 };
        try builder.open(.{
            .key = route_key + index,
            .radius = 4,
            .hovered_fill = look.now.surface0_dim,
            .pointer = .pointer,
            .on_click = context.on_with(.press, Press{ .what = .route, .at = at }),
            .style = style,
        });
        try builder.say(.{ .role = .button, .name = std.fmt.bufPrint(&room, "{s} {s}", .{ route.method, route.path }) catch route.path });
        try builder.leaf(.{ .style = .{ .min_width = .{ .points = look.scaled(52) }, .shrink = 0 }, .text = .{ .bytes = route.method, .style = look.words_in(.bold, 10.5, color_of_method(route.method)) } });
        try ui.text_that_fills(builder, route.path, look.words(12, p.text));
        const method = if (std.mem.eql(u8, route.method, "ANY")) @tagName(http.method) else route.method;
        if (http.status_of(method, route.sample)) |status| {
            try ui.text(builder, std.fmt.bufPrint(&room, "{d}", .{status}) catch "", look.words(12, color_of_status(status)));
        }
        builder.close();
        const key = source_key + index;
        try builder.open(.{
            .key = key,
            .pointer = .pointer,
            .on_click = context.on_with(.press, Press{ .what = .route_source, .at = at }),
            .style = .{ .padding = ui.edges(4, 6), .shrink = 0 },
            .keys = &.{ .on_hover = context.on_hover(.over, ui.tag_of(key)) },
        });
        try builder.leaf(.{ .paint = &.{ .hovered_color = p.mauve, .follows_group = true }, .text = .{
            .bytes = std.fmt.bufPrint(&room, "{s}:{d}", .{ route.file, route.line }) catch "",
            .style = look.words(10.5, p.dim),
        } });
        builder.close();
        builder.close();
    }
    builder.close();
}

fn add_answer(page: *const Page, context: *const Context, builder: *gpuzi.Builder, one: *const http_zig.Exchange) !void {
    const p = &look.now.p;
    try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    if (one.failure.len > 0) {
        return builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{ .bytes = one.failure, .style = look.wrapped(look.words(12, p.red)) } });
    }
    var room: [200]u8 = undefined;
    var head = ui.row(10, .all(0));
    head.shrink = 0;
    head.wrap = true;
    try builder.open(.{ .style = head });
    try ui.text(builder, std.fmt.bufPrint(&room, "{d} {s}", .{ one.status orelse 0, one.reason }) catch "", look.words_in(.bold, 11.5, color_of_status(one.status)));
    try ui.text(builder, std.fmt.bufPrint(&room, "{d} ms", .{one.ms}) catch "", look.words(11.5, p.dim));
    try ui.text(builder, size_label(&room, one.bytes), look.words(11.5, p.dim));
    if (one.kind().len > 0) try ui.text(builder, one.kind(), look.words(11.5, p.dim));
    builder.close();
    const row: f32 = look.scaled(17);
    const high = @min(320, @as(f32, @floatFromInt(one.lines.len)) * row + 16);
    const range = try builder.open_measured_rows(.{
        .key = line_key,
        .fill = p.surface,
        .radius = 6,
        .scroll = &.{ .thumb = p.surface1 },
        .style = .{ .height = .{ .points = high }, .shrink = 0, .padding = ui.edges(8, 0) },
    }, .{ .count = @intCast(one.lines.len), .least_height = row });
    for (range.first..range.end) |at| {
        const line = one.lines[at];
        const text = if (one.body.len == 0) "(empty body)" else if (line.len == 0) " " else line;
        try builder.leaf(.{ .key = line_key + 1 + at, .style = .{ .padding = ui.edges(0, 10) }, .text = .{ .bytes = text, .style = look.wrapped(look.words(12, p.text)) } });
    }
    builder.close();
    try add_opener(builder, http_key + 5, "Response headers", one.headers.len, page.state.has_answer_headers, context.on_with(.press, Press{ .what = .open_answer_headers }));
    if (page.state.has_answer_headers) for (one.headers) |*header| {
        var line_room: [2048]u8 = undefined;
        const text = header_line(&line_room, header.name, header.value);
        const bold: gpuzi.Text.Part = .{ .start = 0, .end = @intCast(@min(header.name.len, text.len)), .family = look.family(.bold) };
        try builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{ .bytes = text, .style = look.wrapped(look.words(11.5, p.subtext)), .parts = &.{bold} } });
    };
}

/// A header in one text. What does not fit is cut, and that is seen.
fn header_line(room: []u8, name: []const u8, value: []const u8) []const u8 {
    const more = "…";
    var writer: std.Io.Writer = .fixed(room[0 .. room.len - more.len]);
    writer.print("{s}: {s}", .{ name, value }) catch {
        // Not in the middle of a letter, which has four bytes at most.
        const all = writer.end;
        const end = for (0..@min(4, all)) |back| {
            if (std.unicode.utf8ValidateSlice(room[0 .. all - back])) break all - back;
        } else all;
        @memcpy(room[end..][0..more.len], more);
        return room[0 .. end + more.len];
    };
    return writer.buffered();
}

test "a long header is cut at a letter" {
    var room: [16]u8 = undefined;
    try std.testing.expectEqualStrings("a: 1234567890", header_line(&room, "a", "1234567890"));
    try std.testing.expectEqualStrings("a: 1234567890…", header_line(&room, "a", "12345678901"));
    try std.testing.expectEqualStrings("a: 123456789…", header_line(&room, "a", "123456789ñ"));
}

test "how much there is to read" {
    var room: [40]u8 = undefined;
    try std.testing.expectEqualStrings("empty", lines_label(&room, ""));
    try std.testing.expectEqualStrings("1 line", lines_label(&room, "3\n"));
    try std.testing.expectEqualStrings("2 lines", lines_label(&room, "3\n4"));
    try std.testing.expectEqualStrings("900 B", size_label(&room, 900));
    try std.testing.expectEqualStrings("1.5 KiB", size_label(&room, 1536));
}
