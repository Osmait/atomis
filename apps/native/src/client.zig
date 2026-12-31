//! All that the window knows of Atomis: the server, the session with its files, the last run and the
//! preferences. It is of the thread of the window and it never waits: the threads of `net.zig` leave
//! what they hear in the inbox, `hear_all` takes it, and `tick` does what waits for its time.
const std = @import("std");
const http_zig = @import("http.zig");
const net = @import("net.zig");
const wire = @import("wire.zig");
const paths = @import("paths.zig");
const sidecar_zig = @import("sidecar.zig");
const session_zig = @import("session.zig");
const run_zig = @import("run.zig");
const preferences_zig = @import("preferences.zig");
const Language = @import("language.zig").Language;
const Arrivals = @import("arrivals.zig").Arrivals;
const Allocator = std.mem.Allocator;
const Session = session_zig.Session;

pub const input_max = 512 << 10;
const input_wait_ms = 300;
const run_wait_ms = 80;
const retry_most_ms = 10_000;
const deletion_tries = 45;
const dependencies_max = 16;
/// The server gets another chance only if it worked for this long.
const good_life_ms = 10_000;

pub const Options = struct {
    server: sidecar_zig.Options,
    /// A folder for what is only of this window, or none.
    state: ?[]const u8 = null,
};

pub const Phase = enum {
    /// The server does not listen yet.
    starting,
    /// It listens, and the first session is on its way.
    opening,
    ready,
    /// There is no session. `failure` says why.
    failed,
};

pub const Connection = enum {
    none,
    connecting,
    open,
    /// It was lost, and it is tried again at `retry_ms`.
    waiting,
    /// Another window has the session, or the workspace is gone: nothing brings it back.
    ended,
};

/// What a request was for. It is in the first bits of its number.
const Asked = enum(u8) { preferences, save, session, recovery, alive, workspaces, workspace_new, workspace_change, http };

/// Where a session comes from.
pub const Seed = struct {
    language: Language,
    files: []const wire.File,
    input: []const u8 = "",
    dependencies: []const []const u8 = &.{},
    serves: bool = false,
    types: bool = false,
};

const Opening = struct {
    body: []u8,
    /// The workspace that it opens, or none.
    workspace: []u8,
    is_recovery: bool,
    serves: bool,
    types: bool = false,
    tries: u32 = 0,

    fn deinit(opening: *const Opening, gpa: Allocator) void {
        gpa.free(opening.body);
        gpa.free(opening.workspace);
    }
};

