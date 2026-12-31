//! The colours and the letters of the window. The palettes are the ones of Atomis, and `now` has the
//! one that is on the screen. Only the thread of the window reads and changes it.
const std = @import("std");
const gpuzi = @import("gpuzi");

pub const Color = gpuzi.Color;

fn rgb(value: u24) Color {
    return .{ .red = @truncate(value >> 16), .green = @truncate(value >> 8), .blue = @truncate(value) };
}

pub const Palette = struct {
    /// Kept in the preferences, so it never changes.
    id: []const u8,
    label: []const u8,
    is_light: bool,
    /// What is behind everything, and the darkest colour of a dark theme.
    base: Color,
    /// The panels at the sides.
    mantle: Color,
    /// The editor.
    surface: Color,
    surface0: Color,
    surface1: Color,
    text: Color,
    subtext: Color,
    overlay: Color,
    overlay_dim: Color,
    dim: Color,
    mauve: Color,
    red: Color,
    green: Color,
    yellow: Color,
    peach: Color,
    blue: Color,
    teal: Color,
    sky: Color,
    pink: Color,
};

// zig fmt: off
pub const palettes = [_]Palette{
    .{ .id = "mocha", .label = "Mocha", .is_light = false,
        .base = rgb(0x11111B), .mantle = rgb(0x181825), .surface = rgb(0x1E1E2E), .surface0 = rgb(0x313244), .surface1 = rgb(0x45475A), .text = rgb(0xCDD6F4), .subtext = rgb(0xA6ADC8), .overlay = rgb(0x7F849C), .overlay_dim = rgb(0x6C7086), .dim = rgb(0x585B70), .mauve = rgb(0xCBA6F7), .red = rgb(0xF38BA8), .green = rgb(0xA6E3A1), .yellow = rgb(0xF9E2AF), .peach = rgb(0xFAB387), .blue = rgb(0x89B4FA), .teal = rgb(0x94E2D5), .sky = rgb(0x89DCEB), .pink = rgb(0xF5C2E7) },
    .{ .id = "macchiato", .label = "Macchiato", .is_light = false,
        .base = rgb(0x181926), .mantle = rgb(0x1E2030), .surface = rgb(0x24273A), .surface0 = rgb(0x363A4F), .surface1 = rgb(0x494D64), .text = rgb(0xCAD3F5), .subtext = rgb(0xB8C0E0), .overlay = rgb(0x939AB7), .overlay_dim = rgb(0x8087A2), .dim = rgb(0x6E738D), .mauve = rgb(0xC6A0F6), .red = rgb(0xED8796), .green = rgb(0xA6DA95), .yellow = rgb(0xEED49F), .peach = rgb(0xF5A97F), .blue = rgb(0x8AADF4), .teal = rgb(0x8BD5CA), .sky = rgb(0x91D7E3), .pink = rgb(0xF5BDE6) },
    .{ .id = "frappe", .label = "Frappé", .is_light = false,
        .base = rgb(0x232634), .mantle = rgb(0x292C3C), .surface = rgb(0x303446), .surface0 = rgb(0x414559), .surface1 = rgb(0x51576D), .text = rgb(0xC6D0F5), .subtext = rgb(0xB5BFE2), .overlay = rgb(0x949CBB), .overlay_dim = rgb(0x838BA7), .dim = rgb(0x737994), .mauve = rgb(0xCA9EE6), .red = rgb(0xE78284), .green = rgb(0xA6D189), .yellow = rgb(0xE5C890), .peach = rgb(0xEF9F76), .blue = rgb(0x8CAAEE), .teal = rgb(0x81C8BE), .sky = rgb(0x99D1DB), .pink = rgb(0xF4B8E4) },
    .{ .id = "crust", .label = "Crust", .is_light = false,
        .base = rgb(0x0B0B12), .mantle = rgb(0x11111B), .surface = rgb(0x181825), .surface0 = rgb(0x2A2A3C), .surface1 = rgb(0x3D3F52), .text = rgb(0xCDD6F4), .subtext = rgb(0xA6ADC8), .overlay = rgb(0x7F849C), .overlay_dim = rgb(0x6C7086), .dim = rgb(0x585B70), .mauve = rgb(0xCBA6F7), .red = rgb(0xF38BA8), .green = rgb(0xA6E3A1), .yellow = rgb(0xF9E2AF), .peach = rgb(0xFAB387), .blue = rgb(0x89B4FA), .teal = rgb(0x94E2D5), .sky = rgb(0x89DCEB), .pink = rgb(0xF5C2E7) },
    .{ .id = "tokyonight", .label = "Tokyo Night", .is_light = false,
        .base = rgb(0x15161E), .mantle = rgb(0x16161E), .surface = rgb(0x1A1B26), .surface0 = rgb(0x292E42), .surface1 = rgb(0x3B4261), .text = rgb(0xC0CAF5), .subtext = rgb(0xA9B1D6), .overlay = rgb(0x787C99), .overlay_dim = rgb(0x565F89), .dim = rgb(0x414868), .mauve = rgb(0xBB9AF7), .red = rgb(0xF7768E), .green = rgb(0x9ECE6A), .yellow = rgb(0xE0AF68), .peach = rgb(0xFF9E64), .blue = rgb(0x7AA2F7), .teal = rgb(0x73DACA), .sky = rgb(0x7DCFFF), .pink = rgb(0xFF75A0) },
    .{ .id = "gruvbox", .label = "Gruvbox", .is_light = false,
        .base = rgb(0x1D2021), .mantle = rgb(0x282828), .surface = rgb(0x32302F), .surface0 = rgb(0x3C3836), .surface1 = rgb(0x504945), .text = rgb(0xEBDBB2), .subtext = rgb(0xD5C4A1), .overlay = rgb(0xBDAE93), .overlay_dim = rgb(0xA89984), .dim = rgb(0x928374), .mauve = rgb(0xD3869B), .red = rgb(0xFB4934), .green = rgb(0xB8BB26), .yellow = rgb(0xFABD2F), .peach = rgb(0xFE8019), .blue = rgb(0x83A598), .teal = rgb(0x8EC07C), .sky = rgb(0x689D6A), .pink = rgb(0xD3869B) },
    .{ .id = "nord", .label = "Nord", .is_light = false,
        .base = rgb(0x242933), .mantle = rgb(0x2E3440), .surface = rgb(0x3B4252), .surface0 = rgb(0x434C5E), .surface1 = rgb(0x4C566A), .text = rgb(0xECEFF4), .subtext = rgb(0xE5E9F0), .overlay = rgb(0x9AA5B8), .overlay_dim = rgb(0x7B88A1), .dim = rgb(0x616E88), .mauve = rgb(0xB48EAD), .red = rgb(0xBF616A), .green = rgb(0xA3BE8C), .yellow = rgb(0xEBCB8B), .peach = rgb(0xD08770), .blue = rgb(0x81A1C1), .teal = rgb(0x8FBCBB), .sky = rgb(0x88C0D0), .pink = rgb(0xB48EAD) },
    .{ .id = "dracula", .label = "Dracula", .is_light = false,
        .base = rgb(0x191A21), .mantle = rgb(0x21222C), .surface = rgb(0x282A36), .surface0 = rgb(0x343746), .surface1 = rgb(0x44475A), .text = rgb(0xF8F8F2), .subtext = rgb(0xD6D6D1), .overlay = rgb(0x9EA0A8), .overlay_dim = rgb(0x6272A4), .dim = rgb(0x6272A4), .mauve = rgb(0xBD93F9), .red = rgb(0xFF5555), .green = rgb(0x50FA7B), .yellow = rgb(0xF1FA8C), .peach = rgb(0xFFB86C), .blue = rgb(0x8BE9FD), .teal = rgb(0x8BE9FD), .sky = rgb(0x8BE9FD), .pink = rgb(0xFF79C6) },
    .{ .id = "everforest", .label = "Everforest", .is_light = false,
        .base = rgb(0x232A2E), .mantle = rgb(0x272E33), .surface = rgb(0x2D353B), .surface0 = rgb(0x343F44), .surface1 = rgb(0x3D484D), .text = rgb(0xD3C6AA), .subtext = rgb(0x9DA9A0), .overlay = rgb(0x859289), .overlay_dim = rgb(0x7A8478), .dim = rgb(0x7A8478), .mauve = rgb(0xD699B6), .red = rgb(0xE67E80), .green = rgb(0xA7C080), .yellow = rgb(0xDBBC7F), .peach = rgb(0xE69875), .blue = rgb(0x7FBBB3), .teal = rgb(0x83C092), .sky = rgb(0x7FBBB3), .pink = rgb(0xD699B6) },
    .{ .id = "rosepine", .label = "Rosé Pine", .is_light = false,
        .base = rgb(0x12101A), .mantle = rgb(0x191724), .surface = rgb(0x1F1D2E), .surface0 = rgb(0x26233A), .surface1 = rgb(0x403D52), .text = rgb(0xE0DEF4), .subtext = rgb(0x908CAA), .overlay = rgb(0x6E6A86), .overlay_dim = rgb(0x6E6A86), .dim = rgb(0x524F67), .mauve = rgb(0xC4A7E7), .red = rgb(0xEB6F92), .green = rgb(0x9CCFD8), .yellow = rgb(0xF6C177), .peach = rgb(0xEBBCBA), .blue = rgb(0x31748F), .teal = rgb(0x9CCFD8), .sky = rgb(0x9CCFD8), .pink = rgb(0xEBBCBA) },
    .{ .id = "kanagawa", .label = "Kanagawa", .is_light = false,
        .base = rgb(0x16161D), .mantle = rgb(0x1F1F28), .surface = rgb(0x2A2A37), .surface0 = rgb(0x363646), .surface1 = rgb(0x54546D), .text = rgb(0xDCD7BA), .subtext = rgb(0xC8C093), .overlay = rgb(0x938F7D), .overlay_dim = rgb(0x727169), .dim = rgb(0x54546D), .mauve = rgb(0x957FB8), .red = rgb(0xE46876), .green = rgb(0x98BB6C), .yellow = rgb(0xE6C384), .peach = rgb(0xFFA066), .blue = rgb(0x7E9CD8), .teal = rgb(0x7AA89F), .sky = rgb(0x7FB4CA), .pink = rgb(0xD27E99) },
    .{ .id = "onedark", .label = "One Dark", .is_light = false,
        .base = rgb(0x1E2127), .mantle = rgb(0x21252B), .surface = rgb(0x282C34), .surface0 = rgb(0x3E4451), .surface1 = rgb(0x4B5263), .text = rgb(0xABB2BF), .subtext = rgb(0x9DA5B4), .overlay = rgb(0x7F848E), .overlay_dim = rgb(0x5C6370), .dim = rgb(0x5C6370), .mauve = rgb(0xC678DD), .red = rgb(0xE06C75), .green = rgb(0x98C379), .yellow = rgb(0xE5C07B), .peach = rgb(0xD19A66), .blue = rgb(0x61AFEF), .teal = rgb(0x56B6C2), .sky = rgb(0x56B6C2), .pink = rgb(0xC678DD) },
    .{ .id = "latte", .label = "Latte", .is_light = true,
        .base = rgb(0xDCE0E8), .mantle = rgb(0xE6E9EF), .surface = rgb(0xEFF1F5), .surface0 = rgb(0xCCD0DA), .surface1 = rgb(0xBCC0CC), .text = rgb(0x4C4F69), .subtext = rgb(0x5C5F77), .overlay = rgb(0x7C7F93), .overlay_dim = rgb(0x8C8FA1), .dim = rgb(0x9CA0B0), .mauve = rgb(0x8839EF), .red = rgb(0xD20F39), .green = rgb(0x40A02B), .yellow = rgb(0xDF8E1D), .peach = rgb(0xFE640B), .blue = rgb(0x1E66F5), .teal = rgb(0x179299), .sky = rgb(0x04A5E5), .pink = rgb(0xEA76CB) },
    .{ .id = "solarized", .label = "Solarized", .is_light = true,
        .base = rgb(0xEEE8D5), .mantle = rgb(0xF5EFDC), .surface = rgb(0xFDF6E3), .surface0 = rgb(0xE4DCC3), .surface1 = rgb(0xD6CDB3), .text = rgb(0x073642), .subtext = rgb(0x586E75), .overlay = rgb(0x657B83), .overlay_dim = rgb(0x839496), .dim = rgb(0x93A1A1), .mauve = rgb(0x6C71C4), .red = rgb(0xDC322F), .green = rgb(0x859900), .yellow = rgb(0xB58900), .peach = rgb(0xCB4B16), .blue = rgb(0x268BD2), .teal = rgb(0x2AA198), .sky = rgb(0x268BD2), .pink = rgb(0xD33682) },
};
// zig fmt: on

