//! What talks with the server of Atomis, on 127.0.0.1: requests of HTTP and WebSockets. Each one has a
//! thread, which leaves what it hears in an `Inbox` and wakes the window. The window never waits.
const std = @import("std");
const gpuzi = @import("gpuzi");
const frames = @import("frames.zig");
const Allocator = std.mem.Allocator;
const system = std.c;

/// Between two looks at whether somebody wants to end a request.
const slice_ms = 50;
/// What waits for the window before a socket stops reading.
const waiting_max = 32 << 20;

pub const Lock = struct {
    mutex: system.pthread_mutex_t = .{},

    pub fn lock(self: *Lock) void {
        std.debug.assert(system.pthread_mutex_lock(&self.mutex) == .SUCCESS);
    }

    pub fn unlock(self: *Lock) void {
        std.debug.assert(system.pthread_mutex_unlock(&self.mutex) == .SUCCESS);
    }
};

pub const News = struct {
    kind: Kind,
    /// Of the socket or of the request.
    id: u32 = 0,
    /// The status of HTTP, the number that a socket closed with, or the port of the server.
    code: u16 = 0,
    /// For `Inbox.free`.
    bytes: []u8 = &.{},

    pub const Kind = enum {
        /// The server listens in the port `code`.
        started,
        /// The server ended, or never started. Its last lines are the bytes.
        ended,
        /// A socket is open.
        opened,
        message,
        closed,
        /// Of a request. The code is zero if nobody answered, and then the bytes say why.
        answered,
        /// The files of this computer were read.
        arrived,
    };
};

/// What the threads heard and the window did not read yet.
pub const Inbox = struct {
    gpa: Allocator,
    lock: Lock = .{},
    list: std.ArrayList(News) = .empty,
    bytes: usize = 0,
    end: ?gpuzi.ChannelEnd = null,
    is_told: bool = false,

    pub fn deinit(inbox: *Inbox) void {
        for (inbox.list.items) |one| inbox.gpa.free(one.bytes);
        inbox.list.deinit(inbox.gpa);
    }

    /// Takes the bytes. Without memory it is lost, as it would be with the socket.
    pub fn push(inbox: *Inbox, news: News) void {
        inbox.lock.lock();
        defer inbox.lock.unlock();
        inbox.list.append(inbox.gpa, news) catch return inbox.gpa.free(news.bytes);
        inbox.bytes += news.bytes.len;
        if (inbox.is_told) return;
        inbox.is_told = true;
        if (inbox.end) |end| end.send_or_drop("\n");
    }

    pub fn push_copy(inbox: *Inbox, news: News) void {
        var copy = news;
        copy.bytes = inbox.gpa.dupe(u8, news.bytes) catch return;
        inbox.push(copy);
    }

    /// Everything that there is, for `free_all`.
    pub fn take(inbox: *Inbox) []News {
        inbox.lock.lock();
        defer inbox.lock.unlock();
        inbox.is_told = false;
        inbox.bytes = 0;
        return inbox.list.toOwnedSlice(inbox.gpa) catch &.{};
    }

    pub fn free_all(inbox: *Inbox, list: []News) void {
        for (list) |one| inbox.gpa.free(one.bytes);
        inbox.gpa.free(list);
    }

    fn is_full(inbox: *Inbox) bool {
        inbox.lock.lock();
        defer inbox.lock.unlock();
        return inbox.bytes > waiting_max;
    }
};

const is_mac = @import("builtin").os.tag.isDarwin();

fn random_bytes(comptime count: usize) [count]u8 {
    var bytes: [count]u8 = undefined;
    if (is_mac) {
        system.arc4random_buf(&bytes, count);
    } else std.debug.assert(system.getrandom(&bytes, count, 0) == count);
    return bytes;
}

/// A name that nobody else has, of 16 letters.
pub fn random_name() [16]u8 {
    return std.fmt.bytesToHex(random_bytes(8), .lower);
}

/// macOS takes no flags with the kind of a socket, so it says after it that programs do not get it.
fn open_socket() system.fd_t {
    if (!is_mac) return system.socket(system.AF.INET, system.SOCK.STREAM | system.SOCK.CLOEXEC, 0);
    const socket = system.socket(system.AF.INET, system.SOCK.STREAM, 0);
    if (socket >= 0) _ = system.fcntl(socket, system.F.SETFD, @as(c_int, system.FD_CLOEXEC));
    return socket;
}