pub const Client = struct {
    gpa: Allocator,
    io: std.Io,
    names: *const std.process.Environ.Map,
    options: Options,
    inbox: net.Inbox,
    requests: net.Requests,
    disk: Disk,
    /// The files of this computer that come in. The page takes them.
    arrivals: Arrivals,
    sidecar: ?*sidecar_zig.Sidecar = null,
    sidecar_id: u32 = 0,
    port: u16 = 0,
    server_ms: u64 = 0,
    phase: Phase = .starting,
    failure: []u8 = &.{},

    session: ?Session = null,
    run: run_zig.Run,
    preferences: preferences_zig.Preferences,
    local: preferences_zig.Local = .{},

    socket: ?*net.Socket = null,
    connection: Connection = .none,
    was_open: bool = false,
    tries: u5 = 0,
    retry_ms: ?u64 = null,
    /// How many times in a row the server ended soon after its start.
    server_ends: u32 = 0,
    /// The number of the last request of each kind, so that an old answer is known.
    asked: std.EnumArray(Asked, u32) = .initFill(0),
    next: u32 = 1,
    opening: ?Opening = null,
    opening_ms: ?u64 = null,

    /// It grows with each session that has other files. One that was only recovered does not count.
    sessions: u32 = 0,
    /// It grows with everything that a window may want to show.
    news: u32 = 0,
    status: []u8 = &.{},
    status_ms: u64 = 0,

    input: std.ArrayList(u8) = .empty,
    input_ms: ?u64 = null,
    /// The program of the run reads no more: somebody ended its input.
    input_ended_of: []u8 = &.{},
    serves: bool = false,
    /// Somebody types for the programs of this session, whatever the preference says.
    types: bool = false,
    probes: paths.List = .{},
    /// The language of the last run that was asked for here.
    run_language: ?Language = null,
    active_language: ?Language = null,
    run_ms: ?u64 = null,
    dependencies_waiting: std.ArrayList(struct { is_new: bool, name: []u8 }) = .empty,

    workspaces: ?wire.Parsed(struct { workspaces: []wire.Workspace }) = null,
    workspace_failure: []u8 = &.{},
    is_asking_workspaces: bool = false,
    /// The answer to the last request of the HTTP panel, for it to take.
    http: http_zig.Http,

    /// It cannot move: its threads know where the inbox is.
    pub fn create(gpa: Allocator, io: std.Io, names: *const std.process.Environ.Map, options: Options) !*Client {
        const client = try gpa.create(Client);
        client.* = .{
            .gpa = gpa,
            .io = io,
            .names = names,
            .options = options,
            .inbox = .{ .gpa = gpa },
            .requests = .{ .inbox = &client.inbox },
            .disk = .{ .io = io, .gpa = gpa },
            .arrivals = .{ .io = io, .inbox = &client.inbox },
            .run = .init(gpa),
            .http = .{ .gpa = gpa },
            .preferences = .{ .gpa = gpa, .origin = net.random_name() },
        };
        if (options.state) |folder| client.local = client.disk.read(folder);
        return client;
    }

    /// Sends what waits, and ends the server.
    pub fn destroy(client: *Client) void {
        const gpa = client.gpa;
        client.close_socket();
        client.save_before_end();
        client.requests.stop();
        if (client.sidecar) |sidecar| sidecar.stop();
        client.disk.stop();
        client.arrivals.stop();
        client.inbox.deinit();
        if (client.session) |*session| session.deinit();
        client.run.deinit();
        if (client.opening) |*opening| opening.deinit(gpa);
        for ([_][]u8{ client.failure, client.status, client.input_ended_of, client.workspace_failure }) |text| gpa.free(text);
        client.input.deinit(gpa);
        client.probes.deinit(gpa);
        for (client.dependencies_waiting.items) |one| gpa.free(one.name);
        client.dependencies_waiting.deinit(gpa);
        if (client.workspaces) |list| list.deinit();
        client.http.deinit();
        gpa.destroy(client);
    }

    /// The last choices, which would wait for their time. A moment is all that they get.
    fn save_before_end(client: *Client) void {
        if (client.port == 0) return;
        const body = (client.preferences.save() catch return) orelse return;
        defer client.gpa.free(body);
        const is_ending: std.atomic.Value(bool) = .init(false);
        const answer = net.ask(client.gpa, client.port, .{
            .method = "PUT",
            .path = "/api/preferences",
            .body = body,
            .limit_ms = 1000,
        }, &is_ending) catch return;
        client.gpa.free(answer.bytes);
    }

    // The server ---------------------------------------------------------------------------------

    pub fn start(client: *Client) void {
        client.phase = if (client.session == null) .starting else client.phase;
        client.opening_ms = null;
        client.port = 0;
        if (client.sidecar) |old| old.stop();
        client.sidecar = null;
        client.sidecar_id = client.next_socket();
        client.sidecar = sidecar_zig.Sidecar.start(&client.inbox, client.sidecar_id, client.io, client.names, client.options.server) catch |failure| {
            return client.lack_server("The server did not start: {t}\n{s}", .{ failure, client.options.server.path });
        };
    }

    /// Without a session there is only the reason. With one, the window goes on as it was.
    fn fail(client: *Client, comptime text: []const u8, values: anytype) void {
        client.keep_failure(text, values);
        const whole = client.failure;
        if (client.session == null) client.phase = .failed;
        client.say_status("{s}", .{std.mem.sliceTo(whole, '\n')});
    }

    fn keep_failure(client: *Client, comptime text: []const u8, values: anytype) void {
        client.news += 1;
        const whole = std.fmt.allocPrint(client.gpa, text, values) catch return;
        client.gpa.free(client.failure);
        client.failure = whole;
    }

    /// There is no server. With a session it is started again, each time after a longer while.
    fn lack_server(client: *Client, comptime text: []const u8, values: anytype) void {
        client.server_ends +|= 1;
        if (client.session == null) return client.fail(text, values);
        client.keep_failure(text, values);
        client.wait_to_retry(std.mem.sliceTo(client.failure, '\n'), client.server_ends);
    }

    pub fn say_status(client: *Client, comptime text: []const u8, values: anytype) void {
        client.news += 1;
        const whole = std.fmt.allocPrint(client.gpa, text, values) catch return;
        client.gpa.free(client.status);
        client.status = whole;
        client.status_ms = client.now();
    }

    pub fn now(client: *const Client) u64 {
        const time = std.Io.Clock.awake.now(client.io);
        return @intCast(@divTrunc(time.nanoseconds, std.time.ns_per_ms));
    }

    fn ask(client: *Client, asked: Asked, request: net.Request) void {
        const id = (client.next << 8) | @as(u32, @backingInt(asked));
        client.next = (client.next + 1) & 0xFF_FFFF;
        client.asked.set(asked, id);
        client.requests.start(id, client.port, request, asked == .http) catch |failure| {
            client.inbox.push_copy(.{ .kind = .answered, .id = id, .bytes = @constCast(@errorName(failure)) });
        };
    }

    // What the threads heard ---------------------------------------------------------------------

    /// Takes everything. What is of a language server goes to `other`, if there is one.
    pub fn hear_all(client: *Client, other: anytype) void {
        const list = client.inbox.take();
        defer client.inbox.free_all(list);
        for (list) |news| {
            client.news += 1;
            const is_own = client.hear(&news) catch |failure| blk: {
                client.say_status("Something of the server was not understood: {t}", .{failure});
                break :blk true;
            };
            if (!is_own) other.hear_socket(&news);
        }
        client.flush();
    }

    fn hear(client: *Client, news: *const net.News) !bool {
        switch (news.kind) {
            .started => {
                if (news.id != client.sidecar_id) return true;
                client.port = news.code;
                client.server_ms = client.now();
                if (client.session == null) client.phase = .opening;
                client.ask(.preferences, .{ .path = "/api/preferences", .limit_ms = 5000 });
                // The sessions of the other server are gone, and `alive` finds it out.
                if (client.session != null) client.retry_ms = client.now();
            },
            .ended => if (news.id == client.sidecar_id) client.lose_server(news.bytes),
            .opened, .message, .closed => {
                const socket = client.socket orelse return false;
                if (news.id != socket.id) return false;
                switch (news.kind) {
                    .opened => try client.hear_open(),
                    .message => try client.hear_event(news.bytes),
                    else => client.hear_close(news.code),
                }
            },
            .answered => {
                const asked: Asked = @fromBackingInt(@as(u8, @truncate(news.id)));
                if (client.asked.get(asked) != news.id) return true;
                try client.hear_answer(asked, news.code, news.bytes);
            },
            .arrived => {},
        }
        return true;
    }

    fn lose_server(client: *Client, tail: []const u8) void {
        const lived_ms = client.now() -| client.server_ms;
        const was_good = client.port != 0 and lived_ms > good_life_ms;
        client.port = 0;
        client.close_socket();
        client.run.lose();
        client.retry_ms = null;
        if (was_good) {
            client.server_ends = 0;
            client.start();
            client.say_status("The server ended — starting it again", .{});
        } else client.lack_server("The server ended\n{s}", .{tail});
    }

    fn hear_answer(client: *Client, asked: Asked, status: u16, bytes: []const u8) !void {
        const gpa = client.gpa;
        const is_good = status >= 200 and status < 300;
        switch (asked) {
            .preferences => {
                if (is_good) {
                    const answer = try wire.parse(struct { preferences: std.json.Value }, gpa, bytes);
                    defer answer.deinit();
                    client.take_preferences(answer.value.preferences, null, true);
                }
                if (client.session == null and client.opening == null) client.open_last();
            },
            .save => client.preferences.saved(is_good, client.now()),
            .session, .recovery => try client.hear_session(status, bytes),
            .alive => {
                if (client.connection != .waiting) return;
                if (is_good) return client.connect();
                if (status == 404) return client.recover();
                client.wait_to_retry("The server does not answer", client.tries + 1);
            },
            .workspaces => {
                client.is_asking_workspaces = false;
                if (!is_good) return client.refuse_workspace(status, bytes);
                const list = try wire.parse(struct { workspaces: []wire.Workspace }, gpa, bytes);
                if (client.workspaces) |old| old.deinit();
                client.workspaces = .{ .arena = list.arena, .value = .{ .workspaces = list.value.workspaces } };
            },
            .workspace_new => {
                if (!is_good) return client.refuse_workspace(status, bytes);
                const made = try wire.parse(struct { workspace: wire.Workspace }, gpa, bytes);
                defer made.deinit();
                client.open_workspace(made.value.workspace.id);
                client.list_workspaces();
            },
            .workspace_change => {
                if (!is_good) client.refuse_workspace(status, bytes);
                client.list_workspaces();
            },
            .http => {
                try client.http.hear(status, bytes, client.now());
            },
        }
    }

    /// What the server says of a failure, or its number.
    fn error_of(arena: Allocator, status: u16, bytes: []const u8) []const u8 {
        if (status == 0) return std.fmt.allocPrint(arena, "the server did not answer ({s})", .{bytes}) catch bytes;
        const Said = struct { @"error": ?[]const u8 = null };
        const said = std.json.parseFromSliceLeaky(Said, arena, bytes, .{ .ignore_unknown_fields = true }) catch Said{};
        return said.@"error" orelse std.fmt.allocPrint(arena, "it answered {d}", .{status}) catch "";
    }

    // Preferences --------------------------------------------------------------------------------

    fn take_preferences(client: *Client, values_of: std.json.Value, origin: ?[]const u8, is_all: bool) void {
        const before = client.preferences.now.settings;
        if (!client.preferences.hear(values_of, origin, is_all)) return;
        client.news += 1;
        if (!std.meta.eql(before, client.preferences.now.settings)) client.send_settings();
    }

    /// Somebody changed a choice here.
    pub fn choose(client: *Client, key: preferences_zig.Key) void {
        client.news += 1;
        client.preferences.changed(key, client.now());
        if (key == .settings) client.send_settings();
    }

    pub fn save_local(client: *Client) void {
        const folder = client.options.state orelse return;
        client.disk.save(folder, &client.local);
    }

    fn send_settings(client: *Client) void {
        const settings = &client.preferences.now.settings;
        client.say(.{
            .type = "settings.update",
            .sessionId = client.session_id() orelse return,
            .autoRun = settings.autoRun,
            .autoInspect = settings.autoInspect,
            .debounceMs = settings.debounceMs,
            .timeoutMs = settings.timeoutMs,
            .manualProbeIds = client.probes.slice(),
            .sandbox = settings.sandbox,
            .network = settings.network,
            .serve = client.serves,
        });
    }

    // Sessions -----------------------------------------------------------------------------------

    pub fn session_id(client: *const Client) ?[]const u8 {
        return if (client.session) |*session| session.id() else null;
    }

    pub fn language(client: *const Client) Language {
        const session = client.session orelse return client.preferences.now.language;
        return Language.of(session.made.value.language) orelse .zig;
    }

    /// The workspace that this window had the last time, or a new session.
    pub fn open_last(client: *Client) void {
        const id = client.local.workspace.slice();
        if (id.len > 0) client.open_workspace(id) else client.open_scratch();
    }

    pub fn open_scratch(client: *Client) void {
        const choices = &client.preferences.now;
        client.open_with(.{ .language = @tagName(choices.language), .scaffold = @tagName(choices.scaffold) }, "", false, false);
    }

    pub fn open_workspace(client: *Client, id: []const u8) void {
        const choices = &client.preferences.now;
        client.open_with(.{
            .language = @tagName(choices.language),
            .scaffold = @tagName(choices.scaffold),
            .workspace = id,
        }, id, false, false);
    }

    pub fn open_seed(client: *Client, seed: *const Seed) void {
        var arena: std.heap.ArenaAllocator = .init(client.gpa);
        defer arena.deinit();
        const files = sources_of(arena.allocator(), seed.files) catch return;
        client.open_with(.{
            .language = @tagName(seed.language),
            .files = files,
            .input = if (seed.input.len > 0) @as(?[]const u8, seed.input) else null,
            .dependencies = if (seed.dependencies.len > 0) @as(?[]const []const u8, seed.dependencies) else null,
        }, "", false, seed.serves);
        if (client.opening) |*opening| opening.types = seed.types;
    }

    const Source = struct { path: []const u8, source: []const u8 };

    fn sources_of(arena: Allocator, files: anytype) ![]Source {
        const list = try arena.alloc(Source, files.len);
        for (list, files) |*one, file| one.* = .{ .path = file.path, .source = file.source };
        return list;
    }

    fn open_with(client: *Client, body: anytype, workspace: []const u8, is_recovery: bool, serves: bool) void {
        const gpa = client.gpa;
        const text = wire.write(gpa, body) catch return;
        const id = gpa.dupe(u8, workspace) catch return gpa.free(text);
        if (client.opening) |*old| old.deinit(gpa);
        client.opening = .{ .body = text, .workspace = id, .is_recovery = is_recovery, .serves = serves };
        // Two of them cannot both win: the last one asked for does.
        client.asked.set(.session, 0);
        client.asked.set(.recovery, 0);
        client.ask_session();
    }

    /// Another session was asked for, and the one of now is still here.
    pub fn is_switching(client: *const Client) bool {
        const opening = client.opening orelse return false;
        return client.session != null and !opening.is_recovery;
    }

    fn ask_session(client: *Client) void {
        const opening = &(client.opening orelse return);
        client.opening_ms = null;
        opening.tries += 1;
        if (client.session == null) client.phase = .opening;
        client.news += 1;
        client.ask(if (opening.is_recovery) .recovery else .session, .{
            .method = "POST",
            .path = "/api/sessions",
            .body = opening.body,
            .limit_ms = 120_000,
        });
    }

    fn drop_opening(client: *Client) void {
        if (client.opening) |*opening| opening.deinit(client.gpa);
        client.opening = null;
        client.opening_ms = null;
    }

    fn hear_session(client: *Client, status: u16, bytes: []const u8) !void {
        const gpa = client.gpa;
        const opening = client.opening orelse return;
        if (status >= 200 and status < 300) {
            const made = try wire.parse(wire.Session, gpa, bytes);
            var session = Session.init(gpa, made) catch |failure| {
                made.deinit();
                return failure;
            };
            if (opening.is_recovery) if (client.session) |*old| session.take_work_of(old) catch |failure| {
                session.deinit();
                return failure;
            };
            return client.adopt(session);
        }
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const reason = error_of(arena.allocator(), status, bytes);
        // The workspace goes away or not: that is known when the server is done with it.
        if (status == 503 and opening.tries < deletion_tries) {
            client.opening_ms = client.now() + 1000;
            return client.say_status("{s} — waiting to see how it ends", .{reason});
        }
        const is_gone = status == 404 and opening.workspace.len > 0;
        const is_recovery = opening.is_recovery;
        client.drop_opening();
        if (is_recovery) {
            if (is_gone) {
                client.connection = .ended;
                client.retry_ms = null;
                return client.say_status("This workspace was deleted — open another one to go on", .{});
            }
            client.wait_to_retry("The session did not come back", client.tries + 1);
            return;
        }
        if (is_gone and client.session == null) {
            client.local.workspace = .{};
            client.save_local();
            return client.open_scratch();
        }
        client.fail("The session did not open: {s}", .{reason});
        // The one of before stays, and it may have waited for this to go on.
        if (client.session != null and client.connection == .waiting and client.retry_ms == null) client.retry_ms = client.now();
    }

    /// Takes the session, in the place of the one that was here. It is of the client from the start.
    fn adopt(client: *Client, made: Session) !void {
        const gpa = client.gpa;
        const opening = client.opening.?;
        const is_recovery = opening.is_recovery;
        const session = made;
        client.close_socket();
        if (client.session) |*old| old.deinit();
        client.session = session;
        client.run.deinit();
        client.run = .init(gpa);
        client.phase = .ready;
        client.serves = opening.serves or (is_recovery and client.serves);
        client.types = opening.types or (is_recovery and client.types);
        client.was_open = false;
        client.tries = 0;
        client.drop_opening();
        client.run_language = null;
        client.run_ms = null;
        if (!is_recovery) {
            client.sessions += 1;
            client.probes.clear(gpa);
            client.http.forget();
            client.asked.set(.http, 0);
            client.input.clearRetainingCapacity();
            try client.input.appendSlice(gpa, session.made.value.input);
            client.input_ms = null;
            for (client.dependencies_waiting.items) |one| gpa.free(one.name);
            client.dependencies_waiting.clearRetainingCapacity();
            client.active_language = client.language();
        }
        // Here nothing is confined, and nobody should think that it is.
        if (std.mem.eql(u8, session.made.value.sandboxSupport, "unsupported")) client.preferences.now.settings.sandbox = false;
        const workspace = if (session.made.value.workspace) |one| one.id else "";
        if (!std.mem.eql(u8, workspace, client.local.workspace.slice())) {
            client.local.workspace = .of(workspace);
            client.save_local();
        }
        if (is_recovery) client.say_status("Session restored", .{});
        try client.connect();
    }

    /// The server forgot the session, but this window did not.
    fn recover(client: *Client) !void {
        const session = &(client.session orelse return);
        // Somebody is opening another one.
        if (client.opening != null) return;
        client.say_status("Restoring the session…", .{});
        const own = @tagName(client.language());
        if (session.made.value.workspace) |workspace| {
            // The server takes what comes now as the next work of the session that is gone.
            return client.open_with(.{
                .language = own,
                .workspace = workspace.id,
                .continues = .{ .sessionId = session.id(), .authToken = session.made.value.authToken },
            }, workspace.id, true, false);
        }
        var arena: std.heap.ArenaAllocator = .init(client.gpa);
        defer arena.deinit();
        var files: std.ArrayList(Source) = .empty;
        for (session.files.items) |*file| {
            if (file.source.len > session_zig.source_max) continue;
            file.is_kept_back = false;
            try files.append(arena.allocator(), .{ .path = file.path, .source = file.source });
        }
        session.forget_pending();
        const packages = try client.packages_to_keep(arena.allocator());
        client.open_with(.{
            .language = own,
            .files = files.items,
            .input = if (client.input.items.len > 0 and client.input.items.len <= input_max) @as(?[]const u8, client.input.items) else null,
            .dependencies = if (packages.len > 0) @as(?[]const []const u8, packages) else null,
        }, "", true, false);
    }

    /// The dependencies with their versions: only with the name, they would become the newest ones.
    fn packages_to_keep(client: *const Client, arena: Allocator) ![]const []const u8 {
        const known = client.run.dependencies orelse return &.{};
        var list: std.ArrayList([]const u8) = .empty;
        for (known.value.dependencies) |one| {
            if (list.items.len == dependencies_max) break;
            const version = std.mem.trim(u8, one.version, " ");
            const whole = if (version.len == 0 or client.language() == .zig)
                one.name
            else if (client.language() == .py)
                try std.mem.concat(arena, u8, &.{ one.name, version })
            else
                try std.mem.concat(arena, u8, &.{ one.name, "@", version });
            if (is_package(whole)) try list.append(arena, whole) else if (is_package(one.name)) try list.append(arena, one.name);
        }
        return list.items;
    }

    // The connection -----------------------------------------------------------------------------

    fn close_socket(client: *Client) void {
        if (client.session) |*session| {
            client.send_input();
            client.flush();
            session.disconnected();
        }
        if (client.socket) |socket| socket.close();
        client.socket = null;
        client.connection = .none;
    }

    fn connect(client: *Client) !void {
        const session = &(client.session orelse return);
        if (client.socket) |old| old.close();
        client.socket = null;
        const path = try std.fmt.allocPrint(client.gpa, "/ws/runtime?sessionId={s}&token={s}&tab={s}", .{
            session.id(), session.made.value.authToken, &client.preferences.origin,
        });
        defer client.gpa.free(path);
        client.connection = .connecting;
        client.retry_ms = null;
        client.socket = net.Socket.open(&client.inbox, client.next_socket(), client.port, path) catch |failure| {
            std.log.scoped(.client).debug("no socket: {t}", .{failure});
            return client.wait_to_retry("The connection cannot be made", client.tries + 1);
        };
    }

    /// A number that no other socket of this window has.
    pub fn next_socket(client: *Client) u32 {
        client.next = (client.next + 1) & 0xFF_FFFF;
        return client.next;
    }

    fn hear_open(client: *Client) !void {
        const session = &(client.session orelse return);
        client.connection = .open;
        client.tries = 0;
        client.send_settings();
        client.say(.{ .type = "deps.list", .sessionId = session.id() });
        try session.connected();
        if (client.was_open) {
            client.say_status("Connected again", .{});
            // Another device may have changed them meanwhile.
            client.ask(.preferences, .{ .path = "/api/preferences", .limit_ms = 5000 });
        }
        client.was_open = true;
        if (client.input_ms != null) client.input_ms = client.now();
        client.send_dependency();
    }

    fn hear_close(client: *Client, code: u16) void {
        if (client.socket) |socket| socket.close();
        client.socket = null;
        if (client.session) |*session| session.disconnected();
        client.run.lose();
        if (code == 4409) {
            client.connection = .ended;
            client.retry_ms = null;
            return client.say_status("Another window took this session — open it again to go on", .{});
        }
        client.wait_to_retry(if (code == 4411) "This workspace is being deleted" else "The connection was lost", client.tries + 1);
    }

    fn wait_to_retry(client: *Client, reason: []const u8, tries: u32) void {
        client.tries = @intCast(@min(tries, 20));
        client.connection = .waiting;
        const wait_ms_now = @min(@as(u64, 1000) << @min(client.tries - 1, 10), retry_most_ms);
        client.retry_ms = client.now() + wait_ms_now;
        client.say_status("{s} — trying again in {d} s", .{ reason, wait_ms_now / 1000 });
    }

    /// As if the connection had just been lost.
    pub fn wait_for_test(client: *Client) void {
        std.debug.assert(@import("builtin").is_test);
        client.wait_to_retry("The connection was lost", 1);
    }

    /// Somebody does not want to wait.
    pub fn retry_now(client: *Client) void {
        if (client.port == 0) {
            client.retry_ms = null;
            return client.start();
        }
        if (client.session == null) return client.open_last();
        client.connection = .waiting;
        client.retry_ms = client.now();
    }

    /// It waits for its time to try again, and somebody may want it now.
    pub fn is_resting(client: *const Client) bool {
        return client.connection == .waiting and client.retry_ms != null;
    }

    /// A message that is lost if there is no connection.
    fn say(client: *Client, message: anytype) void {
        if (client.connection != .open) return;
        const socket = client.socket orelse return;
        const text = wire.write(client.gpa, message) catch return;
        defer client.gpa.free(text);
        // What waits from the session was asked for before.
        client.flush();
        socket.say(text) catch {};
    }

    /// Sends what the session has for the server.
    pub fn flush(client: *Client) void {
        const session = &(client.session orelse return);
        for (session.out.items) |text| {
            if (client.socket) |socket| socket.say(text) catch {};
            client.gpa.free(text);
        }
        session.out.clearRetainingCapacity();
    }

    pub fn hear_event(client: *Client, bytes: []const u8) !void {
        const gpa = client.gpa;
        const parsed = try wire.parse(wire.Head, gpa, bytes);
        defer parsed.deinit();
        const head = &parsed.value;
        const session = &(client.session orelse return);
        if (try session.hear(head, bytes)) {
            if (std.mem.eql(u8, head.type, "project.changed") or (std.mem.eql(u8, head.type, "document.changed"))) client.run.is_stale = true;
            return;
        }
        if (try client.run.hear(head, bytes, session.version, client.now())) {
            const state = if (client.run.dependency_state) |one| one.value.state else return;
            if (std.mem.eql(u8, head.type, "deps.state") and (state == .idle or state == .failed)) client.send_dependency();
            return;
        }
        if (std.mem.eql(u8, head.type, "preferences.changed")) {
            const event = try wire.parse(struct { preferences: std.json.Value, origin: ?[]const u8 = null }, gpa, bytes);
            defer event.deinit();
            client.take_preferences(event.value.preferences, event.value.origin, false);
        } else if (std.mem.eql(u8, head.type, "server.error")) client.say_status("{s}", .{head.message orelse "The server failed"});
    }

    // What waits for its time --------------------------------------------------------------------

    pub fn tick(client: *Client) !void {
        const time = client.now();
        if (is_due(client.opening_ms, time)) client.ask_session();
        if (client.port == 0 and is_due(client.retry_ms, time)) client.retry_now();
        if (client.port != 0) {
            if (is_due(client.retry_ms, time)) {
                client.retry_ms = null;
                const session = &client.session.?;
                client.connection = .waiting;
                const path = try std.fmt.allocPrint(client.gpa, "/api/sessions/{s}?token={s}", .{ session.id(), session.made.value.authToken });
                defer client.gpa.free(path);
                client.ask(.alive, .{ .path = path, .limit_ms = 10_000 });
            }
            if (try client.preferences.next_save(time)) |body| {
                defer client.gpa.free(body);
                client.ask(.save, .{ .method = "PUT", .path = "/api/preferences", .body = body, .limit_ms = 15_000 });
            }
        }
        if (is_due(client.input_ms, time) and client.connection == .open) client.send_input();
        if (is_due(client.run_ms, time)) {
            client.run_ms = null;
            client.ask_run(false);
        }
        client.flush();
    }

    fn is_due(at: ?u64, time: u64) bool {
        return at != null and at.? <= time;
    }

    /// How long until `tick` has something to do, or null.
    pub fn wait_ms(client: *const Client) ?u64 {
        const time = client.now();
        var least: ?u64 = null;
        const is_open = client.connection == .open;
        const list = [_]?u64{
            client.opening_ms,
            client.retry_ms,
            if (client.port != 0 and client.preferences.going.count() == 0) client.preferences.save_ms else null,
            if (is_open) client.input_ms else null,
            client.run_ms,
        };
        for (list) |one| {
            const wait = (one orelse continue) -| time;
            least = @min(least orelse wait, wait);
        }
        return least;
    }

    // What somebody does -------------------------------------------------------------------------

    pub fn edit(client: *Client, path: []const u8, source: []const u8) !void {
        const session = &(client.session orelse return);
        switch (try session.edit(path, source)) {
            .same => return,
            .sent => {},
            .too_large => client.say_status("The file is larger than 1 MiB — its edits stay here until it is smaller", .{}),
        }
        client.run.edited();
        client.flush();
    }

    /// Runs the file that is open, with what is on the screen.
    pub fn ask_run(client: *Client, is_by_hand: bool) void {
        const session = &(client.session orelse return);
        if (client.connection != .open) return client.say_status("There is no connection with the server", .{});
        client.run_ms = null;
        if (client.input_ms != null) client.send_input();
        const own = client.active_language orelse client.language();
        client.run_language = own;
        client.say(.{
            .type = "run.request",
            .sessionId = session.id(),
            .version = session.version,
            .reason = if (is_by_hand) "manual" else "auto",
            .language = @tagName(own),
            .interactive = if (is_by_hand and client.is_typed()) @as(?bool, true) else null,
        });
    }

    pub fn stop_run(client: *Client) void {
        client.say(.{ .type = "run.cancel", .sessionId = client.session_id() orelse return });
    }

    /// Another file is on the screen. One of another language has nothing to show until it runs.
    pub fn show_file(client: *Client, path: []const u8) void {
        const own = Language.of_path(path) orelse return;
        client.active_language = own;
        client.run_ms = null;
        if (own == client.run_language orelse client.language()) return;
        if (!client.preferences.now.settings.autoRun) return;
        if (client.session.?.made.value.degraded_by(@tagName(own)) != null) return;
        client.run_ms = client.now() + run_wait_ms;
    }

    pub fn set_input(client: *Client, text: []const u8) !void {
        if (std.mem.eql(u8, text, client.input.items)) return;
        client.input.clearRetainingCapacity();
        try client.input.appendSlice(client.gpa, text);
        client.input_ms = client.now() + input_wait_ms;
    }

    fn send_input(client: *Client) void {
        if (client.input_ms == null or client.connection != .open) return;
        client.input_ms = null;
        if (client.input.items.len > input_max) return;
        client.say(.{ .type = "input.update", .sessionId = client.session_id() orelse return, .text = client.input.items });
    }

    /// The program waits for what somebody types, and its input was not ended.
    pub fn is_reading(client: *const Client) bool {
        return client.run.is_reading() and !std.mem.eql(u8, client.input_ended_of, client.run.id.items);
    }

    pub fn type_input(client: *Client, text: []const u8, is_end: bool) !void {
        if (!client.is_reading()) return;
        if (text.len > 0) try client.run.output.add(.typed, text, client.now() -| client.run.start_ms, null);
        if (is_end) {
            const own = try client.gpa.dupe(u8, client.run.id.items);
            client.gpa.free(client.input_ended_of);
            client.input_ended_of = own;
        }
        client.say(.{ .type = "stdin.write", .sessionId = client.session_id().?, .data = text, .eof = if (is_end) @as(?bool, true) else null });
    }

    pub fn set_serving(client: *Client, is_on: bool) void {
        client.serves = is_on;
        client.send_settings();
    }

    /// Whether a run by hand reads what somebody types, and not the text of Input.
    pub fn is_typed(client: *const Client) bool {
        return client.types or client.preferences.now.input == .terminal;
    }

    pub fn is_serving(client: *const Client) bool {
        return client.serves and client.run.state == .running;
    }

    /// Calls the program through the server of Atomis, with the method of `http`.
    pub fn send_http(client: *Client, written: http_zig.Http.Written) !void {
        const session = &(client.session orelse return);
        client.news += 1;
        const request = try client.http.ask(session.id(), session.made.value.authToken, written, client.now());
        if (request) |one| client.ask(.http, one);
    }

    /// A probe that the server does not follow by itself. Its value comes with the run after it.
    pub fn toggle_probe(client: *Client, probe_id: []const u8) !void {
        try client.probes.toggle(client.gpa, probe_id);
        if (client.connection != .open) return;
        client.send_settings();
        client.ask_run(true);
    }

    pub fn change_dependency(client: *Client, name: []const u8, is_new: bool) !void {
        const own = try client.gpa.dupe(u8, name);
        errdefer client.gpa.free(own);
        try client.dependencies_waiting.append(client.gpa, .{ .is_new = is_new, .name = own });
        const state = if (client.run.dependency_state) |one| one.value.state else .idle;
        if (state == .idle or state == .failed) client.send_dependency();
    }

    fn send_dependency(client: *Client) void {
        if (client.connection != .open or client.dependencies_waiting.items.len == 0) return;
        const one = client.dependencies_waiting.orderedRemove(0);
        defer client.gpa.free(one.name);
        client.say(.{ .type = if (one.is_new) "deps.add" else "deps.remove", .sessionId = client.session_id().?, .name = one.name });
    }

    // Workspaces ---------------------------------------------------------------------------------

    pub fn list_workspaces(client: *Client) void {
        if (client.port == 0) return;
        client.is_asking_workspaces = true;
        client.ask(.workspaces, .{ .path = "/api/workspaces" });
    }

    pub fn create_workspace(client: *Client, name: []const u8, own: Language) void {
        client.forget_workspace_failure();
        client.send_workspace(.workspace_new, "POST", "", .{
            .name = name,
            .language = @tagName(own),
            .scaffold = @tagName(client.preferences.now.scaffold),
        });
    }

    pub fn rename_workspace(client: *Client, id: []const u8, name: []const u8) void {
        client.forget_workspace_failure();
        client.send_workspace(.workspace_change, "PATCH", id, .{ .name = name });
    }

    pub fn delete_workspace(client: *Client, id: []const u8) void {
        client.forget_workspace_failure();
        client.send_workspace(.workspace_change, "DELETE", id, .{});
        // This window cannot stay in it.
        if (std.mem.eql(u8, id, client.local.workspace.slice())) client.open_scratch();
    }

    fn send_workspace(client: *Client, asked: Asked, method: []const u8, id: []const u8, body: anytype) void {
        const gpa = client.gpa;
        const text = wire.write(gpa, body) catch return;
        defer gpa.free(text);
        const path = std.fmt.allocPrint(gpa, "/api/workspaces{s}{s}", .{ if (id.len > 0) "/" else "", id }) catch return;
        defer gpa.free(path);
        client.ask(asked, .{ .method = method, .path = path, .body = text });
    }

    fn refuse_workspace(client: *Client, status: u16, bytes: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(client.gpa);
        defer arena.deinit();
        const text = client.gpa.dupe(u8, error_of(arena.allocator(), status, bytes)) catch return;
        client.gpa.free(client.workspace_failure);
        client.workspace_failure = text;
    }

    fn forget_workspace_failure(client: *Client) void {
        client.gpa.free(client.workspace_failure);
        client.workspace_failure = &.{};
    }
};

