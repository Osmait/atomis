//! Calls to the program while it serves: the routes that its code declares, a request made from what
//! somebody wrote, and the answers that came. Nothing here touches the network.
const std = @import("std");
const net = @import("net.zig");
const Allocator = std.mem.Allocator;

pub const Method = enum { GET, POST, PUT, PATCH, DELETE };

/// Longer than the 30 s of the proxy of the server, so a program that never answers gets the words of
/// the proxy. This one is for an answer that never ends.
pub const limit_ms = 60_000;
const history_max = 30;
/// What is shown of an answer. The rest is only counted.
const shown_max = 200_000;

// The routes --------------------------------------------------------------------------------------

/// A route. The method is "ANY" if the code does not say one.
pub const Route = struct {
    method: []const u8,
    path: []const u8,
    file: []const u8,
    line: u32,
    /// What declares it.
    via: []const u8,
};

pub const Source = struct { path: []const u8, source: []const u8 };

const quotes = "\"'`";
const methods_of_calls = [_][]const u8{ "GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS", "ALL" };
const methods_spelled = methods_of_calls[0..5];

fn is_word(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn skip(line: []const u8, at: usize) usize {
    var now = at;
    while (now < line.len and (line[now] == ' ' or line[now] == '\t')) now += 1;
    return now;
}

/// The place after `text`, if it is there.
fn after(line: []const u8, at: usize, text: []const u8) ?usize {
    return if (at <= line.len and std.mem.startsWith(u8, line[at..], text)) at + text.len else null;
}

const Literal = struct { text: []const u8, end: usize };

/// The text between quotes that comes next, after some spaces.
fn literal(line: []const u8, from: usize, signs: []const u8) ?Literal {
    const start = skip(line, from);
    if (start >= line.len or std.mem.findScalar(u8, signs, line[start]) == null) return null;
    const end = std.mem.findAnyPos(u8, line, start + 1, signs) orelse return null;
    return .{ .text = line[start + 1 .. end], .end = end + 1 };
}

fn path_literal(line: []const u8, from: usize, signs: []const u8) ?Literal {
    const found = literal(line, from, signs) orelse return null;
    return if (std.mem.startsWith(u8, found.text, "/")) found else null;
}

fn word_at(line: []const u8, at: usize) []const u8 {
    var end = at;
    while (end < line.len and is_word(line[end])) end += 1;
    return line[at..end];
}

/// The method that a name is, in letters of any size.
fn method_named(name: []const u8, all: []const []const u8) ?[]const u8 {
    for (all) |one| if (std.ascii.eqlIgnoreCase(one, name)) return if (std.mem.eql(u8, one, "ALL")) "ANY" else one;
    return null;
}

const Finder = struct {
    arena: Allocator,
    list: std.ArrayList(Route) = .empty,
    file: []const u8 = "",
    line: u32 = 0,

    fn add(finder: *Finder, method: []const u8, path: []const u8, via: []const u8) !void {
        for (finder.list.items) |*one| {
            if (std.mem.eql(u8, one.method, method) and std.mem.eql(u8, one.path, path)) return;
        }
        try finder.list.append(finder.arena, .{
            .method = try finder.arena.dupe(u8, method),
            .path = try finder.arena.dupe(u8, path),
            .file = finder.file,
            .line = finder.line,
            .via = via,
        });
    }

    /// `app.get("/x", …)`: express, fastify, gin, chi, cpp-httplib.
    fn calls(finder: *Finder, line: []const u8) !void {
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, line, at, '.')) |dot| {
            at = dot + 1;
            if (dot == 0 or !is_word(line[dot - 1])) continue;
            const name = word_at(line, at);
            const open = after(line, at + name.len, "(") orelse continue;
            const method = if (std.mem.eql(u8, name, "Any")) "ANY" else method_named(name, &methods_of_calls) orelse continue;
            const path = path_literal(line, open, quotes) orelse continue;
            try finder.add(method, path.text, "route");
        }
    }

    /// `HandleFunc("GET /x", …)` or `Handle("/x", …)` of net/http.
    fn handles(finder: *Finder, line: []const u8) !void {
        for ([_][]const u8{ ".HandleFunc(", ".Handle(" }) |sign| {
            var at: usize = 0;
            while (std.mem.findPos(u8, line, at, sign)) |found| {
                at = found + sign.len;
                const all = literal(line, at, "\"") orelse continue;
                const slash = std.mem.findScalar(u8, all.text, '/') orelse continue;
                const method = std.mem.trim(u8, all.text[0..slash], " ");
                for (method) |byte| {
                    if (!std.ascii.isUpper(byte)) break;
                } else try finder.add(if (method.len > 0) method else "ANY", all.text[slash..], "net/http");
            }
        }
    }

    /// `@app.get("/x")` of FastAPI, and `@app.route("/x", methods=[…])` of Flask, whose list may be in
    /// the lines below.
    fn decorators(finder: *Finder, line: []const u8, rest: []const u8) !void {
        const start = after(line, skip(line, 0), "@") orelse return;
        const dot = start + word_at(line, start).len;
        const name_at = after(line, dot, ".") orelse return;
        if (dot == start) return;
        const name = word_at(line, name_at);
        const open = after(line, name_at + name.len, "(") orelse return;
        const path = path_literal(line, open, "\"'") orelse return;
        if (method_named(name, &methods_of_calls)) |method| return finder.add(method, path.text, "fastapi");
        if (!std.mem.eql(u8, name, "route")) return;
        const call = first_lines(rest, 4);
        var listed: []const u8 = "'GET'";
        if (std.mem.find(u8, call, "methods")) |at| if (std.mem.findScalarPos(u8, call, at, '[')) |from| {
            if (std.mem.findScalarPos(u8, call, from, ']')) |end| listed = call[from + 1 .. end];
        };
        var at: usize = 0;
        while (std.mem.findAnyPos(u8, listed, at, "\"'")) |from| {
            const one = literal(listed, from, "\"'") orelse return;
            at = one.end;
            const method = try std.ascii.allocUpperString(finder.arena, one.text);
            try finder.add(method, path.text, "flask");
        }
    }

    /// `self.path == "/x"` inside of `do_GET` of http.server.
    fn paths_of_self(finder: *Finder, line: []const u8, method: ?[]const u8) !void {
        const own = method orelse return;
        const sign = "self.path";
        var at: usize = 0;
        while (std.mem.findPos(u8, line, at, sign)) |found| {
            at = found + sign.len;
            const next = after(line, skip(line, at), "==") orelse after(line, at, ".startswith(") orelse continue;
            const path = path_literal(line, next, "\"'") orelse continue;
            try finder.add(own, path.text, "http.server");
        }
    }

    /// `req.method === "GET" && req.url === "/x"` of Node, in any order, or the address alone.
    fn node(finder: *Finder, line: []const u8) !void {
        const path = compared(line, ".url") orelse blk: {
            const found = std.mem.find(u8, line, ".url") orelse return;
            const next = after(line, found + 4, ".startsWith(") orelse after(line, found + 4, "?.startsWith(") orelse return;
            break :blk (literal(line, next, quotes) orelse return).text;
        };
        if (!std.mem.startsWith(u8, path, "/")) return;
        try finder.add(compared(line, ".method") orelse "ANY", path, "node:http");
    }

    /// `.route("/x", get(list).post(create))` of axum.
    fn axum(finder: *Finder, line: []const u8) !void {
        const sign = ".route(";
        const found = std.mem.find(u8, line, sign) orelse return;
        const path = path_literal(line, found + sign.len, "\"") orelse return;
        const comma = after(line, skip(line, path.end), ",") orelse return;
        var has_method = false;
        var at = comma;
        while (at < line.len) {
            const name = word_at(line, at);
            if (name.len == 0) {
                at += 1;
                continue;
            }
            at += name.len;
            if (after(line, skip(line, at), "(") == null) continue;
            for ([_][]const u8{ "get", "post", "put", "patch", "delete", "any" }) |one| if (std.mem.eql(u8, one, name)) {
                has_method = true;
                try finder.add(method_named(name, methods_spelled) orelse "ANY", path.text, "axum");
            };
        }
        if (!has_method) try finder.add("ANY", path.text, "axum");
    }

    /// `#[get("/x")]` of actix and rocket.
    fn attributes(finder: *Finder, line: []const u8) !void {
        const found = std.mem.find(u8, line, "#[") orelse return;
        const name = word_at(line, found + 2);
        const method = method_named(name, methods_spelled) orelse return;
        const open = after(line, found + 2 + name.len, "(") orelse return;
        const path = path_literal(line, open, "\"") orelse return;
        try finder.add(method, path.text, "actix");
    }

    /// `CROW_ROUTE(app, "/x").methods("POST"_method)`.
    fn crow(finder: *Finder, line: []const u8) !void {
        const found = std.mem.find(u8, line, "CROW_ROUTE(") orelse return;
        const comma = std.mem.findScalarPos(u8, line, found, ',') orelse return;
        const path = path_literal(line, comma + 1, "\"") orelse return;
        var has_method = false;
        var at = path.end;
        while (std.mem.findScalarPos(u8, line, at, '"')) |from| {
            const one = literal(line, from, "\"") orelse break;
            at = one.end;
            if (after(line, at, "_method") == null) continue;
            has_method = true;
            try finder.add(try std.ascii.allocUpperString(finder.arena, one.text), path.text, "crow");
        }
        if (!has_method) try finder.add("GET", path.text, "crow");
    }

    /// `std.mem.eql(u8, request.head.target, "/x")` of Zig.
    fn targets(finder: *Finder, line: []const u8) !void {
        const sign = ".target";
        var at: usize = 0;
        while (std.mem.findPos(u8, line, at, sign)) |found| {
            at = found + sign.len;
            const comma = after(line, skip(line, at), ",") orelse continue;
            const path = path_literal(line, comma, "\"") orelse continue;
            try finder.add("ANY", path.text, "std.http");
        }
    }

    /// `"GET /x"`, as who writes a server over a socket compares it.
    fn request_lines(finder: *Finder, line: []const u8) !void {
        var at: usize = 0;
        while (std.mem.findAnyPos(u8, line, at, "\"'")) |quote| {
            at = quote + 1;
            for (methods_spelled) |method| {
                const space = after(line, at, method) orelse continue;
                const start = after(line, space, " ") orelse continue;
                if (start >= line.len or line[start] != '/') continue;
                const end = std.mem.findAnyPos(u8, line, start, " \t\"'") orelse line.len;
                try finder.add(method, line[start..end], "request line");
            }
        }
    }

    /// `("GET", "/x") =>`, or two `strcmp` in one line: a method and a path, each one between quotes.
    fn pairs(finder: *Finder, line: []const u8) !void {
        var method: ?[]const u8 = null;
        var path: ?[]const u8 = null;
        for (line, 0..) |byte, at| {
            if (byte != '"' and byte != '\'') continue;
            const one = literal(line, at, "\"'") orelse continue;
            if (method == null) for (methods_spelled) |own| if (std.mem.eql(u8, own, one.text)) {
                method = own;
            };
            if (path == null and is_plain_path(one.text)) path = one.text;
        }
        try finder.add(method orelse return, path orelse return, "hand-written");
    }
};