fn connect(port: u16) !system.fd_t {
    const socket = open_socket();
    if (socket < 0) return error.NoSocket;
    errdefer _ = system.close(socket);
    var address: system.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = std.mem.nativeToBig(u32, 0x7F00_0001),
    };
    if (system.connect(socket, @ptrCast(&address), @sizeOf(system.sockaddr.in)) != 0) return error.NoServer;
    const one: c_int = 1;
    _ = system.setsockopt(socket, system.IPPROTO.TCP, system.TCP.NODELAY, &one, @sizeOf(c_int));
    const flags = system.fcntl(socket, system.F.GETFL);
    const quiet: c_int = @bitCast(system.O{ .NONBLOCK = true });
    if (system.fcntl(socket, system.F.SETFL, flags | quiet) != 0) return error.NoSocket;
    return socket;
}

/// How many bytes, zero at the end, or null if it has to wait.
fn receive(socket: system.fd_t, room: []u8) !?usize {
    const got = system.read(socket, room.ptr, room.len);
    if (got >= 0) return @intCast(got);
    return switch (system.errno(got)) {
        .AGAIN, .INTR => null,
        else => error.Lost,
    };
}

fn send(socket: system.fd_t, bytes: []const u8) !usize {
    const sent = system.send(socket, bytes.ptr, bytes.len, system.MSG.NOSIGNAL);
    if (sent >= 0) return @intCast(sent);
    return switch (system.errno(sent)) {
        .AGAIN, .INTR => 0,
        else => error.Lost,
    };
}

fn wait(socket: system.fd_t, events: i16, milliseconds: c_int) i16 {
    var polled = [_]system.pollfd{.{ .fd = socket, .events = events, .revents = 0 }};
    return if (system.poll(&polled, 1, milliseconds) > 0) polled[0].revents else 0;
}

pub fn now_ms() u64 {
    var time: system.timespec = undefined;
    std.debug.assert(system.clock_gettime(.MONOTONIC, &time) == 0);
    return @as(u64, @intCast(time.sec)) * 1000 + @as(u64, @intCast(time.nsec)) / std.time.ns_per_ms;
}

// HTTP --------------------------------------------------------------------------------------------

pub const Request = struct {
    method: []const u8 = "GET",
    path: []const u8,
    /// More lines of the head, each one with its end.
    head: []const u8 = "",
    body: []const u8 = "",
    limit_ms: u64 = 30_000,
};

pub const Answer = struct {
    status: u16,
    /// The head and the body are in `bytes`, which is for `free`.
    bytes: []u8,
    head: []const u8,
    body: []const u8,
};

/// Asks and waits. `is_ending` stops it.
pub fn ask(gpa: Allocator, port: u16, request: Request, is_ending: *const std.atomic.Value(bool)) !Answer {
    const socket = try connect(port);
    defer _ = system.close(socket);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.print(gpa, "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://127.0.0.1:{d}\r\nConnection: close\r\n{s}", .{
        request.method, request.path, port, port, request.head,
    });
    if (request.body.len > 0 or !std.mem.eql(u8, request.method, "GET")) {
        try out.print(gpa, "Content-Length: {d}\r\n", .{request.body.len});
        // Without its kind, the server of Atomis takes a body for an empty one, and says nothing.
        if (request.body.len > 0 and header_of(request.head, "content-type") == null) try out.appendSlice(gpa, "Content-Type: application/json\r\n");
    }
    try out.appendSlice(gpa, "\r\n");
    try out.appendSlice(gpa, request.body);
    const end_ms = now_ms() + request.limit_ms;
    var sent: usize = 0;
    while (sent < out.items.len) {
        if (is_ending.load(.acquire)) return error.Ended;
        if (now_ms() > end_ms) return error.TooLate;
        sent += try send(socket, out.items[sent..]);
        if (sent < out.items.len) _ = wait(socket, system.POLL.OUT, slice_ms);
    }
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    while (true) {
        if (is_ending.load(.acquire)) return error.Ended;
        if (now_ms() > end_ms) return error.TooLate;
        if (wait(socket, system.POLL.IN, slice_ms) == 0) continue;
        try got.ensureUnusedCapacity(gpa, 16_384);
        const count = (try receive(socket, got.unusedCapacitySlice())) orelse continue;
        if (count == 0) break;
        got.items.len += count;
        if (is_whole(got.items)) break;
    }
    return answer_of(gpa, got.items);
}

