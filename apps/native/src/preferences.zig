//! What the owner chose. The server keeps it for every device, one text for each key, with the names
//! and the forms of the web version. What is only of this window stays in a file of this computer.
const std = @import("std");
const wire = @import("wire.zig");
const values = @import("values.zig");
const Language = @import("language.zig").Language;
const Allocator = std.mem.Allocator;

pub const Key = enum {
    settings,
    appearance,
    chrome,
    format,
    vim,
    input,
    language,
    scaffold,
    logs,

    pub fn name(key: Key) []const u8 {
        return switch (key) {
            .settings => "atomis.settings.v1",
            .appearance => "atomis.appearance.v1",
            .chrome => "atomis.chrome.v1",
            .format => "atomis.value-fmt.v1",
            .vim => "atomis.vim-mode.v1",
            .input => "atomis.stdin-mode.v1",
            .language => "atomis.language.v1",
            .scaffold => "atomis.scaffold.v1",
            .logs => "atomis.inline-logs.v1",
        };
    }
};

pub const Settings = struct {
    autoRun: bool = true,
    autoInspect: bool = true,
    debounceMs: u32 = 150,
    timeoutMs: u32 = 2000,
    sandbox: bool = true,
    network: bool = false,
};
pub const Chrome = struct { toolbar: bool = true, statusBar: bool = true, hideSingleTab: bool = false };
pub const InputMode = enum { text, terminal };
pub const Scaffold = enum { demo, minimal };

/// A short text with its own room, so that a copy of it is a copy.
pub fn Short(comptime most: usize) type {
    return struct {
        room: [most]u8 = @splat(0),
        count: u8 = 0,

        const Self = @This();

        pub fn of(text: []const u8) Self {
            var short: Self = .{ .count = @intCast(@min(text.len, most)) };
            @memcpy(short.room[0..short.count], text[0..short.count]);
            return short;
        }

        pub fn slice(short: *const Self) []const u8 {
            return short.room[0..short.count];
        }
    };
}

pub const font_sizes = [_]u8{ 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 22, 24 };

pub const Appearance = struct {
    theme: Short(24) = .of("mocha"),
    font: Short(24) = .of("jetbrains"),
    size: u8 = 13,
    /// The name of the key, as a browser says it.
    leader: Short(12) = .of(" "),
};

pub const Choices = struct {
    settings: Settings = .{},
    appearance: Appearance = .{},
    chrome: Chrome = .{},
    format: values.Format = .dec,
    vim: bool = true,
    input: InputMode = .text,
    language: Language = .zig,
    scaffold: Scaffold = .minimal,
    logs: bool = true,

    /// Takes a stored text. What it cannot be is the usual one.
    pub fn read(choices: *Choices, gpa: Allocator, key: Key, text: ?[]const u8) void {
        const usual: Choices = .{};
        const own = text orelse "";
        switch (key) {
            .settings => choices.settings = read_settings(gpa, own),
            .appearance => choices.appearance = read_appearance(gpa, own),
            .chrome => choices.chrome = read_flags(Chrome, gpa, own),
            .format => choices.format = std.meta.stringToEnum(values.Format, own) orelse usual.format,
            .vim => choices.vim = !std.mem.eql(u8, own, "false"),
            .input => choices.input = std.meta.stringToEnum(InputMode, own) orelse usual.input,
            .language => choices.language = Language.of(own) orelse usual.language,
            .scaffold => choices.scaffold = std.meta.stringToEnum(Scaffold, own) orelse usual.scaffold,
            .logs => choices.logs = !std.mem.eql(u8, own, "false"),
        }
    }

    pub fn write(choices: *const Choices, gpa: Allocator, key: Key) ![]u8 {
        const own = &choices.settings;
        return switch (key) {
            .settings => wire.write(gpa, .{
                .autoRun = own.autoRun,
                .autoInspect = own.autoInspect,
                .debounceMs = own.debounceMs,
                .timeoutMs = own.timeoutMs,
                .manualProbeIds = [0][]const u8{},
                .sandbox = own.sandbox,
                .network = own.network,
            }),
            .appearance => wire.write(gpa, .{
                .theme = choices.appearance.theme.slice(),
                .font = choices.appearance.font.slice(),
                .fontSize = choices.appearance.size,
                .leader = choices.appearance.leader.slice(),
            }),
            .chrome => wire.write(gpa, choices.chrome),
            .format => gpa.dupe(u8, @tagName(choices.format)),
            .vim => gpa.dupe(u8, if (choices.vim) "true" else "false"),
            .input => gpa.dupe(u8, @tagName(choices.input)),
            .language => gpa.dupe(u8, @tagName(choices.language)),
            .scaffold => gpa.dupe(u8, @tagName(choices.scaffold)),
            .logs => gpa.dupe(u8, if (choices.logs) "true" else "false"),
        };
    }
};