pub fn palette_of(id: []const u8) *const Palette {
    for (&palettes) |*one| if (std.mem.eql(u8, one.id, id)) return one;
    return &palettes[0];
}

/// `amount` of the way from a colour to another one.
pub fn mix(from: Color, to: Color, amount: f32) Color {
    return .{ .red = between(from.red, to.red, amount), .green = between(from.green, to.green, amount), .blue = between(from.blue, to.blue, amount) };
}

fn between(from: u8, to: u8, amount: f32) u8 {
    const start: f32 = @floatFromInt(from);
    const end: f32 = @floatFromInt(to);
    return @intFromFloat(@round(start + (end - start) * amount));
}

const white = rgb(0xFFFFFF);
pub const none: Color = .transparent;
/// Under what floats over the window.
pub const shadow: gpuzi.Shadow = .{ .y = 8, .blur = 24, .color = .{ .red = 0, .green = 0, .blue = 0, .alpha = 110 } };

/// The letters of the text and of all the window, as in Atomis.
pub const Face = enum(u8) { plain, bold, italic };
pub const faces = std.enums.values(Face).len;

const Now = struct {
    p: Palette,
    surface0_dim: Color = undefined,
    mauve_bright: Color = undefined,
    mauve_dim: Color = undefined,
    mauve_border: Color = undefined,
    red_dim: Color = undefined,
    red_border: Color = undefined,
    green_dim: Color = undefined,
    green_bg: Color = undefined,
    green_border: Color = undefined,
    /// What find found.
    match: Color = undefined,
    match_current: Color = undefined,
    match_scope: Color = undefined,
    /// Of the brackets, by how many pairs are around them.
    pairs: [pairs_count]Color = undefined,
    caret_block: Color = undefined,
    /// Behind the text of the editor.
    editor: Color = undefined,
    is_zen: bool = false,
    size: f32 = 13,
    row: u32 = 24,
    /// Which family of `fonts.zig` is used: the place of its first face.
    font: u8 = 0,
};