fn head_end(bytes: []const u8) ?usize {
    return (std.mem.find(u8, bytes, "\r\n\r\n") orelse return null) + 4;
}

/// The value of a line of a head.
pub fn header_of(head: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, head, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(line[0..colon], name)) return std.mem.trim(u8, line[colon + 1 ..], " ");
    }
    return null;
}

/// A server that keeps the connection does not end it, so its size says when.
fn is_whole(bytes: []const u8) bool {
    const end = head_end(bytes) orelse return false;
    const size = header_of(bytes[0..end], "content-length") orelse return false;
    return bytes.len - end >= std.fmt.parseInt(usize, size, 10) catch return false;
}

pub fn answer_of(gpa: Allocator, got: []const u8) !Answer {
    const end = head_end(got) orelse return error.WrongAnswer;
    const head = got[0..end];
    if (!std.mem.startsWith(u8, head, "HTTP/1.") or head.len < 12) return error.WrongAnswer;
    const status = std.fmt.parseInt(u16, head[9..12], 10) catch return error.WrongAnswer;
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    try body.appendSlice(gpa, head);
    const way = header_of(head, "transfer-encoding") orelse "";
    if (std.ascii.eqlIgnoreCase(way, "chunked")) {
        var rest = got[end..];
        while (true) {
            const line_end = std.mem.find(u8, rest, "\r\n") orelse return error.WrongAnswer;
            const digits = std.mem.sliceTo(rest[0..line_end], ';');
            const size = std.fmt.parseInt(usize, std.mem.trim(u8, digits, " "), 16) catch return error.WrongAnswer;
            rest = rest[line_end + 2 ..];
            if (size == 0) break;
            if (rest.len < size + 2) return error.WrongAnswer;
            try body.appendSlice(gpa, rest[0..size]);
            rest = rest[size + 2 ..];
        }
    } else if (header_of(head, "content-length")) |text| {
        const size = std.fmt.parseInt(usize, text, 10) catch return error.WrongAnswer;
        if (got.len - end < size) return error.WrongAnswer;
        try body.appendSlice(gpa, got[end..][0..size]);
    } else try body.appendSlice(gpa, got[end..]);
    const bytes = try body.toOwnedSlice(gpa);
    return .{ .status = status, .bytes = bytes, .head = bytes[0..end], .body = bytes[end..] };
}

/// The requests that wait for an answer, each one in its thread.
pub const Requests = struct {
    inbox: *Inbox,
    is_ending: std.atomic.Value(bool) = .init(false),
    waiting: std.atomic.Value(u32) = .init(0),

    const Job = struct { requests: *Requests, id: u32, port: u16, request: Request, has_head: bool };

    /// The inbox hears of it with this number. The bytes are the body, or with `has_head` all of it.
    pub fn start(requests: *Requests, id: u32, port: u16, request: Request, has_head: bool) !void {
        const gpa = requests.inbox.gpa;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        var copy = request;
        copy.method = try gpa.dupe(u8, request.method);
        errdefer gpa.free(copy.method);
        copy.path = try gpa.dupe(u8, request.path);
        errdefer gpa.free(copy.path);
        copy.head = try gpa.dupe(u8, request.head);
        errdefer gpa.free(copy.head);
        copy.body = try gpa.dupe(u8, request.body);
        errdefer gpa.free(copy.body);
        job.* = .{ .requests = requests, .id = id, .port = port, .request = copy, .has_head = has_head };
        _ = requests.waiting.fetchAdd(1, .acq_rel);
        errdefer _ = requests.waiting.fetchSub(1, .acq_rel);
        const thread = try std.Thread.spawn(.{}, run, .{job});
        thread.detach();
    }

    fn run(job: *Job) void {
        const requests = job.requests;
        const gpa = requests.inbox.gpa;
        if (ask(gpa, job.port, job.request, &requests.is_ending)) |answer| {
            defer gpa.free(answer.bytes);
            const bytes = if (job.has_head) answer.bytes else answer.body;
            requests.inbox.push_copy(.{ .kind = .answered, .id = job.id, .code = answer.status, .bytes = @constCast(bytes) });
        } else |failure| {
            requests.inbox.push_copy(.{ .kind = .answered, .id = job.id, .bytes = @constCast(@errorName(failure)) });
        }
        gpa.free(job.request.method);
        gpa.free(job.request.path);
        gpa.free(job.request.head);
        gpa.free(job.request.body);
        gpa.destroy(job);
        // Nothing after this: whoever waits for it frees all the rest.
        _ = requests.waiting.fetchSub(1, .acq_rel);
    }

    /// Ends them all and waits for their threads.
    pub fn stop(requests: *Requests) void {
        requests.is_ending.store(true, .release);
        while (requests.waiting.load(.acquire) > 0) _ = system.poll(undefined, 0, 1);
        requests.is_ending.store(false, .release);
    }
};

