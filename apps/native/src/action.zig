//! What the keys do. An action is of the text, and an order is of the window around it. gpuzi has room
//! for 64 of each kind.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const Model = @import("model.zig").Model;

/// With shift, the ones that move select too.
pub const Action = enum {
    left,
    right,
    up,
    down,
    home,
    end,
    top,
    bottom,
    page_up,
    page_down,
    word_left,
    word_right,
    select_all,
    delete_left,
    delete_right,
    delete_word_left,
    delete_word_right,
    delete_line_left,
    enter,
    tab,
    outdent,
    undo,
    redo,
    copy,
    cut,
    paste,
    next_match,
    add_up,
    add_down,
    comment,
    line_up,
    line_down,
    copy_line_up,
    copy_line_down,
    delete_line,
    line_after,
    line_before,
    select_matches,
    grow,
    shrink,
    cursor_undo,
    fold,
    unfold,
    propose,
    show_words,
    show_signature,
    definition,
    problem_next,
    problem_previous,
    escape,
    // Only the keys of Vim do something with these.
    vim_b,
    vim_e,
    vim_i,
    vim_n,
    vim_o,
    vim_q,
    vim_r,
    vim_bracket,
    vim_bracket_end,
};

/// What the keys ask of the window, wherever the focus is.
pub const Order = enum {
    run,
    zen,
    tree,
    terminal,
    palette,
    tests,
    settings,
    format_dec,
    format_hex,
    format_bin,
    format_oct,
    format_chr,
    find,
    replace,
    find_next,
    find_previous,
    replace_all,
    find_case,
    find_word,
    find_regex,
    find_scope,
    quick_line,
    quick_command,
    quick_text,
    quick_symbol,
    project_symbol,
    problems,
    references,
    fixes,
    rename,
    format,
    format_selection,
    next_file,
    previous_file,
    close_file,
    go_back,
    close_others,
    vim,
    new_file,
    demos,
    workspaces,
    copy_output,
    copy_problems,
    larger,
    smaller,
    usual_size,
};

const of_text = gpuzi.shortcuts(Action, .{
    .{ "left", .left },                       .{ "right", .right },              .{ "up", .up },                         .{ "down", .down },
    .{ "home", .home },                       .{ "end", .end },                  .{ "ctrl+home", .top },                 .{ "ctrl+end", .bottom },
    .{ "page_up", .page_up },                 .{ "page_down", .page_down },      .{ "ctrl+left", .word_left },           .{ "ctrl+right", .word_right },
    .{ "shift+left", .left },                 .{ "shift+right", .right },        .{ "shift+up", .up },                   .{ "shift+down", .down },
    .{ "shift+home", .home },                 .{ "shift+end", .end },            .{ "ctrl+shift+left", .word_left },     .{ "ctrl+shift+right", .word_right },
    .{ "ctrl+a", .select_all },               .{ "backspace", .delete_left },    .{ "delete", .delete_right },           .{ "ctrl+backspace", .delete_word_left },
    .{ "enter", .enter },                     .{ "tab", .tab },                  .{ "shift+tab", .outdent },             .{ "ctrl+z", .undo },
    .{ "ctrl+y", .redo },                     .{ "ctrl+c", .copy },              .{ "ctrl+x", .cut },                    .{ "ctrl+v", .paste },
    .{ "ctrl+d", .next_match },               .{ "ctrl+alt+up", .add_up },       .{ "ctrl+alt+down", .add_down },        .{ "ctrl+/", .comment },
    .{ "escape", .escape },                   .{ "alt+up", .line_up },           .{ "alt+down", .line_down },            .{ "alt+shift+up", .copy_line_up },
    .{ "alt+shift+down", .copy_line_down },   .{ "ctrl+shift+k", .delete_line }, .{ "ctrl+shift+enter", .line_before },  .{ "ctrl+shift+l", .select_matches },
    .{ "ctrl+u", .cursor_undo },              .{ "ctrl+shift+z", .redo },        .{ "ctrl+shift+[", .fold },             .{ "ctrl+shift+]", .unfold },
    .{ "ctrl+space", .propose },              .{ "f12", .definition },           .{ "f8", .problem_next },               .{ "shift+f8", .problem_previous },
    .{ "ctrl+shift+space", .show_signature }, .{ "alt+shift+right", .grow },     .{ "alt+shift+left", .shrink },         .{ "ctrl+e", .vim_e },
    .{ "ctrl+i", .vim_i },                    .{ "ctrl+n", .vim_n },             .{ "ctrl+o", .vim_o },                  .{ "ctrl+r", .vim_r },
    .{ "ctrl+q", .vim_q },                    .{ "ctrl+[", .vim_bracket },       .{ "ctrl+]", .vim_bracket_end },        .{ "shift+page_up", .page_up },
    .{ "shift+page_down", .page_down },       .{ "ctrl+shift+home", .top },      .{ "ctrl+shift+end", .bottom },         .{ "shift+backspace", .delete_left },
    .{ "shift+escape", .escape },             .{ "shift+enter", .enter },        .{ "ctrl+delete", .delete_word_right }, .{ "ctrl+{", .fold },
    .{ "ctrl+}", .unfold },
});