fn object_of(gpa: Allocator, text: []const u8) ?std.json.Parsed(std.json.Value) {
    const parsed = std.json.parseFromSlice(std.json.Value, gpa, text, .{}) catch return null;
    if (parsed.value == .object) return parsed;
    parsed.deinit();
    return null;
}

/// The fields that are of the right kind. The others are the usual ones.
fn read_flags(comptime T: type, gpa: Allocator, text: []const u8) T {
    var flags: T = .{};
    const parsed = object_of(gpa, text) orelse return flags;
    defer parsed.deinit();
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (@FieldType(T, name) != bool) continue;
        if (parsed.value.object.get(name)) |found| {
            if (found == .bool) @field(flags, name) = found.bool;
        }
    }
    return flags;
}

fn number_in(object: *const std.json.ObjectMap, name: []const u8) ?f64 {
    return switch (object.get(name) orelse return null) {
        .integer => |whole| @floatFromInt(whole),
        .float => |number| if (std.math.isFinite(number)) number else null,
        else => null,
    };
}

fn read_settings(gpa: Allocator, text: []const u8) Settings {
    var settings = read_flags(Settings, gpa, text);
    const parsed = object_of(gpa, text) orelse return settings;
    defer parsed.deinit();
    // 400 was the usual one before, and not a choice of anybody.
    if (number_in(&parsed.value.object, "debounceMs")) |ms| {
        if (ms != 400) settings.debounceMs = @trunc(std.math.clamp(@round(ms), 100, 500));
    }
    if (number_in(&parsed.value.object, "timeoutMs")) |ms| settings.timeoutMs = @trunc(std.math.clamp(@round(ms), 100, 10_000));
    return settings;
}

fn read_appearance(gpa: Allocator, text: []const u8) Appearance {
    var appearance: Appearance = .{};
    const parsed = object_of(gpa, text) orelse return appearance;
    defer parsed.deinit();
    const object = &parsed.value.object;
    if (object.get("theme")) |found| {
        if (found == .string and found.string.len <= 24) appearance.theme = .of(found.string);
    }
    if (object.get("font")) |found| {
        if (found == .string and found.string.len <= 24) appearance.font = .of(found.string);
    }
    if (number_in(object, "fontSize")) |size| {
        for (font_sizes) |one| if (size == @as(f64, @floatFromInt(one))) {
            appearance.size = one;
        };
    }
    if (object.get("leader")) |found| {
        if (found == .string) appearance.leader = .of(leader_of(found.string));
    }
    return appearance;
}

/// A key that can be the leader: the ones of before had names of their own, and some keys cannot be it.
fn leader_of(stored: []const u8) []const u8 {
    const old = [_][2][]const u8{ .{ "space", " " }, .{ "comma", "," }, .{ "backslash", "\\" } };
    for (old) |one| if (std.mem.eql(u8, stored, one[0])) return one[1];
    return if (is_leader(stored)) stored else " ";
}

pub fn is_leader(key: []const u8) bool {
    if ((std.unicode.utf8CountCodepoints(key) catch return false) == 1) return true;
    const named = [_][]const u8{
        "Tab",    "Enter",    "Backspace", "Delete",    "Insert",    "Home",       "End",
        "PageUp", "PageDown", "ArrowUp",   "ArrowDown", "ArrowLeft", "ArrowRight",
    };
    for (named) |one| if (std.mem.eql(u8, key, one)) return true;
    if (key.len < 2 or key[0] != 'F') return false;
    const number = std.fmt.parseInt(u8, key[1..], 10) catch return false;
    return number >= 1 and number <= 24;
}