fn is_plain_path(text: []const u8) bool {
    if (!std.mem.startsWith(u8, text, "/")) return false;
    for (text) |byte| if (!is_word(byte) and std.mem.findScalar(u8, "-./{}:", byte) == null) return false;
    return true;
}

/// The text that a field is compared with.
fn compared(line: []const u8, name: []const u8) ?[]const u8 {
    var at: usize = 0;
    while (std.mem.findPos(u8, line, at, name)) |found| {
        at = found + name.len;
        const sign = skip(line, at);
        const next = after(line, sign, "===") orelse after(line, sign, "==") orelse continue;
        return (literal(line, next, quotes) orelse continue).text;
    }
    return null;
}

fn first_lines(text: []const u8, count: usize) []const u8 {
    var end: usize = 0;
    for (0..count) |_| end = (std.mem.findScalarPos(u8, text, end, '\n') orelse return text) + 1;
    return text[0..end];
}

/// The method of a `def do_GET(…)`. Null if the line has no function, and "" if it has another one.
fn method_of_def(line: []const u8) ?[]const u8 {
    const start = after(line, skip(line, 0), "def ") orelse return null;
    const name = word_at(line, skip(line, start));
    if (!std.mem.startsWith(u8, name, "do_")) return "";
    for (methods_of_calls[0..7]) |one| if (std.mem.eql(u8, one, name[3..])) return one;
    return "";
}