pub const pairs_count = 3;
pub var now: Now = made(&palettes[0]);

fn made(palette: *const Palette) Now {
    var own: Now = .{ .p = palette.* };
    const p = palette;
    own.surface0_dim = mix(p.base, p.surface0, 0.68);
    own.mauve_bright = mix(p.mauve, white, 0.3);
    own.mauve_dim = mix(p.base, p.mauve, 0.13);
    own.mauve_border = mix(p.base, p.mauve, 0.3);
    own.red_dim = mix(p.base, p.red, 0.1);
    own.red_border = mix(p.base, p.red, 0.2);
    own.green_dim = mix(p.base, p.green, 0.37);
    own.green_bg = mix(p.base, p.green, 0.16);
    own.green_border = mix(p.base, p.green, 0.28);
    own.match = mix(p.surface, p.yellow, 0.22);
    own.match_current = mix(p.surface, p.peach, 0.5);
    own.match_scope = mix(p.surface, p.surface0, 0.5);
    // The ones of Monaco, which Atomis leaves as they are.
    own.pairs = if (p.is_light) .{ rgb(0x0431FA), rgb(0x319331), rgb(0x7B3814) } else .{ rgb(0xFFD700), rgb(0xDA70D6), rgb(0x179FFF) };
    own.caret_block = p.mauve;
    own.editor = p.surface;
    return own;
}

