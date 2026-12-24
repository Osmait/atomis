//! The colours and the letters of the window.
const std = @import("std");
const gpuzi = @import("gpuzi");

pub const font_size = 15;

fn rgb(value: u24) gpuzi.Color {
    return .{ .red = @truncate(value >> 16), .green = @truncate(value >> 8), .blue = @truncate(value) };
}

// Catppuccin Mocha, by the start of the name of a type.
pub const ink = rgb(0xCDD6F4);
pub const quiet = rgb(0x585B70);
pub const base = rgb(0x1E1E2E);
pub const selection_color = rgb(0x45475A);
pub const caret_color = rgb(0xF5E0DC);
/// Over a letter, which is still seen.
pub const caret_block_color: gpuzi.Color = .{ .red = 0xF5, .green = 0xE0, .blue = 0xDC, .alpha = 110 };
/// What is around the text: the box of find and the line of below.
pub const panel = rgb(0x181825);
pub const border = rgb(0x313244);
pub const shadow: gpuzi.Color = .{ .red = 0, .green = 0, .blue = 0, .alpha = 120 };
pub const accent = rgb(0x89B4FA);
pub const error_color = rgb(0xF38BA8);
pub const warning_color = rgb(0xF9E2AF);
/// What find found.
pub const match_color = rgb(0x544A34);
pub const current_color = rgb(0x8C6834);
pub const scope_color = rgb(0x28283C);
/// Of the brackets, by how many pairs are around them.
pub const pair_colors = [_]gpuzi.Color{ rgb(0xF9E2AF), rgb(0xCBA6F7), rgb(0x89DCEB) };
pub const pair_color = rgb(0x45475A);
pub const guide_color = rgb(0x313244);
pub const guide_active_color = rgb(0x6C7086);
const colors = [_]struct { []const u8, gpuzi.Color }{
    .{ "comment", rgb(0x6C7086) },        .{ "string.escape", rgb(0xF5C2E7) },
    .{ "string", rgb(0xA6E3A1) },         .{ "keyword", rgb(0xCBA6F7) },
    .{ "number", rgb(0xFAB387) },         .{ "constant", rgb(0xFAB387) },
    .{ "type", rgb(0xF9E2AF) },           .{ "regexp", rgb(0xF5C2E7) },
    .{ "annotation", rgb(0xF9E2AF) },     .{ "tag", rgb(0x89B4FA) },
    .{ "attribute.name", rgb(0x94E2D5) }, .{ "attribute.value", rgb(0xA6E3A1) },
    .{ "metatag", rgb(0xF2CDCD) },        .{ "variable", rgb(0xF2CDCD) },
    .{ "delimiter", rgb(0x9399B2) },      .{ "operator", rgb(0x89DCEB) },
    .{ "predefined", rgb(0x89B4FA) },     .{ "invalid", rgb(0xF38BA8) },
    .{ "scope", rgb(0xCBA6F7) },
};

pub fn color_of(name: []const u8) gpuzi.Color {
    var found: gpuzi.Color = ink;
    var found_bytes: usize = 0;
    for (colors) |one| {
        if (one[0].len <= found_bytes or !std.mem.startsWith(u8, name, one[0])) continue;
        found = one[1];
        found_bytes = one[0].len;
    }
    return found;
}

pub fn text_style(color: gpuzi.Color) gpuzi.Text.Style {
    return .{ .size = font_size, .color = color, .wraps = false };
}