/// Every route of some files, in their order. It reads how a route is registered, which is the same in
/// every framework, and misses the ones that are made while the program runs.
pub fn routes_of(arena: Allocator, files: []const Source) ![]Route {
    const End = enum { ts, js, mjs, py, go, rs, c, h, cpp, cc, hpp, zig };
    var finder: Finder = .{ .arena = arena };
    for (files) |file| {
        const extension = std.fs.path.extension(file.path);
        if (extension.len < 2) continue;
        const kind = std.meta.stringToEnum(End, extension[1..]) orelse continue;
        if (std.mem.find(u8, file.path, ".test.") != null or std.mem.find(u8, file.path, "_test.") != null) continue;
        finder.file = try arena.dupe(u8, file.path);
        finder.line = 0;
        var method: ?[]const u8 = null;
        var lines = std.mem.splitScalar(u8, file.source, '\n');
        while (lines.next()) |line| {
            finder.line += 1;
            if (kind == .py) if (method_of_def(line)) |own| {
                method = if (own.len > 0) own else null;
            };
            const start = skip(line, 0);
            if (after(line, start, "//") != null) continue;
            if (after(line, start, "#")) |next| if (after(line, next, "[") == null) continue;
            switch (kind) {
                .ts, .js, .mjs => {
                    try finder.calls(line);
                    try finder.node(line);
                },
                .py => {
                    const from = @intFromPtr(line.ptr) - @intFromPtr(file.source.ptr);
                    try finder.decorators(line, file.source[from..]);
                    try finder.paths_of_self(line, method);
                },
                .go => {
                    try finder.handles(line);
                    try finder.calls(line);
                    continue;
                },
                .rs => {
                    try finder.axum(line);
                    try finder.attributes(line);
                    try finder.request_lines(line);
                },
                .c, .h => try finder.request_lines(line),
                .cpp, .cc, .hpp => {
                    try finder.calls(line);
                    try finder.crow(line);
                    try finder.request_lines(line);
                },
                .zig => {
                    try finder.targets(line);
                    try finder.request_lines(line);
                },
            }
            try finder.pairs(line);
        }
    }
    return finder.list.items;
}