/// A sign that needs shift comes without it, as `{` and `+`. The ones of Vim go first, and the text
/// answers them only while it has its keys.
const of_window = gpuzi.shortcuts(Order, .{
    .{ "ctrl+s", .format },           .{ "ctrl+f", .find },                .{ "ctrl+h", .replace },               .{ "f3", .find_next },
    .{ "shift+f3", .find_previous },  .{ "ctrl+alt+enter", .replace_all }, .{ "alt+c", .find_case },              .{ "alt+w", .find_word },
    .{ "alt+r", .find_regex },        .{ "alt+l", .find_scope },           .{ "ctrl+p", .palette },               .{ "ctrl+g", .quick_line },
    .{ "ctrl+tab", .next_file },      .{ "ctrl+page_down", .next_file },   .{ "ctrl+shift+tab", .previous_file }, .{ "ctrl+page_up", .previous_file },
    .{ "ctrl+w", .close_file },       .{ "alt+left", .go_back },           .{ "ctrl+shift+p", .quick_command },   .{ "f1", .quick_command },
    .{ "ctrl+shift+f", .quick_text }, .{ "ctrl+shift+o", .quick_symbol },  .{ "ctrl+shift+m", .problems },        .{ "shift+f12", .references },
    .{ "alt+enter", .fixes },         .{ "f2", .rename },                  .{ "alt+shift+f", .format },           .{ "ctrl+enter", .run },
    .{ "ctrl+.", .zen },              .{ "ctrl+b", .tree },                .{ "ctrl+j", .terminal },              .{ "ctrl+k", .palette },
    .{ "ctrl+t", .tests },            .{ "ctrl+,", .settings },            .{ "ctrl+1", .format_dec },            .{ "ctrl+2", .format_hex },
    .{ "ctrl+3", .format_bin },       .{ "ctrl+4", .format_oct },          .{ "ctrl+5", .format_chr },            .{ "ctrl+n", .new_file },
    .{ "ctrl+o", .workspaces },       .{ "ctrl++", .larger },              .{ "ctrl+=", .larger },                .{ "ctrl+-", .smaller },
    .{ "ctrl+0", .usual_size },
});