pub fn use(palette: *const Palette, size: u8, font: u8, is_zen: bool) void {
    now = made(palette);
    now.size = @floatFromInt(size);
    now.row = @as(u32, size) + 11;
    now.font = font;
    now.is_zen = is_zen;
    if (is_zen) now.editor = palette.mantle;
}

/// Of a type of Blinky, by the start of its name. The rest has the colour of the text.
const Kind = struct { []const u8, @EnumLiteral(), Face };
const kinds = [_]Kind{
    .{ "comment", .overlay_dim, .italic },  .{ "comment.doc", .overlay, .italic },
    .{ "string", .green, .plain },          .{ "string.escape", .pink, .plain },
    .{ "keyword", .mauve, .bold },          .{ "number", .peach, .plain },
    .{ "constant", .peach, .plain },        .{ "type", .yellow, .plain },
    .{ "regexp", .pink, .plain },           .{ "annotation", .yellow, .plain },
    .{ "tag", .blue, .plain },              .{ "attribute.name", .teal, .plain },
    .{ "attribute.value", .green, .plain }, .{ "operator", .sky, .plain },
    .{ "predefined", .peach, .plain },      .{ "invalid", .red, .plain },
};

pub const Ink = struct { color: Color, face: Face, is_hint: bool = false };

pub fn ink_of(name: []const u8) Ink {
    var found: Ink = .{ .color = now.p.text, .face = .plain };
    var found_bytes: usize = 0;
    inline for (kinds) |one| {
        if (one[0].len > found_bytes and std.mem.startsWith(u8, name, one[0])) {
            found = .{ .color = @field(now.p, @tagName(one[1])), .face = one[2] };
            found_bytes = one[0].len;
        }
    }
    return found;
}