/// A path that can be sent: `:id`, `{id}` and `<int:id>` are `1`.
pub fn sample_of(arena: Allocator, path: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (at < path.len) {
        const byte = path[at];
        const close: ?usize = switch (byte) {
            '{' => std.mem.findScalarPos(u8, path, at, '}'),
            '<' => std.mem.findScalarPos(u8, path, at, '>'),
            ':' => if (word_at(path, at + 1).len > 0) at + word_at(path, at + 1).len else null,
            '*' => if (at + 1 + word_at(path, at + 1).len == path.len) return out.items else null,
            else => null,
        };
        if (close) |end| {
            try out.append(arena, '1');
            at = end + 1;
        } else {
            try out.append(arena, byte);
            at += 1;
        }
    }
    return out.items;
}

// A request ---------------------------------------------------------------------------------------

/// `/items` from `items`, `/items`, or a whole address.
pub fn path_of(arena: Allocator, written: []const u8) ![]const u8 {
    var text = std.mem.trim(u8, written, " \t\r\n");
    if (std.mem.find(u8, text, "://")) |scheme| if (std.mem.findAny(u8, text[0..scheme], "/?#") == null) {
        text = if (std.mem.findAnyPos(u8, text, scheme + 3, "/?#")) |at| text[at..] else "";
    };
    // What goes after `#` never leaves a browser.
    text = text[0 .. std.mem.findScalar(u8, text, '#') orelse text.len];
    var out: std.ArrayList(u8) = .empty;
    if (!std.mem.startsWith(u8, text, "/")) try out.append(arena, '/');
    for (text) |byte| {
        const goes_as_it_is = byte > ' ' and byte < 127 and std.mem.findScalar(u8, "\"<>`{}\\^|", byte) == null;
        if (goes_as_it_is) try out.append(arena, byte) else try out.print(arena, "%{X:0>2}", .{byte});
    }
    return out.items;
}