const save_wait_ms = 400;
const save_wait_most_ms = 30_000;

/// The choices, and which of them the server does not have yet.
pub const Preferences = struct {
    gpa: Allocator,
    now: Choices = .{},
    /// Nothing goes to the server before its values came: the usual ones would go over the good ones.
    is_known: bool = false,
    /// To know which news are only an echo of what this window saved.
    origin: [16]u8,
    waiting: std.EnumSet(Key) = .empty,
    going: std.EnumSet(Key) = .empty,
    /// Another device changed them after this window did, so an echo is the last word about them.
    overtaken: std.EnumSet(Key) = .empty,
    save_ms: ?u64 = null,
    failures: u5 = 0,

    pub fn changed(own: *Preferences, key: Key, now_ms: u64) void {
        if (!own.is_known) return;
        own.waiting.insert(key);
        own.overtaken.remove(key);
        own.save_ms = now_ms + save_wait_ms;
    }

    /// What to send now, for the owner to free, or null.
    pub fn next_save(own: *Preferences, now_ms: u64) !?[]u8 {
        if ((own.save_ms orelse return null) > now_ms) return null;
        return own.save();
    }

    pub fn save(own: *Preferences) !?[]u8 {
        // One at a time: two of them could arrive in the other order.
        if (own.going.count() > 0) return null;
        own.save_ms = null;
        if (own.waiting.count() == 0) return null;
        var arena: std.heap.ArenaAllocator = .init(own.gpa);
        defer arena.deinit();
        var map: std.json.ObjectMap = .empty;
        var each = own.waiting.iterator();
        while (each.next()) |key| try map.put(arena.allocator(), key.name(), .{ .string = try own.now.write(arena.allocator(), key) });
        const body = try wire.write(own.gpa, .{ .preferences = std.json.Value{ .object = map }, .origin = &own.origin });
        own.going = own.waiting;
        own.waiting = .empty;
        return body;
    }

    pub fn saved(own: *Preferences, is_good: bool, now_ms: u64) void {
        if (is_good) {
            own.failures = 0;
            if (own.waiting.count() > 0 and own.save_ms == null) own.save_ms = now_ms;
        } else {
            own.failures = @min(own.failures + 1, 10);
            var again = own.going;
            again.setIntersection(own.overtaken.complement());
            own.waiting.setUnion(again);
            own.save_ms = now_ms + @min(@as(u64, save_wait_ms) << own.failures, save_wait_most_ms);
        }
        own.going = .empty;
    }

    /// The values of the server, all of them or the ones that changed. True if something is different.
    pub fn hear(own: *Preferences, values_of: std.json.Value, origin: ?[]const u8, is_all: bool) bool {
        if (values_of != .object) return false;
        const is_echo = origin != null and std.mem.eql(u8, origin.?, &own.origin);
        const before = own.now;
        for (std.enums.values(Key)) |key| {
            const found = values_of.object.get(key.name());
            if (found == null and !is_all) continue;
            if (own.waiting.contains(key) or own.going.contains(key)) {
                if (is_echo or is_all) continue;
                own.overtaken.insert(key);
                own.waiting.remove(key);
            } else if (is_echo and !own.overtaken.contains(key)) continue;
            if (!is_echo and !is_all) own.overtaken.insert(key);
            const text: ?[]const u8 = if (found != null and found.? == .string) found.?.string else null;
            own.now.read(own.gpa, key, text);
        }
        own.is_known = true;
        return !std.meta.eql(before, own.now);
    }
};

// Of this window ----------------------------------------------------------------------------------

pub const Dock = enum { right, bottom };
pub const Layout = struct { dock: Dock = .right, treeOpen: bool = true, termOpen: bool = true, termMax: bool = false, zen: bool = false };

/// What the web version keeps in the browser.
pub const Local = struct {
    layout: Layout = .{},
    /// The workspace that was open, or none.
    workspace: Short(64) = .{},

    const Stored = struct { layout: Layout = .{}, workspace: []const u8 = "" };

    pub fn read(gpa: Allocator, text: []const u8) Local {
        const parsed = wire.parse(Stored, gpa, text) catch return .{};
        defer parsed.deinit();
        return .{ .layout = parsed.value.layout, .workspace = .of(parsed.value.workspace) };
    }

    pub fn write(local: *const Local, gpa: Allocator) ![]u8 {
        return wire.write(gpa, Stored{ .layout = local.layout, .workspace = local.workspace.slice() });
    }
};