pub fn family(face: Face) u8 {
    return now.font * @as(u8, faces) + @backingInt(face);
}

/// One line of the text of the editor.
/// A text of the editor. Its line is as high as a row, so the letters are in the middle of it.
pub fn text_style(color: Color) gpuzi.Text.Style {
    return .{ .size = now.size, .line_height = @as(f32, @floatFromInt(now.row)) / now.size, .color = color, .wraps = false, .family = family(.plain) };
}

/// A text of the window around the editor. The sizes of Atomis are for letters of 13, and they change
/// with the ones of the editor.
pub fn words(size: f32, color: Color) gpuzi.Text.Style {
    return .{ .size = scaled(size), .color = color, .wraps = false, .family = family(.plain) };
}

pub fn words_in(face: Face, size: f32, color: Color) gpuzi.Text.Style {
    var style = words(size, color);
    style.family = family(face);
    return style;
}

pub fn scaled(size: f32) f32 {
    return size * now.size / 13;
}

/// One line that ends in "…" if it does not fit.
pub fn cut(style: gpuzi.Text.Style) gpuzi.Text.Style {
    var own = style;
    own.wraps = false;
    own.has_ellipsis = true;
    return own;
}

pub fn wrapped(style: gpuzi.Text.Style) gpuzi.Text.Style {
    var own = style;
    own.wraps = true;
    return own;
}

test "the longest start of a name gives its colour" {
    defer use(&palettes[0], 13, 0, false);
    try std.testing.expectEqual(palettes[0].pink, ink_of("string.escape.zig").color);
    try std.testing.expectEqual(palettes[0].green, ink_of("string.zig").color);
    try std.testing.expectEqual(Face.bold, ink_of("keyword").face);
    use(palette_of("latte"), 15, 0, true);
    try std.testing.expectEqual(26, now.row);
    try std.testing.expectEqual(palette_of("latte").mantle, now.editor);
    try std.testing.expectEqualStrings("mocha", palette_of("nobody").id);
}

test "the colours in between are the ones of Atomis" {
    // From `tokens.css`, which has them for Mocha. For the other themes it mixes them, as here.
    const own = made(&palettes[0]);
    for ([_][2]Color{ .{ own.surface0_dim, rgb(0x272739) }, .{ own.mauve_dim, rgb(0x2A2438) } }) |pair| {
        for ([_][2]u8{ .{ pair[0].red, pair[1].red }, .{ pair[0].green, pair[1].green }, .{ pair[0].blue, pair[1].blue } }) |parts| {
            const apart = @abs(@as(i32, parts[0]) - parts[1]);
            try std.testing.expect(apart <= 2);
        }
    }
}