/// A part that is `.` or `..`, written with any letters. It could climb out of the program, and into
/// the server of Atomis.
pub fn has_dots(path: []const u8) bool {
    const own = path[0 .. std.mem.findAny(u8, path, "?#") orelse path.len];
    var at: usize = 0;
    var dots: usize = 0;
    var is_only_dots = true;
    while (at <= own.len) {
        const rest = own[at..];
        const size: usize = if (rest.len >= 3 and rest[0] == '%') 3 else 1;
        const byte: u8 = if (rest.len == 0) '/' else if (size == 3) std.fmt.parseInt(u8, rest[1..3], 16) catch 'x' else rest[0];
        if (byte == '/' or byte == '\\') {
            if (is_only_dots and (dots == 1 or dots == 2)) return true;
            dots = 0;
            is_only_dots = true;
        } else if (byte == '.') dots += 1 else is_only_dots = false;
        at += size;
    }
    return false;
}

pub const Header = struct { name: []const u8, value: []const u8 };

/// The lines `Name: value`. Any other line is left out.
pub fn headers_of(arena: Allocator, text: []const u8) ![]Header {
    var list: std.ArrayList(Header) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const value = std.mem.trim(u8, line[colon + 1 ..], " \t\r");
        if (name.len == 0) continue;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and std.mem.findScalar(u8, "!#$%&'*+.^_`|~-", byte) == null) break;
        } else {
            for (value) |byte| {
                if (byte < ' ' and byte != '\t') break;
            } else try list.append(arena, .{ .name = name, .value = value });
        }
    }
    return list.items;
}

fn looks_as_json(body: []const u8) bool {
    const text = std.mem.trimStart(u8, body, " \t\r\n");
    return text.len > 0 and (text[0] == '{' or text[0] == '[');
}

const line_max = 2_000;

fn lines_of(arena: Allocator, text: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var rest = if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
        while (rest.len > line_max) {
            var end: usize = line_max;
            while (rest[end] & 0xC0 == 0x80) end -= 1;
            try list.append(arena, rest[0..end]);
            rest = rest[end..];
        }
        try list.append(arena, rest);
    }
    return list.items;
}

/// JSON with its lines, and any other thing as it came.
fn pretty(arena: Allocator, body: []const u8, kind: []const u8) ![]const u8 {
    if (std.mem.find(u8, kind, "json") == null and !looks_as_json(body)) return body;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{ .parse_numbers = false }) catch return body;
    return std.json.Stringify.valueAlloc(arena, value, .{ .whitespace = .indent_2 });
}

/// What was asked and what came. All of its bytes are in its arena.
pub const Exchange = struct {
    arena: std.heap.ArenaAllocator.State,
    method: Method,
    path: []const u8,
    head: []const u8,
    sent: []const u8,
    ms: u64 = 0,
    /// Null if there was no answer, and `failure` says why.
    status: ?u16 = null,
    reason: []const u8 = "",
    headers: []const Header = &.{},
    body: []const u8 = "",
    /// The same, in pieces that are not too long to draw.
    lines: []const []const u8 = &.{},
    bytes: usize = 0,
    failure: []const u8 = "",

    pub fn kind(exchange: *const Exchange) []const u8 {
        for (exchange.headers) |one| if (std.ascii.eqlIgnoreCase(one.name, "content-type")) return std.mem.sliceTo(one.value, ';');
        return "";
    }
};