pub fn is_package(name: []const u8) bool {
    if (name.len == 0 or name.len > 214 or name[0] == '-') return false;
    return std.mem.findAny(u8, name, " \t\r\n'\"`$;&|()") == null;
}

/// What is only of this window, in a file. Each write has a thread, and only the last one matters.
const Disk = struct {
    io: std.Io,
    gpa: Allocator,
    thread: ?std.Thread = null,

    const file_name = "window.json";

    fn read(disk: *const Disk, folder: []const u8) preferences_zig.Local {
        const path = std.fs.path.join(disk.gpa, &.{ folder, file_name }) catch return .{};
        defer disk.gpa.free(path);
        const text = std.Io.Dir.cwd().readFileAlloc(disk.io, path, disk.gpa, .limited(65_536)) catch return .{};
        defer disk.gpa.free(text);
        return .read(disk.gpa, text);
    }

    fn save(disk: *Disk, folder: []const u8, local: *const preferences_zig.Local) void {
        disk.stop();
        const text = local.write(disk.gpa) catch return;
        disk.thread = std.Thread.spawn(.{}, write, .{ disk.io, disk.gpa, folder, text }) catch {
            disk.gpa.free(text);
            return;
        };
    }

    /// Under another name first, so that the file is never half of one.
    fn write(io: std.Io, gpa: Allocator, folder: []const u8, text: []u8) void {
        defer gpa.free(text);
        const cwd = std.Io.Dir.cwd();
        cwd.createDirPath(io, folder) catch return;
        var dir = cwd.openDir(io, folder, .{}) catch return;
        defer dir.close(io);
        dir.writeFile(io, .{ .sub_path = file_name ++ ".new", .data = text }) catch return;
        dir.rename(file_name ++ ".new", dir, file_name, io) catch return;
    }

    fn stop(disk: *Disk) void {
        if (disk.thread) |thread| thread.join();
        disk.thread = null;
    }
};