// WebSocket ---------------------------------------------------------------------------------------

/// A socket and the thread that moves its bytes. The inbox hears when it opens, each message, and
/// once that it closed.
pub const Socket = struct {
    inbox: *Inbox,
    id: u32,
    port: u16,
    path: []u8,
    thread: ?std.Thread = null,
    lock: Lock = .{},
    /// Frames that wait to go.
    out: std.ArrayList(u8) = .empty,
    /// How much of a message may wait. A server that does not read is a lost one.
    ask: system.fd_t = -1,
    asked: system.fd_t = -1,

    pub fn open(inbox: *Inbox, id: u32, port: u16, path: []const u8) !*Socket {
        const gpa = inbox.gpa;
        const socket = try gpa.create(Socket);
        errdefer gpa.destroy(socket);
        socket.* = .{ .inbox = inbox, .id = id, .port = port, .path = try gpa.dupe(u8, path) };
        errdefer gpa.free(socket.path);
        var pipe: [2]system.fd_t = undefined;
        if (system.pipe(&pipe) != 0) return error.NoPipe;
        socket.asked = pipe[0];
        socket.ask = pipe[1];
        errdefer for (pipe) |file| {
            _ = system.close(file);
        };
        // A program that this app starts must not hold them.
        for (pipe) |file| _ = system.fcntl(file, system.F.SETFD, @as(c_int, system.FD_CLOEXEC));
        socket.thread = try std.Thread.spawn(.{}, run, .{socket});
        return socket;
    }

    /// Ends it. What it said before is still in the inbox.
    pub fn close(socket: *Socket) void {
        const gpa = socket.inbox.gpa;
        _ = system.close(socket.ask);
        if (socket.thread) |thread| thread.join();
        _ = system.close(socket.asked);
        socket.out.deinit(gpa);
        gpa.free(socket.path);
        gpa.destroy(socket);
    }

    /// Goes when it can. Before the socket is open, it waits for that.
    pub fn say(socket: *Socket, text: []const u8) !void {
        try socket.say_as(.text, text);
        _ = system.write(socket.ask, "+", 1);
    }

    fn say_as(socket: *Socket, kind: frames.Kind, bytes: []const u8) !void {
        socket.lock.lock();
        defer socket.lock.unlock();
        try frames.write(socket.inbox.gpa, &socket.out, kind, bytes, random_bytes(4));
    }

    fn run(socket: *Socket) void {
        const code = socket.talk() catch |failure| blk: {
            std.log.scoped(.net).debug("socket {d}: {t}", .{ socket.id, failure });
            break :blk 1006;
        };
        socket.inbox.push(.{ .kind = .closed, .id = socket.id, .code = code });
    }

    /// Until one of the two ends it. The number that the server closed with.
    fn talk(socket: *Socket) !u16 {
        const gpa = socket.inbox.gpa;
        const file = try connect(socket.port);
        defer _ = system.close(file);
        var reader: frames.Reader = .{ .gpa = gpa };
        defer reader.deinit();
        if (try socket.shake(file, &reader)) |code| return code;
        socket.inbox.push(.{ .kind = .opened, .id = socket.id });
        var going: std.ArrayList(u8) = .empty;
        defer going.deinit(gpa);
        var gone: usize = 0;
        while (true) {
            while (try reader.next()) |message| switch (message.kind) {
                .text, .binary => socket.inbox.push_copy(.{ .kind = .message, .id = socket.id, .bytes = @constCast(message.bytes) }),
                .ping => try socket.say_as(.pong, message.bytes),
                .close => return frames.code_of(message.bytes),
                else => {},
            };
            if (gone == going.items.len) {
                going.clearRetainingCapacity();
                gone = 0;
                socket.lock.lock();
                defer socket.lock.unlock();
                std.mem.swap(std.ArrayList(u8), &going, &socket.out);
            }
            const is_full = socket.inbox.is_full();
            var polled = [_]system.pollfd{
                .{ .fd = socket.asked, .events = system.POLL.IN, .revents = 0 },
                .{ .fd = file, .events = if (is_full) 0 else system.POLL.IN, .revents = 0 },
            };
            if (gone < going.items.len) polled[1].events |= system.POLL.OUT;
            if (system.poll(&polled, polled.len, if (is_full) slice_ms else -1) < 0) continue;
            var is_closed = polled[0].revents & system.POLL.HUP != 0;
            if (polled[0].revents & system.POLL.IN != 0) {
                var words: [64]u8 = undefined;
                // For macOS the end of a pipe is something to read too, of no bytes.
                is_closed = system.read(socket.asked, &words, words.len) == 0;
            }
            if (is_closed) {
                {
                    // The last edit may still be here.
                    socket.lock.lock();
                    defer socket.lock.unlock();
                    try going.appendSlice(gpa, socket.out.items);
                }
                try say_goodbye(gpa, file, &going, gone);
                return 1000;
            }
            if (polled[1].revents & system.POLL.OUT != 0) gone += try send(file, going.items[gone..]);
            if (polled[1].revents & (system.POLL.IN | system.POLL.HUP | system.POLL.ERR) == 0) continue;
            var room: [65_536]u8 = undefined;
            const count = (try receive(file, &room)) orelse continue;
            if (count == 0) return 1006;
            try reader.add(room[0..count]);
        }
    }

    /// What was said before the end goes first, for a moment.
    fn say_goodbye(gpa: Allocator, file: system.fd_t, going: *std.ArrayList(u8), gone: usize) !void {
        try frames.write(gpa, going, .close, &.{ 0x03, 0xE8 }, random_bytes(4));
        var at = gone;
        const end_ms = now_ms() + 200;
        while (at < going.items.len and now_ms() < end_ms) {
            at += try send(file, going.items[at..]);
            if (at < going.items.len) _ = wait(file, system.POLL.OUT, slice_ms);
        }
    }

    /// Null when it is open. The code is 4000 and the status of HTTP if the server refused it.
    fn shake(socket: *Socket, file: system.fd_t, reader: *frames.Reader) !?u16 {
        const gpa = socket.inbox.gpa;
        const key = frames.key_of(random_bytes(16));
        const head = try std.fmt.allocPrint(gpa, "GET {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nOrigin: http://127.0.0.1:{d}\r\n" ++
            "Upgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n\r\n", .{
            socket.path, socket.port, socket.port, key,
        });
        defer gpa.free(head);
        var sent: usize = 0;
        while (sent < head.len) {
            sent += try send(file, head[sent..]);
            if (sent < head.len) _ = wait(file, system.POLL.OUT, slice_ms);
        }
        var got: std.ArrayList(u8) = .empty;
        defer got.deinit(gpa);
        while (true) {
            var polled = [_]system.pollfd{
                .{ .fd = socket.asked, .events = 0, .revents = 0 },
                .{ .fd = file, .events = system.POLL.IN, .revents = 0 },
            };
            if (system.poll(&polled, polled.len, 30_000) == 0) return error.TooLate;
            if (polled[0].revents & system.POLL.HUP != 0) return 1000;
            var room: [4096]u8 = undefined;
            const count = (try receive(file, &room)) orelse continue;
            if (count == 0) return error.Lost;
            try got.appendSlice(gpa, room[0..count]);
            const end = head_end(got.items) orelse {
                if (got.items.len > 65_536) return error.WrongAnswer;
                continue;
            };
            if (got.items.len < 12) return error.WrongAnswer;
            const status = std.fmt.parseInt(u16, got.items[9..12], 10) catch return error.WrongAnswer;
            if (status != 101) return 4000 + @as(u16, @min(status, 999));
            const accept = header_of(got.items[0..end], "sec-websocket-accept") orelse return error.WrongAnswer;
            if (!std.mem.eql(u8, accept, &frames.accept_of(&key))) return error.WrongAnswer;
            try reader.add(got.items[end..]);
            return null;
        }
    }
};