pub const Http = struct {
    gpa: Allocator,
    method: Method = .GET,
    /// The newest one is the first.
    past: std.ArrayList(Exchange) = .empty,
    going: ?Exchange = null,
    start_ms: u64 = 0,

    pub fn deinit(http: *Http) void {
        http.forget();
        http.past.deinit(http.gpa);
    }

    fn free(http: *Http, exchange: Exchange) void {
        exchange.arena.promote(http.gpa).deinit();
    }

    /// Another session is another program.
    pub fn forget(http: *Http) void {
        for (http.past.items) |one| http.free(one);
        http.past.clearRetainingCapacity();
        if (http.going) |one| http.free(one);
        http.going = null;
        http.method = .GET;
    }

    pub const Written = struct { path: []const u8, head: []const u8, body: []const u8 };

    /// The request for the server, whose bytes live until its answer. Null if there is nothing to send,
    /// and then the reason is in the last exchange.
    pub fn ask(http: *Http, session: []const u8, token: []const u8, written: Written, now_ms: u64) !?net.Request {
        if (http.going != null) return null;
        var arena: std.heap.ArenaAllocator = .init(http.gpa);
        errdefer arena.deinit();
        const own = arena.allocator();
        const path = try path_of(own, written.path);
        const headers = try headers_of(own, try own.dupe(u8, written.head));
        const has_body = http.method != .GET and written.body.len > 0;
        const body = if (has_body) try own.dupe(u8, written.body) else "";
        var head: std.ArrayList(u8) = .empty;
        var has_kind = false;
        for (headers) |one| {
            // The server and the length are of the connection, and not of who writes.
            for ([_][]const u8{ "host", "origin", "connection", "content-length", "transfer-encoding", "x-atomis-session" }) |taken| {
                if (std.ascii.eqlIgnoreCase(taken, one.name)) break;
            } else {
                if (std.ascii.eqlIgnoreCase(one.name, "content-type")) has_kind = true;
                try head.print(own, "{s}: {s}\r\n", .{ one.name, one.value });
            }
        }
        try head.print(own, "x-atomis-session: {s}\r\n", .{token});
        if (has_body and !has_kind) {
            try head.print(own, "Content-Type: {s}\r\n", .{if (looks_as_json(body)) "application/json" else "text/plain"});
        }
        const address = try std.fmt.allocPrint(own, "/api/sessions/{s}/http{s}", .{ session, path });
        var exchange: Exchange = .{
            .arena = undefined,
            .method = http.method,
            .path = path,
            .head = try own.dupe(u8, written.head),
            .sent = try own.dupe(u8, written.body),
        };
        if (has_dots(path)) {
            exchange.failure = "A path with . or .. could leave the program and reach Atomis itself, so it is not sent. Remove them from the path.";
            exchange.arena = arena.state;
            try http.keep(exchange);
            return null;
        }
        exchange.arena = arena.state;
        http.going = exchange;
        http.start_ms = now_ms;
        return .{ .method = @tagName(http.method), .path = address, .head = head.items, .body = body, .limit_ms = limit_ms };
    }

    fn keep(http: *Http, exchange: Exchange) !void {
        try http.past.insert(http.gpa, 0, exchange);
        if (http.past.items.len > history_max) http.free(http.past.pop().?);
    }

    /// The whole answer with its head, or with status 0 the name of what went wrong.
    pub fn hear(http: *Http, status: u16, bytes: []const u8, now_ms: u64) !void {
        var exchange = http.going orelse return;
        http.going = null;
        var arena = exchange.arena.promote(http.gpa);
        errdefer arena.deinit();
        const own = arena.allocator();
        exchange.ms = now_ms -| http.start_ms;
        try read_answer(own, &exchange, status, bytes);
        exchange.arena = arena.state;
        try http.keep(exchange);
    }

    fn read_answer(own: Allocator, exchange: *Exchange, status: u16, bytes: []const u8) !void {
        if (status == 0) {
            exchange.failure = if (std.mem.eql(u8, bytes, "TooLate"))
                "No complete answer within 60 s. A response that never ends, like a stream of server-sent events, cannot be shown here."
            else
                try std.fmt.allocPrint(own, "The request failed: {s}", .{bytes});
            return;
        }
        const whole = try own.dupe(u8, bytes);
        const end = (std.mem.find(u8, whole, "\r\n\r\n") orelse return error.WrongAnswer) + 4;
        const head = whole[0..end];
        const body = whole[end..];
        if (net.header_of(head, "x-atomis-proxy-error") != null) {
            const Said = struct { @"error": []const u8 };
            const said = std.json.parseFromSliceLeaky(Said, own, body, .{ .ignore_unknown_fields = true }) catch Said{ .@"error" = body };
            exchange.failure = said.@"error";
            return;
        }
        var headers: std.ArrayList(Header) = .empty;
        var lines = std.mem.splitSequence(u8, head[0 .. end - 4], "\r\n");
        const first = lines.next().?;
        while (lines.next()) |line| {
            const colon = std.mem.findScalar(u8, line, ':') orelse continue;
            try headers.append(own, .{ .name = line[0..colon], .value = std.mem.trim(u8, line[colon + 1 ..], " ") });
        }
        exchange.status = status;
        exchange.reason = if (first.len > 13) first[13..] else "";
        exchange.headers = headers.items;
        exchange.bytes = body.len;
        var most = @min(body.len, shown_max);
        while (most < body.len and most > 0 and body[most] & 0xC0 == 0x80) most -= 1;
        const text = try pretty(own, body[0..most], exchange.kind());
        exchange.body = if (std.unicode.utf8ValidateSlice(text)) text else try std.fmt.allocPrint(own, "{d} bytes that are not text", .{body.len});
        exchange.lines = try lines_of(own, exchange.body);
    }

    /// The last status of a route.
    pub fn status_of(http: *const Http, method: []const u8, path: []const u8) ?u16 {
        for (http.past.items) |*one| {
            if (std.mem.eql(u8, @tagName(one.method), method) and std.mem.eql(u8, std.mem.sliceTo(one.path, '?'), path)) return one.status;
        }
        return null;
    }
};