const testing = std.testing;

test "what the web version stored is read, and what makes no sense is the usual" {
    const gpa = testing.allocator;
    var choices: Choices = .{};
    choices.read(gpa, .settings,
        \\{"autoRun":false,"debounceMs":400,"timeoutMs":99999,"network":"yes","manualProbeIds":["a"]}
    );
    try testing.expectEqual(Settings{ .autoRun = false, .timeoutMs = 10_000 }, choices.settings);
    choices.read(gpa, .appearance,
        \\{"theme":"nord","font":"fira","fontSize":21,"leader":"comma"}
    );
    try testing.expectEqualStrings("nord", choices.appearance.theme.slice());
    try testing.expectEqual(13, choices.appearance.size);
    try testing.expectEqualStrings(",", choices.appearance.leader.slice());
    choices.read(gpa, .chrome, "not json");
    choices.read(gpa, .vim, "false");
    choices.read(gpa, .language, "rust");
    choices.read(gpa, .format, "hex");
    try testing.expect(choices.chrome.toolbar and !choices.vim);
    for (std.enums.values(Key)) |key| {
        const text = try choices.write(gpa, key);
        defer gpa.free(text);
        var again = choices;
        again.read(gpa, key, text);
        try testing.expectEqual(choices, again);
    }
    try testing.expect(is_leader("F12") and is_leader("ñ") and !is_leader("F25") and !is_leader("Shift"));
}

fn heard(own: *Preferences, text: []const u8, origin: ?[]const u8, is_all: bool) !bool {
    const parsed = try wire.parse(std.json.Value, testing.allocator, text);
    defer parsed.deinit();
    return own.hear(parsed.value, origin, is_all);
}

test "saves go together, one at a time, and another device wins what it changed last" {
    const gpa = testing.allocator;
    var own: Preferences = .{ .gpa = gpa, .origin = @splat('a') };
    own.now.vim = false;
    own.changed(.vim, 0);
    try testing.expectEqual(null, own.save_ms);
    try testing.expect(try heard(&own, "{}", null, true));
    own.now.vim = false;
    own.changed(.vim, 0);
    own.now.format = .hex;
    own.changed(.format, 100);
    try testing.expectEqual(null, try own.next_save(400));
    const body = (try own.next_save(500)).?;
    defer gpa.free(body);
    try testing.expectEqualStrings("{\"preferences\":{\"atomis.value-fmt.v1\":\"hex\",\"atomis.vim-mode.v1\":\"false\"},\"origin\":\"aaaaaaaaaaaaaaaa\"}", body);
    // While it goes, another device changes one of them, and the save fails.
    try testing.expect(try heard(&own, "{\"atomis.value-fmt.v1\":\"bin\"}", "b", false));
    own.saved(false, 1000);
    try testing.expect(own.waiting.contains(.vim) and !own.waiting.contains(.format));
    try testing.expectEqual(1800, own.save_ms);
    const again = (try own.next_save(1800)).?;
    defer gpa.free(again);
    // The echo of what this window saved changes nothing.
    try testing.expect(!try heard(&own, "{\"atomis.vim-mode.v1\":\"true\"}", &own.origin, false));
    own.saved(true, 1900);
    try testing.expect(!try heard(&own, "{\"atomis.vim-mode.v1\":\"true\"}", &own.origin, false));
    try testing.expect(try heard(&own, "{\"atomis.vim-mode.v1\":\"true\"}", "b", false));
    try testing.expectEqual(null, own.save_ms);
}

test "what is of this window" {
    const gpa = testing.allocator;
    var local: Local = .{ .workspace = .of("abc") };
    local.layout.dock = .bottom;
    local.layout.zen = true;
    const text = try local.write(gpa);
    defer gpa.free(text);
    try testing.expectEqual(local, Local.read(gpa, text));
    try testing.expectEqual(Local{}, Local.read(gpa, "?"));
}