// Tests -------------------------------------------------------------------------------------------

const testing = std.testing;

/// A server of one connection, which answers with what somebody wrote before.
const Pretend = struct {
    file: system.fd_t,
    port: u16,

    fn start() !Pretend {
        const file = open_socket();
        var address: system.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7F00_0001) };
        if (system.bind(file, @ptrCast(&address), @sizeOf(system.sockaddr.in)) != 0) return error.NoPort;
        if (system.listen(file, 4) != 0) return error.NoPort;
        var size: system.socklen_t = @sizeOf(system.sockaddr.in);
        _ = system.getsockname(file, @ptrCast(&address), &size);
        return .{ .file = file, .port = std.mem.bigToNative(u16, address.port) };
    }

    fn accept(pretend: *const Pretend) system.fd_t {
        return system.accept(pretend.file, null, null);
    }

    fn read_head(file: system.fd_t, room: []u8) []u8 {
        var count: usize = 0;
        while (head_end(room[0..count]) == null) {
            const got = system.read(file, room.ptr + count, room.len - count);
            if (got <= 0) break;
            count += @intCast(got);
        }
        return room[0..count];
    }
};

test "a request, and the ways that a server has to end its answer" {
    const gpa = testing.allocator;
    const answers = [_][]const u8{
        "HTTP/1.1 201 Created\r\nContent-Length: 5\r\n\r\nhello",
        "HTTP/1.1 201 Created\r\ntransfer-encoding: chunked\r\n\r\n3\r\nhel\r\n2;x=1\r\nlo\r\n0\r\n\r\n",
        "HTTP/1.1 201 Created\r\n\r\nhello",
    };
    for (answers) |text| {
        const pretend: Pretend = try .start();
        defer _ = system.close(pretend.file);
        const thread = try std.Thread.spawn(.{}, struct {
            fn run(own: Pretend, says: []const u8) void {
                const file = own.accept();
                var room: [2048]u8 = undefined;
                const head = Pretend.read_head(file, &room);
                const is_right = std.mem.startsWith(u8, head, "POST /api/x HTTP/1.1\r\n") and
                    std.mem.find(u8, head, "Origin: http://127.0.0.1:") != null and
                    std.mem.find(u8, head, "Content-Length: 2\r\n") != null and
                    std.mem.find(u8, head, "Content-Type: application/json\r\n") != null;
                const all = if (is_right) says else "HTTP/1.1 400 No\r\n\r\n";
                _ = system.write(file, all.ptr, all.len);
                _ = system.close(file);
            }
        }.run, .{ pretend, text });
        const never: std.atomic.Value(bool) = .init(false);
        const answer = try ask(gpa, pretend.port, .{ .method = "POST", .path = "/api/x", .body = "{}" }, &never);
        thread.join();
        defer gpa.free(answer.bytes);
        try testing.expectEqual(201, answer.status);
        try testing.expectEqualStrings("hello", answer.body);
    }
}