// Tests -------------------------------------------------------------------------------------------

const testing = std.testing;

fn expect_routes(path: []const u8, source: []const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const own = arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (try routes_of(own, &.{.{ .path = path, .source = source }})) |one| {
        try out.print(own, "{s} {s} {d} {s}\n", .{ one.method, one.path, one.line, one.via });
    }
    try testing.expectEqualStrings(expected, out.items);
}

test "the routes of each framework" {
    try expect_routes("main.ts",
        \\app.get("/items", list);
        \\router.post('/items', add); app.all(`/any`, x);
        \\// app.get("/not", no)
        \\if (req.method === "GET" && req.url === "/health") {}
        \\if (req.url?.startsWith("/files")) {}
        \\const other = map.get("key");
    , "GET /items 1 route\nPOST /items 2 route\nANY /any 2 route\nGET /health 4 node:http\nANY /files 5 node:http\n");
    try expect_routes("main.py",
        \\@app.get("/items/{id}")
        \\@app.route("/form",
        \\    methods=["get", "POST"])
        \\@app.route("/plain")
        \\    def do_POST(self):
        \\        if self.path == "/todos": pass
        \\    def other(self):
        \\        if self.path == "/no": pass
    , "GET /items/{id} 1 fastapi\nGET /form 2 flask\nPOST /form 2 flask\nGET /plain 4 flask\nPOST /todos 6 http.server\n");
    try expect_routes("main.go",
        \\mux.HandleFunc("GET /todos/{id}", one)
        \\http.Handle("/static/", files)
        \\r.GET("/gin", h)
        \\r.Any("/all", h)
    , "GET /todos/{id} 1 net/http\nANY /static/ 2 net/http\nGET /gin 3 route\nANY /all 4 route\n");
    try expect_routes("main.rs",
        \\    .route("/todos", get(list).post(create))
        \\#[delete("/x")]
        \\        ("GET", "/hand") => list(),
        \\    if line.starts_with("PUT /raw HTTP") {}
    , "GET /todos 1 axum\nPOST /todos 1 axum\nDELETE /x 2 actix\nGET /hand 3 hand-written\nPUT /raw 4 request line\n");
    try expect_routes("main.c", "if (strcmp(method, \"GET\") == 0 && strcmp(path, \"/todos\") == 0) {", "GET /todos 1 hand-written\n");
    try expect_routes("main.cpp", "CROW_ROUTE(app, \"/a\").methods(\"POST\"_method)([]{});\nCROW_ROUTE(app, \"/b\")", "POST /a 1 crow\nGET /b 2 crow\n");
    try expect_routes("main.zig", "if (std.mem.eql(u8, request.head.target, \"/zig\")) {}", "ANY /zig 1 std.http\n");
    try expect_routes("main_test.go", "r.GET(\"/gin\", h)", "");
    try expect_routes("notes.md", "app.get(\"/items\")", "");
}