/// On a Mac the usual key is command, and control is of Vim and of a few keys that are the same
/// everywhere. These are the ones that a Mac writes in another way.
const of_mac_text = gpuzi.shortcuts(Action, .{
    .{ "super+left", .home },          .{ "super+right", .end },              .{ "super+up", .top },                     .{ "super+down", .bottom },
    .{ "super+shift+left", .home },    .{ "super+shift+right", .end },        .{ "super+shift+up", .top },               .{ "super+shift+down", .bottom },
    .{ "alt+left", .word_left },       .{ "alt+right", .word_right },         .{ "ctrl+shift+super+left", .shrink },     .{ "ctrl+shift+super+right", .grow },
    .{ "alt+shift+left", .word_left }, .{ "alt+shift+right", .word_right },   .{ "alt+backspace", .delete_word_left },   .{ "super+alt+[", .fold },
    .{ "super+alt+]", .unfold },       .{ "alt+delete", .delete_word_right }, .{ "super+backspace", .delete_line_left },
});
const of_mac_window = gpuzi.shortcuts(Order, .{
    .{ "super+alt+f", .replace },    .{ "super+alt+c", .find_case }, .{ "super+alt+w", .find_word },       .{ "super+alt+r", .find_regex },
    .{ "super+alt+l", .find_scope }, .{ "ctrl+-", .go_back },        .{ "super+shift+[", .previous_file }, .{ "super+shift+]", .next_file },
    .{ "super+{", .previous_file },  .{ "super+}", .next_file },
});

pub const is_mac = @import("builtin").os.tag.isDarwin();
pub const shortcuts = if (is_mac) list_of_mac(of_text ++ of_window, of_mac_text ++ of_mac_window) else of_text ++ of_window;

/// The ones of a Mac, which go before any other with the same keys, the usual ones with command in the
/// place of control, and the usual ones. A menu shows the first keys that something has.
fn list_of_mac(comptime usual: []const gpuzi.Shortcut, comptime own: []const gpuzi.Shortcut) []const gpuzi.Shortcut {
    return comptime make: {
        @setEvalBranchQuota(1_000_000);
        var list: []const gpuzi.Shortcut = own;
        for (usual) |one| {
            var with = one;
            with.stroke.modifiers.ctrl = false;
            with.stroke.modifiers.super = true;
            if (!one.stroke.modifiers.ctrl or is_of_system(one) or has(list, with)) continue;
            list = list ++ &[_]gpuzi.Shortcut{with};
        }
        for (usual) |one| list = list ++ if (has(list, one) or writes_with_option(one)) &[_]gpuzi.Shortcut{} else &[_]gpuzi.Shortcut{one};
        break :make list;
    };
}

/// Option and a letter write another letter on a Mac: `@` is one of them in German, and `ł` in
/// Polish. What these do has other keys there.
fn writes_with_option(one: gpuzi.Shortcut) bool {
    const held = one.stroke.modifiers;
    const code = @backingInt(one.stroke.symbol);
    return held.alt and !held.ctrl and !held.super and code < 0x80 and std.ascii.isAlphabetic(@intCast(code));
}

fn has(list: []const gpuzi.Shortcut, other: gpuzi.Shortcut) bool {
    for (list) |one| if (std.meta.eql(one.stroke, other.stroke) and std.meta.eql(one.then, other.then)) return true;
    return false;
}

/// What command does with that key is of macOS, or the key is only of Vim.
fn is_of_system(one: gpuzi.Shortcut) bool {
    if (one.action.as(Action)) |action| switch (action) {
        .vim_b, .vim_e, .vim_i, .vim_n, .vim_o, .vim_q, .vim_r, .vim_bracket, .vim_bracket_end => return true,
        else => {},
    };
    for (keys_of_system) |keys| {
        if (std.meta.eql(one.stroke, gpuzi.testing.stroke(keys))) return true;
    }
    return false;
}

/// The key that goes with a click or with Enter: command on a Mac, and control elsewhere.
pub fn is_primary(held: gpuzi.Modifiers) bool {
    return if (is_mac) held.super else held.ctrl;
}

/// Whether some key is held that makes a letter something else than a letter.
pub fn is_command(held: gpuzi.Modifiers) bool {
    return held.ctrl or held.alt or held.super;
}

const keys_of_system = [_][]const u8{ "ctrl+tab", "ctrl+shift+tab", "ctrl+space", "ctrl+shift+space", "ctrl+h" };