const testing = std.testing;

test "names of packages" {
    for ([_][]const u8{ "axum", "@types/node@1", "github.com/gin-gonic/gin", "left-pad==1.0" }) |name| try testing.expect(is_package(name));
    for ([_][]const u8{ "", "-g", "a b", "a;b", "$(x)", "`x`" }) |name| try testing.expect(!is_package(name));
}

test "a server that is not there says so" {
    var names = std.process.Environ.Map.init(testing.allocator);
    defer names.deinit();
    const client: *Client = try .create(testing.allocator, testing.io, &names, .{ .server = .{ .path = "/no/such/server" } });
    defer client.destroy();
    client.start();
    try testing.expectEqual(.failed, client.phase);
    try testing.expect(std.mem.startsWith(u8, client.failure, "The server did not start"));
}

test "the end of an old server is not the one of the new" {
    var own = testing.tmpDir(.{});
    defer own.cleanup();
    try own.dir.writeFile(testing.io, .{ .sub_path = "server", .data = "#!/bin/sh\ncat >/dev/null\n", .flags = .{ .permissions = .executable_file } });
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = room[0..try own.dir.realPathFile(testing.io, "server", &room)];
    var names = std.process.Environ.Map.init(testing.allocator);
    defer names.deinit();
    try names.put("PATH", "/usr/bin:/bin");
    const client: *Client = try .create(testing.allocator, testing.io, &names, .{ .server = .{ .path = path } });
    defer client.destroy();
    client.start();
    // Somebody did not want to wait for it. Its end is in the inbox when this is back.
    client.retry_now();
    client.hear_all(Nobody{});
    try testing.expectEqual(.starting, client.phase);
}