test "an answer that was cut is refused" {
    const gpa = testing.allocator;
    for ([_][]const u8{
        "",                                                              "HTTP/1.1 200 OK\r\n",
        "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nhello",             "SSH-2.0-what\r\n\r\n",
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel",
    }) |text| try testing.expectError(error.WrongAnswer, answer_of(gpa, text));
}

test "a socket: the handshake, a message each way, a ping and the end" {
    const gpa = testing.allocator;
    var inbox: Inbox = .{ .gpa = gpa };
    defer inbox.deinit();
    const pretend: Pretend = try .start();
    defer _ = system.close(pretend.file);
    var heard: [64]u8 = undefined;
    var heard_bytes: usize = 0;
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(own: Pretend, into: []u8, count: *usize) void {
            const file = own.accept();
            var room: [2048]u8 = undefined;
            const head = Pretend.read_head(file, &room);
            const key = header_of(head, "sec-websocket-key") orelse "";
            var text: [512]u8 = undefined;
            const answer = std.fmt.bufPrint(&text, "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: {s}\r\n\r\n" ++
                "\x81\x05hello\x89\x02hi", .{frames.accept_of(key)}) catch return;
            _ = system.write(file, answer.ptr, answer.len);
            // A message of 4 letters and the pong of 2, with their masks.
            while (count.* < 6 + 4 + 6 + 2) {
                const got = system.read(file, into.ptr + count.*, into.len - count.*);
                if (got <= 0) break;
                count.* += @intCast(got);
            }
            _ = system.write(file, "\x88\x02\x11\x39", 4);
            _ = system.close(file);
        }
    }.run, .{ pretend, @as([]u8, &heard), &heard_bytes });
    const socket: *Socket = try .open(&inbox, 7, pretend.port, "/ws/x");
    defer socket.close();
    try socket.say("four");
    var kinds: std.ArrayList(News.Kind) = .empty;
    defer kinds.deinit(gpa);
    var code: u16 = 0;
    const end_ms = now_ms() + 5000;
    while (code == 0 and now_ms() < end_ms) {
        const all = inbox.take();
        defer inbox.free_all(all);
        for (all) |one| {
            try testing.expectEqual(7, one.id);
            try kinds.append(gpa, one.kind);
            if (one.kind == .message) try testing.expectEqualStrings("hello", one.bytes);
            if (one.kind == .closed) code = one.code;
        }
        _ = system.poll(undefined, 0, 1);
    }
    thread.join();
    try testing.expectEqualSlices(News.Kind, &.{ .opened, .message, .closed }, kinds.items);
    try testing.expectEqual(4409, code);
    try testing.expectEqual(18, heard_bytes);
}