/// The keys that a person of this system uses for something, from the ones of Linux.
pub fn keys_here(comptime usual: []const u8) []const u8 {
    return comptime found: {
        if (!is_mac) break :found usual;
        for ([_][2][]const u8{
            .{ "alt+left", "ctrl+-" },
            .{ "alt+shift+left", "ctrl+shift+super+left" },
            .{ "alt+shift+right", "ctrl+shift+super+right" },
            .{ "ctrl+h", "super+alt+f" },
            .{ "ctrl+shift+[", "super+alt+[" },
            .{ "ctrl+shift+]", "super+alt+]" },
        }) |pair| if (std.mem.eql(u8, usual, pair[0])) break :found pair[1];
        for (keys_of_system) |keys| if (std.mem.eql(u8, usual, keys)) break :found usual;
        break :found replaced(usual, "ctrl+", "super+");
    };
}

/// How a Mac writes the keys of `keys_here`.
pub fn signs(comptime keys: []const u8) []const u8 {
    return comptime found: {
        if (!is_mac) break :found keys;
        var text = keys;
        for ([_][2][]const u8{ .{ "ctrl+", "⌃" }, .{ "alt+", "⌥" }, .{ "shift+", "⇧" }, .{ "super+", "⌘" }, .{ "enter", "↵" } }) |pair| {
            text = replaced(text, pair[0], pair[1]);
        }
        break :found text;
    };
}

/// The name of some keys, written as on Linux, for the person of this system.
pub fn shown(comptime text: []const u8) []const u8 {
    return comptime if (is_mac) replaced(replaced(text, "Ctrl+", "⌘"), "ctrl+", "⌘") else text;
}

fn replaced(comptime text: []const u8, comptime from: []const u8, comptime to: []const u8) []const u8 {
    return comptime make: {
        @setEvalBranchQuota(100_000);
        const at = std.mem.indexOf(u8, text, from) orelse break :make text;
        break :make text[0..at] ++ to ++ replaced(text[at + from.len ..], from, to);
    };
}

/// What an action asks of the editor. Null for what the window does.
pub fn command_of(action: Action) ?struct { u32, Model.How } {
    return switch (action) {
        .left => .{ c.BLK_DO_LEFT, .{} },
        .right => .{ c.BLK_DO_RIGHT, .{} },
        .up => .{ c.BLK_DO_UP, .{} },
        .down => .{ c.BLK_DO_DOWN, .{} },
        .home => .{ c.BLK_DO_HOME, .{} },
        .end => .{ c.BLK_DO_END, .{} },
        .top => .{ c.BLK_DO_TOP, .{} },
        .bottom => .{ c.BLK_DO_BOTTOM, .{} },
        .page_up => .{ c.BLK_DO_UP, .{ .flags = c.BLK_HOW_PAGED } },
        .page_down => .{ c.BLK_DO_DOWN, .{ .flags = c.BLK_HOW_PAGED } },
        .word_left => .{ c.BLK_DO_WORD_LEFT, .{ .way = c.BLK_WORD_START } },
        .word_right => .{ c.BLK_DO_WORD_RIGHT, .{ .way = c.BLK_WORD_END } },
        .select_all => .{ c.BLK_DO_SELECT_ALL, .{} },
        .delete_left => .{ c.BLK_DO_DELETE_LEFT, .{} },
        .delete_right => .{ c.BLK_DO_DELETE_RIGHT, .{} },
        .delete_word_left => .{ c.BLK_DO_WORD_DELETE_LEFT, .{ .way = c.BLK_WORD_START } },
        .delete_word_right => .{ c.BLK_DO_WORD_DELETE_RIGHT, .{ .way = c.BLK_WORD_END } },
        .delete_line_left => .{ c.BLK_DO_DELETE_ALL_LEFT, .{} },
        .enter => .{ c.BLK_DO_TYPE, .{ .flags = c.BLK_HOW_KEYBOARD, .text = "\n" } },
        .tab => .{ c.BLK_DO_TAB, .{} },
        .outdent => .{ c.BLK_DO_OUTDENT, .{} },
        .undo => .{ c.BLK_DO_UNDO, .{} },
        .redo => .{ c.BLK_DO_REDO, .{} },
        .next_match => .{ c.BLK_DO_ADD_NEXT_MATCH, .{} },
        .add_up => .{ c.BLK_DO_ADD_UP, .{} },
        .add_down => .{ c.BLK_DO_ADD_DOWN, .{} },
        .comment => .{ c.BLK_DO_LINE_COMMENT, .{ .way = c.BLK_COMMENT_TOGGLE } },
        .line_up => .{ c.BLK_DO_MOVE_LINES, .{} },
        .line_down => .{ c.BLK_DO_MOVE_LINES, .{ .flags = c.BLK_HOW_DOWN } },
        .copy_line_up => .{ c.BLK_DO_COPY_LINES, .{} },
        .copy_line_down => .{ c.BLK_DO_COPY_LINES, .{ .flags = c.BLK_HOW_DOWN } },
        .delete_line => .{ c.BLK_DO_DELETE_LINES, .{} },
        .line_after => .{ c.BLK_DO_LINE_AFTER, .{} },
        .line_before => .{ c.BLK_DO_LINE_BEFORE, .{} },
        .select_matches => .{ c.BLK_DO_SELECT_MATCHES, .{} },
        .grow => .{ c.BLK_DO_GROW, .{} },
        .shrink => .{ c.BLK_DO_SHRINK, .{} },
        .cursor_undo => .{ c.BLK_DO_CURSOR_UNDO, .{} },
        else => null,
    };
}