test "a path for a route, and one that somebody wrote" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const own = arena.allocator();
    for ([_][2][]const u8{
        .{ "/a/:id/b", "/a/1/b" },
        .{ "/a/{id}", "/a/1" },
        .{ "/a/<int:id>", "/a/1" },
        .{ "/files/*path", "/files/" },
        .{ "/plain", "/plain" },
    }) |pair| try testing.expectEqualStrings(pair[1], try sample_of(own, pair[0]));
    for ([_][2][]const u8{
        .{ " items ", "/items" },
        .{ "", "/" },
        .{ "http://localhost:3000/x?y=1#z", "/x?y=1" },
        .{ "http://localhost", "/" },
        .{ "/a b\r\nHost: x", "/a%20b%0D%0AHost:%20x" },
        .{ "/ñ", "/%C3%B1" },
    }) |pair| try testing.expectEqualStrings(pair[1], try path_of(own, pair[0]));
    for ([_][]const u8{ "/..", "/a/../b", "/a/%2e%2E/b", "/./a", "/a/.%2e", "/a%2f..%2fb", "/a\\..\\b" }) |path| try testing.expect(has_dots(path));
    for ([_][]const u8{ "/", "/a.b", "/...", "/a?x=/../", "/.well-known/x", "//" }) |path| try testing.expect(!has_dots(path));
}

test "a request and its answer" {
    var http: Http = .{ .gpa = testing.allocator };
    defer http.deinit();
    http.method = .POST;
    const request = (try http.ask("id", "key", .{ .path = "todos", .head = "Accept: text/x\nnot a header\nHost: other", .body = "{\"a\":1}" }, 10)).?;
    try testing.expectEqualStrings("/api/sessions/id/http/todos", request.path);
    try testing.expectEqualStrings("Accept: text/x\r\nx-atomis-session: key\r\nContent-Type: application/json\r\n", request.head);
    try testing.expectEqual(null, try http.ask("id", "key", .{ .path = "two", .head = "", .body = "" }, 11));
    try http.hear(201, "HTTP/1.1 201 Created\r\nContent-Type: application/json; charset=utf-8\r\n\r\n{\"b\":12345678901234567890,\"a\":[1.50]}", 35);
    const last = &http.past.items[0];
    try testing.expectEqual(201, last.status);
    try testing.expectEqualStrings("Created", last.reason);
    try testing.expectEqualStrings("application/json", last.kind());
    try testing.expectEqual(25, last.ms);
    try testing.expectEqualStrings("{\n  \"b\": 12345678901234567890,\n  \"a\": [\n    1.50\n  ]\n}", last.body);
    try testing.expectEqual(201, http.status_of("POST", "/todos"));
    // One that cannot be sent, one without an answer, and one of the proxy.
    try testing.expectEqual(null, try http.ask("id", "key", .{ .path = "/../../workspaces", .head = "", .body = "" }, 40));
    try testing.expect(http.past.items[0].failure.len > 0);
    _ = (try http.ask("id", "key", .{ .path = "/", .head = "", .body = "" }, 40)).?;
    try http.hear(0, "TooLate", 60_040);
    try testing.expect(std.mem.startsWith(u8, http.past.items[0].failure, "No complete answer"));
    _ = (try http.ask("id", "key", .{ .path = "/", .head = "", .body = "" }, 40)).?;
    try http.hear(502, "HTTP/1.1 502 Bad Gateway\r\nx-atomis-proxy-error: 1\r\n\r\n{\"error\":\"nothing listens\"}", 41);
    try testing.expectEqualStrings("nothing listens", http.past.items[0].failure);
    try testing.expectEqual(4, http.past.items.len);
    // One without the end of its head leaves nothing behind.
    _ = (try http.ask("id", "key", .{ .path = "/", .head = "", .body = "" }, 40)).?;
    try testing.expectError(error.WrongAnswer, http.hear(200, "HTTP/1.1 200 OK\r\n" ++ long_head, 41));
    try testing.expectEqual(null, http.going);
    _ = (try http.ask("id", "key", .{ .path = "/", .head = "", .body = "" }, 40)).?;
    try http.hear(200, "HTTP/1.1 200 OK\r\n\r\none\r\ntwo\r\n", 41);
    const lines = http.past.items[0].lines;
    try testing.expectEqual(3, lines.len);
    try testing.expectEqualStrings("one", lines[0]);
    try testing.expectEqualStrings("two", lines[1]);
}

const long_head: [20_000]u8 = @splat('x');