test "a socket that is open ends when this side closes it, and says what it had" {
    const gpa = testing.allocator;
    var inbox: Inbox = .{ .gpa = gpa };
    defer inbox.deinit();
    const pretend: Pretend = try .start();
    defer _ = system.close(pretend.file);
    var heard_bytes: usize = 0;
    const thread = try std.Thread.spawn(.{}, struct {
        fn run(own: Pretend, count: *usize) void {
            const file = own.accept();
            defer _ = system.close(file);
            var room: [2048]u8 = undefined;
            const key = header_of(Pretend.read_head(file, &room), "sec-websocket-key") orelse "";
            var text: [512]u8 = undefined;
            const answer = std.fmt.bufPrint(&text, "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{frames.accept_of(key)}) catch return;
            _ = system.write(file, answer.ptr, answer.len);
            while (true) {
                const got = system.read(file, &room, room.len);
                if (got <= 0) return;
                count.* += @intCast(got);
            }
        }
    }.run, .{ pretend, &heard_bytes });
    const socket: *Socket = try .open(&inbox, 1, pretend.port, "/ws/x");
    const end_ms = now_ms() + 5000;
    var is_open = false;
    while (!is_open and now_ms() < end_ms) {
        const all = inbox.take();
        defer inbox.free_all(all);
        for (all) |one| is_open = is_open or one.kind == .opened;
        _ = system.poll(undefined, 0, 1);
    }
    try testing.expect(is_open);
    try socket.say("four");
    socket.close();
    thread.join();
    // The message of 4 letters, and the end with its number, with their masks.
    try testing.expectEqual(6 + 4 + 6 + 2, heard_bytes);
}

test "nobody there, and a socket that is closed at once" {
    var inbox: Inbox = .{ .gpa = testing.allocator };
    defer inbox.deinit();
    const pretend: Pretend = try .start();
    // It never answers, and the end does not wait for it.
    const quiet: *Socket = try .open(&inbox, 1, pretend.port, "/");
    quiet.close();
    _ = system.close(pretend.file);
    const never: std.atomic.Value(bool) = .init(false);
    try testing.expectError(error.NoServer, ask(testing.allocator, pretend.port, .{ .path = "/" }, &never));
}