test "a session that does not open leaves the one of before, which connects again" {
    const text = "{\"sessionId\":\"s\",\"authToken\":\"t\",\"language\":\"py\",\"documentUri\":\"file:///w/main.py\",\"files\":[{\"path\":\"main.py\",\"uri\":\"file:///w/main.py\",\"source\":\"\"}]}";
    var names = std.process.Environ.Map.init(testing.allocator);
    defer names.deinit();
    const client: *Client = try .create(testing.allocator, testing.io, &names, .{ .server = .{ .path = "/no/such/server" } });
    defer client.destroy();
    client.session = try Session.init(testing.allocator, try wire.parse(wire.Session, testing.allocator, text));
    // The server forgot it while another one was on its way.
    client.connection = .waiting;
    client.open_scratch();
    try client.hear_answer(.alive, 404, "");
    try testing.expectEqual(null, client.retry_ms);
    try client.hear_answer(.session, 500, "{\"error\":\"no room\"}");
    try testing.expect(std.mem.find(u8, client.failure, "no room") != null);
    try testing.expect(client.retry_ms != null);
}

test "a server that ends again and again is started again, each time after longer" {
    const text = "{\"sessionId\":\"s\",\"authToken\":\"t\",\"language\":\"py\",\"documentUri\":\"file:///w/main.py\",\"files\":[{\"path\":\"main.py\",\"uri\":\"file:///w/main.py\",\"source\":\"\"}]}";
    var names = std.process.Environ.Map.init(testing.allocator);
    defer names.deinit();
    const client: *Client = try .create(testing.allocator, testing.io, &names, .{ .server = .{ .path = "/no/such/server" } });
    defer client.destroy();
    client.session = try Session.init(testing.allocator, try wire.parse(wire.Session, testing.allocator, text));
    client.connection = .open;
    var before: u64 = 0;
    for (0..3) |_| {
        // It lived for a moment, and the next one does not even start.
        client.port = 1;
        client.server_ms = client.now();
        client.lose_server("");
        try testing.expect(client.is_resting());
        const wait = client.wait_ms().?;
        try testing.expect(wait > before);
        before = wait;
    }
    const ends = client.server_ends;
    client.retry_ms = client.now();
    try client.tick();
    try testing.expectEqual(ends + 1, client.server_ends);
    try testing.expect(client.is_resting());
}

const Nobody = struct {
    pub fn hear_socket(_: Nobody, _: *const net.News) void {}
};
