//! The small pictures of the window: the ones of Lucide, which take the colour that they are given,
//! and the ones of the files. Both are the files that Atomis has, with their licences beside them.
const std = @import("std");
const gpuzi = @import("gpuzi");
const look = @import("look.zig");

pub const Icon = enum {
    activity,
    chevron_down,
    chevron_left,
    chevron_right,
    chevron_up,
    chevrons_up_down,
    circle_check,
    circle_dashed,
    circle_x,
    code,
    copy,
    ellipsis_vertical,
    eraser,
    file_plus,
    flask_conical,
    folder_open,
    folder_plus,
    keyboard,
    maximize_2,
    minimize_2,
    package,
    palette,
    panel_bottom,
    panel_left_close,
    panel_left,
    panel_right,
    pencil,
    play,
    search,
    settings,
    square,
    terminal,
    trash_2,
    triangle_alert,
    x,

    fn bytes(comptime icon: Icon) []const u8 {
        const name = comptime blk: {
            var own = @tagName(icon)[0..].*;
            std.mem.replaceScalar(u8, &own, '_', '-');
            break :blk own;
        };
        return @embedFile("icons/lucide/" ++ name ++ ".svg");
    }
};

pub const Kind = enum {
    c,
    cpp,
    document,
    file,
    folder_open,
    folder,
    go,
    h,
    hpp,
    javascript,
    json,
    markdown,
    python,
    rust,
    toml,
    typescript,
    zig,

    pub fn of(path: []const u8) Kind {
        const ends = [_]struct { []const u8, Kind }{
            .{ ".zig", .zig },       .{ ".zon", .zig },       .{ ".rs", .rust },        .{ ".go", .go },
            .{ ".ts", .typescript }, .{ ".js", .javascript }, .{ ".mjs", .javascript }, .{ ".cjs", .javascript },
            .{ ".py", .python },     .{ ".h", .h },           .{ ".hpp", .hpp },        .{ ".c", .c },
            .{ ".cpp", .cpp },       .{ ".cc", .cpp },        .{ ".mod", .toml },       .{ ".sum", .toml },
            .{ ".toml", .toml },     .{ ".txt", .document },  .{ ".md", .markdown },    .{ ".json", .json },
        };
        for (ends) |one| if (std.mem.endsWith(u8, path, one[0])) return one[1];
        return .file;
    }

    fn bytes(comptime kind: Kind) []const u8 {
        const name = comptime blk: {
            var own = @tagName(kind)[0..].*;
            std.mem.replaceScalar(u8, &own, '_', '-');
            break :blk own;
        };
        return @embedFile("icons/files/" ++ name ++ ".svg");
    }
};

pub const count = std.enums.values(Icon).len + std.enums.values(Kind).len;

/// Room for all of them in `Ui.Options.images`.
pub const limits: gpuzi.ImageLimits = .{
    .count_max = count,
    .pixels_bytes_max = 1 << 16,
    .file_bytes_max = 1 << 16,
    .drawings_bytes_max = 2 << 20,
};

var icons: std.EnumArray(Icon, gpuzi.Image) = .initFill(.none);
var kinds: std.EnumArray(Kind, gpuzi.Image) = .initFill(.none);

/// Before the first view. One that cannot be read is a place without a picture.
pub fn load(ui: *gpuzi.Ui) void {
    @setEvalBranchQuota(10_000);
    inline for (comptime std.enums.values(Icon)) |icon| {
        icons.set(icon, if (ui.load_image(icon.bytes())) |loaded| loaded.image else |failure| blk: {
            std.log.warn("no picture of {t}: {t}", .{ icon, failure });
            break :blk .none;
        });
    }
    inline for (comptime std.enums.values(Kind)) |kind| {
        kinds.set(kind, if (ui.load_image(kind.bytes())) |loaded| loaded.image else |failure| blk: {
            std.log.warn("no picture of {t}: {t}", .{ kind, failure });
            break :blk .none;
        });
    }
}

fn box(size: f32) gpuzi.Style {
    return .{ .width = .{ .points = size }, .height = .{ .points = size }, .shrink = 0 };
}

pub fn add(builder: *gpuzi.Builder, icon: Icon, size: f32, color: gpuzi.Color) !void {
    try builder.leaf(.{ .style = box(size), .image = icons.get(icon), .tint = color });
}

/// `opacity` is less than one for a file that is not the active one.
pub fn add_kind(builder: *gpuzi.Builder, kind: Kind, size: f32, opacity: f32) !void {
    try builder.leaf(.{ .style = box(size), .image = kinds.get(kind), .tint = .{ .red = 255, .green = 255, .blue = 255 }, .opacity = opacity });
}

test "the kind of a file comes from its end" {
    try std.testing.expectEqual(Kind.rust, Kind.of("lib/main.rs"));
    try std.testing.expectEqual(Kind.toml, Kind.of("go.mod"));
    try std.testing.expectEqual(Kind.file, Kind.of("Makefile"));
}