/// The ones of the window for some keys, after the ones of the text.
fn order_of(list: []const gpuzi.Shortcut, comptime keys: []const u8) ?Order {
    for (list) |one| if (std.meta.eql(one.stroke, gpuzi.testing.stroke(keys))) if (one.action.as(Order)) |order| return order;
    return null;
}

test "on Linux the keys of Vim go before the same ones of the window, and a Mac has both" {
    const linux = comptime of_text ++ of_window;
    const mac = comptime list_of_mac(of_text ++ of_window, of_mac_text ++ of_mac_window);
    inline for (.{ .{ "n", .vim_n, .new_file }, .{ "o", .vim_o, .workspaces } }) |one| {
        const first = for (linux) |own| {
            if (std.meta.eql(own.stroke, gpuzi.testing.stroke("ctrl+" ++ one[0]))) break own.action;
        } else unreachable;
        try std.testing.expectEqual(one[1], first.as(Action).?);
        try std.testing.expectEqual(one[2], order_of(linux, "ctrl+" ++ one[0]).?);
        try std.testing.expectEqual(null, order_of(mac, "ctrl+" ++ one[0]));
        try std.testing.expectEqual(one[2], order_of(mac, "super+" ++ one[0]).?);
    }
    inline for (.{ .{ "=", .larger }, .{ "+", .larger }, .{ "-", .smaller }, .{ "0", .usual_size } }) |one| {
        try std.testing.expectEqual(one[1], order_of(linux, "ctrl+" ++ one[0]).?);
        try std.testing.expectEqual(one[1], order_of(mac, "super+" ++ one[0]).?);
    }
    try std.testing.expectEqual(.go_back, order_of(mac, "ctrl+-").?);
    try std.testing.expectEqual(.previous_file, order_of(mac, "super+{").?);
}

test "on a Mac no letter with option is lost, and what it did has other keys" {
    const list = comptime list_of_mac(of_text ++ of_window, of_mac_text ++ of_mac_window);
    const orders = [_]Order{ .find_case, .find_word, .find_regex, .find_scope, .format };
    var found: std.EnumSet(Order) = .empty;
    for (list) |one| {
        try std.testing.expect(!writes_with_option(one));
        if (one.action.as(Order)) |order| found.insert(order);
    }
    for (orders) |order| try std.testing.expect(found.contains(order));
}
