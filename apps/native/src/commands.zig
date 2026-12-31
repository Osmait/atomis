//! The commands that somebody finds by their name, with `ctrl+shift+p`.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const action_zig = @import("action.zig");
const Action = action_zig.Action;
const Order = action_zig.Order;
const How = @import("model.zig").Model.How;

pub const Run = union(enum) {
    order: Order,
    action: Action,
    edit: struct { u32, How },
    fold: u32,
};

pub const Command = struct { name: []const u8, run: Run, keys: []const u8 = "", shown: []const u8 = "" };

fn edit(name: []const u8, kind: u32, how: How) Command {
    return .{ .name = name, .run = .{ .edit = .{ kind, how } } };
}

fn fold(name: []const u8, kind: u32) Command {
    return .{ .name = name, .run = .{ .fold = kind } };
}

fn order(name: []const u8, what: Order, comptime keys: []const u8) Command {
    return .{ .name = name, .run = .{ .order = what }, .keys = action_zig.keys_here(keys), .shown = action_zig.signs(action_zig.keys_here(keys)) };
}

fn action(name: []const u8, what: Action, comptime keys: []const u8) Command {
    return .{ .name = name, .run = .{ .action = what }, .keys = action_zig.keys_here(keys), .shown = action_zig.signs(action_zig.keys_here(keys)) };
}

const down: How = .{ .flags = c.BLK_HOW_DOWN };

pub const list = [_]Command{
    order("Run", .run, "ctrl+enter"),
    order("New file", .new_file, "ctrl+n"),
    order("Open settings", .settings, "ctrl+,"),
    order("Open a demo", .demos, ""),
    order("Switch workspace", .workspaces, "ctrl+o"),
    order("Show or hide the files", .tree, "ctrl+b"),
    order("Show or hide the terminal", .terminal, "ctrl+j"),
    order("Show or hide the tests", .tests, "ctrl+t"),
    order("Copy output", .copy_output, ""),
    order("Copy problems", .copy_problems, ""),
    order("Zen mode", .zen, "ctrl+."),
    order("Larger letters", .larger, "ctrl+="),
    order("Smaller letters", .smaller, "ctrl+-"),
    order("Letters of the usual size", .usual_size, "ctrl+0"),
    order("Values in decimal", .format_dec, "ctrl+1"),
    order("Values in hexadecimal", .format_hex, "ctrl+2"),
    order("Values in binary", .format_bin, "ctrl+3"),
    order("Values in octal", .format_oct, "ctrl+4"),
    order("Values as letters", .format_chr, "ctrl+5"),
    order("Close file", .close_file, "ctrl+w"),
    order("Next file", .next_file, "ctrl+tab"),
    order("Previous file", .previous_file, "ctrl+shift+tab"),
    order("Close the other files", .close_others, ""),
    order("Go to file", .palette, "ctrl+k"),
    order("Go to line", .quick_line, "ctrl+g"),
    order("Search in all the files", .quick_text, "ctrl+shift+f"),
    order("Go to symbol in file", .quick_symbol, "ctrl+shift+o"),
    order("Go to symbol in project", .project_symbol, ""),
    order("Go back", .go_back, "alt+left"),
    order("Keys of Vim, or the usual ones", .vim, ""),
    action("Go to definition", .definition, "f12"),
    order("Find references", .references, "shift+f12"),
    order("Show problems", .problems, "ctrl+shift+m"),
    action("Next problem", .problem_next, "f8"),
    action("Previous problem", .problem_previous, "shift+f8"),
    order("Fix or refactor", .fixes, "alt+enter"),
    order("Rename symbol", .rename, "f2"),
    order("Format file", .format, "ctrl+s"),
    action("Show what a name is", .show_words, ""),
    action("Show arguments", .show_signature, "ctrl+shift+space"),
    action("Show proposals", .propose, "ctrl+space"),
    order("Find", .find, "ctrl+f"),
    order("Replace", .replace, "ctrl+h"),
    order("Replace all", .replace_all, "ctrl+alt+enter"),
    action("Toggle line comment", .comment, "ctrl+/"),
    edit("Toggle block comment", c.BLK_DO_BLOCK_COMMENT, .{}),
    action("Select every match", .select_matches, "ctrl+shift+l"),
    edit("Add a cursor at the end of each line", c.BLK_DO_ADD_LINE_ENDS, .{}),
    action("Grow selection", .grow, "alt+shift+right"),
    action("Shrink selection", .shrink, "alt+shift+left"),
    edit("Go to bracket", c.BLK_DO_BRACKET_JUMP, .{}),
    edit("Select to bracket", c.BLK_DO_BRACKET_SELECT, .{}),
    edit("Remove brackets", c.BLK_DO_BRACKET_REMOVE, .{}),
    edit("Sort lines", c.BLK_DO_SORT_LINES, .{}),
    edit("Sort lines, last first", c.BLK_DO_SORT_LINES, down),
    edit("Reverse lines", c.BLK_DO_REVERSE_LINES, .{}),
    edit("Delete repeated lines", c.BLK_DO_DELETE_DUPLICATES, .{}),
    edit("Join lines", c.BLK_DO_JOIN_LINES, .{}),
    edit("Trim blanks at line ends", c.BLK_DO_TRIM_WHITESPACE, .{}),
    edit("Add a break at the end of the file", c.BLK_DO_FINAL_BREAK, .{}),
    edit("Transform to upper case", c.BLK_DO_CASE, .{ .way = c.BLK_CASE_UPPER }),
    edit("Transform to lower case", c.BLK_DO_CASE, .{ .way = c.BLK_CASE_LOWER }),
    edit("Transform to title case", c.BLK_DO_CASE, .{ .way = c.BLK_CASE_TITLE }),
    edit("Transform to snake case", c.BLK_DO_CASE, .{ .way = c.BLK_CASE_SNAKE }),
    edit("Transform to camel case", c.BLK_DO_CASE, .{ .way = c.BLK_CASE_CAMEL }),
    edit("Transform to pascal case", c.BLK_DO_CASE, .{ .way = c.BLK_CASE_PASCAL }),
    edit("Transform to kebab case", c.BLK_DO_CASE, .{ .way = c.BLK_CASE_KEBAB }),
    edit("Indent with spaces", c.BLK_DO_INDENTATION_TO_SPACES, .{}),
    edit("Indent with tabs", c.BLK_DO_INDENTATION_TO_TABS, .{}),
    edit("Indent all lines again", c.BLK_DO_REINDENT, .{}),
    action("Fold", .fold, "ctrl+shift+["),
    action("Unfold", .unfold, "ctrl+shift+]"),
    fold("Fold everything", c.BLK_FOLDS_DO_FOLD_ALL),
    fold("Unfold everything", c.BLK_FOLDS_DO_UNFOLD_ALL),
    fold("Fold comments", c.BLK_FOLDS_DO_FOLD_COMMENTS),
};

test "each command says the keys that it has" {
    @setEvalBranchQuota(100_000);
    inline for (list) |one| {
        if (one.keys.len == 0) continue;
        const stroke = comptime gpuzi.testing.stroke(one.keys);
        // On Linux some of them are of Vim too, while the text has its keys.
        for (action_zig.shortcuts) |shortcut| {
            if (!std.meta.eql(shortcut.stroke, stroke)) continue;
            switch (one.run) {
                .order => |what| if (shortcut.action.as(Order) == what) break,
                .action => |what| if (shortcut.action.as(Action) == what) break,
                else => return error.NoShortcut,
            }
        } else return error.NoShortcut;
    }
}
