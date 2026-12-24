//! The families of letters that Atomis offers, and the ones of them that this computer has. All of
//! them are given to gpuzi at the start, because it takes no others later. It opens a font only when
//! some text has it.
const std = @import("std");
const gpuzi = @import("gpuzi");
const look = @import("look.zig");

/// `id` is kept in the preferences.
pub const Font = struct { id: []const u8, label: []const u8, name: [:0]const u8 };

const all = [_]Font{
    .{ .id = "jetbrains", .label = "JetBrains Mono", .name = "JetBrains Mono" },
    .{ .id = "plex", .label = "IBM Plex Mono", .name = "IBM Plex Mono" },
    .{ .id = "sfmono", .label = "SF Mono", .name = "SF Mono" },
    .{ .id = "menlo", .label = "Menlo", .name = "Menlo" },
    .{ .id = "monaco", .label = "Monaco", .name = "Monaco" },
    .{ .id = "cascadia", .label = "Cascadia Code", .name = "Cascadia Code" },
    .{ .id = "consolas", .label = "Consolas", .name = "Consolas" },
    .{ .id = "fira-code", .label = "Fira Code", .name = "Fira Code" },
    .{ .id = "fira-mono", .label = "Fira Mono", .name = "Fira Mono" },
    .{ .id = "source-code", .label = "Source Code Pro", .name = "Source Code Pro" },
    .{ .id = "hack", .label = "Hack", .name = "Hack" },
    .{ .id = "inconsolata", .label = "Inconsolata", .name = "Inconsolata" },
    .{ .id = "iosevka", .label = "Iosevka", .name = "Iosevka" },
    .{ .id = "roboto-mono", .label = "Roboto Mono", .name = "Roboto Mono" },
    .{ .id = "noto-mono", .label = "Noto Sans Mono", .name = "Noto Sans Mono" },
    .{ .id = "ubuntu-mono", .label = "Ubuntu Mono", .name = "Ubuntu Mono" },
    .{ .id = "dejavu", .label = "DejaVu Sans Mono", .name = "DejaVu Sans Mono" },
    .{ .id = "liberation", .label = "Liberation Mono", .name = "Liberation Mono" },
    .{ .id = "maple", .label = "Maple Mono", .name = "Maple Mono" },
    .{ .id = "adwaita", .label = "Adwaita Mono", .name = "Adwaita Mono" },
    .{ .id = "cousine", .label = "Cousine", .name = "Cousine" },
    .{ .id = "courier", .label = "Courier New", .name = "Courier New" },
};
const system: Font = .{ .id = "system", .label = "System mono", .name = "monospace" };

pub const most = all.len + 1;

pub const Fonts = struct {
    list: []const Font,
    families: []const gpuzi.FontFamily,

    /// `names` are the families of the computer. The one of the system is always there, at the end.
    pub fn init(arena: std.mem.Allocator, names: []const [:0]const u8) !Fonts {
        var list: std.ArrayList(Font) = .empty;
        for (all) |font| {
            for (names) |name| {
                if (!std.ascii.eqlIgnoreCase(name, font.name)) continue;
                try list.append(arena, font);
                break;
            }
        }
        try list.append(arena, system);
        const families = try arena.alloc(gpuzi.FontFamily, list.items.len * look.faces);
        for (list.items, 0..) |font, index| {
            const own = families[index * look.faces ..][0..look.faces];
            own[@backingInt(look.Face.plain)] = .{ .name = font.name };
            own[@backingInt(look.Face.bold)] = .{ .name = font.name, .weight = 700 };
            own[@backingInt(look.Face.italic)] = .{ .name = font.name, .is_italic = true };
        }
        return .{ .list = list.items, .families = families };
    }

    /// The place of a font of the preferences. One that is not here is the first one, as JetBrains
    /// Mono is if it is there.
    pub fn place_of(fonts: *const Fonts, id: []const u8) u8 {
        for (fonts.list, 0..) |font, index| if (std.mem.eql(u8, font.id, id)) return @intCast(index);
        return 0;
    }
};

test "only the fonts that are here, and always the one of the system" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const fonts: Fonts = try .init(arena.allocator(), &.{ "Hack", "Arial", "jetbrains mono" });
    try std.testing.expectEqual(3, fonts.list.len);
    try std.testing.expectEqualStrings("jetbrains", fonts.list[0].id);
    try std.testing.expectEqual(1, fonts.place_of("hack"));
    try std.testing.expectEqual(2, fonts.place_of("system"));
    try std.testing.expectEqual(0, fonts.place_of("menlo"));
    try std.testing.expectEqual(9, fonts.families.len);
    try std.testing.expectEqual(700, fonts.families[4].weight);
}
