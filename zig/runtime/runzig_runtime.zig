const std = @import("std");

pub const ProbeMeta = struct {
    line: u32,
    column: u32,
    name: []const u8,
};

pub const LogMeta = struct {
    file_id: u32,
    line: u32,
    column: u32,
};

pub const LogLoopMeta = struct {
    file_id: u32,
    line: u32,
    column: u32,
    loop_line: u32,
    loop_column: u32,
    loop_name: []const u8,
};

const MAX_PREVIEW = 4096;
const MAX_EVENT = 64 * 1024;
var lock: std.atomic.Mutex = .unlocked;
var sequence: std.atomic.Value(u64) = .init(0);

// A probe in a hot loop must not send every hit: that was a record (a
// write, server work) per iteration, and the server cut the run off. Each
// probe sends its first hits as they happen; past those it keeps only its
// latest record (formatted, so bounded), sends it again whenever its hit
// count reaches a power of two, and once more when main returns (the
// instrumenter defers `flush` there), so the editor ends on the last value
// with the true hit count. A count, not a clock: reading one takes an `Io`
// in Zig 0.17. MAX_RECORDS bounds what a run sends while it runs (a
// program with very many probes); the final flush is one per probe.
// `std.process.exit`, a crash or a signal lose what is still waiting.
const MAX_HITS_PER_PROBE = 100;
const MAX_RECORDS = 10_000;
/// Room for a waiting record; one that does not fit is not kept.
const MAX_PENDING_EVENT = 16 * 1024;
var records: std.atomic.Value(u32) = .init(0);

/// One probe's state. Its newest record waits here, for whoever sends it.
/// Threads hit a probe at once, so every field is an atomic and nothing a
/// hit does waits on a write to fd 3.
const Probe = struct {
    hits: std.atomic.Value(u32) = .init(0),
    /// Held by a hit while it writes the snapshot below. A hit from another
    /// thread that finds it taken waits for it (a copy, nothing more) and
    /// then stores its own record if it is the newer one; a hit used to
    /// return and lose its value. See `publish`.
    busy: std.atomic.Value(bool) = .init(false),
    /// A seqlock: odd while a hit writes the snapshot, even when it is
    /// whole. A sender copies the snapshot out and checks this did not
    /// move, so sending holds nothing a hit needs. Every access to the
    /// snapshot is atomic, so a copy a writer overlapped is a torn copy
    /// thrown away, not a data race.
    version: std.atomic.Value(u32) = .init(0),
    /// The hit the snapshot is of (0: none yet) and the highest hit sent:
    /// a record and its count are one snapshot, and an older one is never
    /// sent after a newer one.
    snapshot: std.atomic.Value(u32) = .init(0),
    sent: std.atomic.Value(u32) = .init(0),
    /// Held by the one thread writing this probe's records. Only its holder
    /// moves `sent`, so a probe's records leave in increasing hit order:
    /// a hit that claimed an older record could be descheduled before its
    /// write and land after a newer one. Never waited on: a hit that finds
    /// it taken leaves its record in the snapshot, and the holder looks
    /// again once it lets go (see `sendLatest`).
    sending: std.atomic.Value(bool) = .init(false),
    listed: std.atomic.Value(bool) = .init(false),
    next: ?*Probe = null,
    /// 0 when the record did not fit.
    len: std.atomic.Value(usize) = .init(0),
    event: [EVENT_WORDS]usize = @splat(0),
};

const EVENT_WORDS = MAX_PENDING_EVENT / @sizeOf(usize);

/// How deep this thread is in `publish`. Nothing in there calls the
/// program, so only a signal handler that probes while its own thread
/// holds a `busy` finds it non-zero: that hit cannot wait for a writer it
/// interrupted, and its value is dropped.
threadlocal var publishing: u32 = 0;

/// Every probe that has had a record waiting, for `flush`.
var waiting_probes: std.atomic.Value(?*Probe) = .init(null);

/// One state per probe id, which is comptime: no lookup at run time. The
/// struct captures the id, so each id is its own type with its own state.
fn ProbeState(comptime probe_id: []const u8) type {
    return struct {
        const id = probe_id;
        var state: Probe = .{};
    };
}

/// Whether one more record fits the run's budget.
fn spend() bool {
    return records.load(.monotonic) < MAX_RECORDS and records.fetchAdd(1, .monotonic) < MAX_RECORDS;
}

extern "c" fn write(fd: c_int, buffer: [*]const u8, count: usize) isize;

/// One write(2). On Linux without libc, straight to the kernel: the
/// server's incremental compile server builds sessions without libc, which
/// Zig 0.17 cannot yet link incrementally. Everywhere else, through libc.
fn writeSome(fd: c_int, bytes: []const u8) isize {
    const builtin = @import("builtin");
    if (builtin.os.tag == .linux and !builtin.link_libc) {
        const result = std.os.linux.write(fd, bytes.ptr, bytes.len);
        return if (std.os.linux.errno(result) == .SUCCESS) @intCast(result) else -1;
    }
    return write(fd, bytes.ptr, bytes.len);
}

fn writeAllFd(fd: c_int, bytes: []const u8) void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const result = writeSome(fd, bytes[offset..]);
        if (result <= 0) return;
        offset += @intCast(result);
    }
}

/// Where the tests read the records instead of fd 3.
var test_capture: if (@import("builtin").is_test) ?*std.Io.Writer else void =
    if (@import("builtin").is_test) null else {};

fn writeAllFd3(bytes: []const u8) void {
    if (@import("builtin").is_test) if (test_capture) |capture| {
        capture.writeAll(bytes) catch {};
        return;
    };
    writeAllFd(3, bytes);
}

// None of the functions that the instrumenter calls is `inline`: with
// `-fincremental` on Linux, Zig 0.17 takes what comes after an inlined call
// for lines of this file, so a panic was told at the wrong place.
pub fn logSource(comptime meta: LogMeta) void {
    // A function instrumented here may be evaluated at comptime through
    // its call site; emitting there is a compile error injected into valid
    // code. Comptime evaluation simply observes nothing.
    if (@inComptime()) return;
    var marker_buffer: [96]u8 = undefined;
    var marker_writer: std.Io.Writer = .fixed(&marker_buffer);
    marker_writer.print("\x1eATOMIS_LOG:{d}:{d}:{d}\x1f", .{ meta.file_id, meta.line, meta.column }) catch return;
    writeAllFd(2, marker_writer.buffered());
}

fn appendJsonString(writer: *std.Io.Writer, value: []const u8) !void {
    try writer.writeByte('"');
    for (value) |byte| switch (byte) {
        '"' => try writer.writeAll("\\\""),
        '\\' => try writer.writeAll("\\\\"),
        '\n' => try writer.writeAll("\\n"),
        '\r' => try writer.writeAll("\\r"),
        '\t' => try writer.writeAll("\\t"),
        0...8, 11...12, 14...0x1f => try writer.print("\\u00{x:0>2}", .{byte}),
        else => try writer.writeByte(byte),
    };
    try writer.writeByte('"');
}

fn renderPreview(writer: *std.Io.Writer, value_ptr: anytype) !void {
    const T = @TypeOf(value_ptr.*);
    switch (@typeInfo(T)) {
        .type, .void, .noreturn, .frame, .@"anyframe", .@"fn", .@"opaque", .undefined, .null, .enum_literal => try writer.print("<unavailable: {s}>", .{@typeName(T)}),
        .pointer => |pointer| switch (pointer.size) {
            // String literals are `*const [N:0]u8`: show the text, not the
            // address. Other pointers-to-array preview their pointee too.
            .one => switch (@typeInfo(pointer.child)) {
                .array => |array| {
                    if (array.child == u8) {
                        try appendJsonString(writer, value_ptr.*.*[0..]);
                    } else try writer.print("{any}", .{value_ptr.*.*});
                },
                else => try writer.print("0x{x}", .{@intFromPtr(value_ptr.*)}),
            },
            .many, .c => try writer.print("0x{x}", .{@intFromPtr(value_ptr.*)}),
            .slice => {
                const value = value_ptr.*;
                if (pointer.child == u8) {
                    const shown = value[0..@min(value.len, 512)];
                    try appendJsonString(writer, shown);
                    if (shown.len != value.len) try writer.writeAll("…");
                } else {
                    const shown = value[0..@min(value.len, 32)];
                    try writer.print("{any}", .{shown});
                    if (shown.len != value.len) try writer.writeAll("…");
                }
            },
        },
        .array => |array| {
            if (array.child == u8) {
                try appendJsonString(writer, value_ptr.*[0..]);
            } else try writer.print("{any}", .{value_ptr.*});
        },
        else => try writer.print("{any}", .{value_ptr.*}),
    }
}

/// Types with no runtime representation (`type`, enum literals, `null`, a
/// struct holding one): `const T = @TypeOf(x);` is a valid local, but a
/// pointer to it cannot be read at runtime, so a probe on it was a compile
/// error injected into valid code. Pointers are not followed: one is
/// runtime unless its child is, and recursing could loop on `*Self`.
fn comptimeOnly(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .type, .comptime_int, .comptime_float, .enum_literal, .null, .undefined, .@"fn", .noreturn, .@"opaque" => true,
        .pointer => |pointer| switch (@typeInfo(pointer.child)) {
            .type, .comptime_int, .comptime_float, .enum_literal => true,
            else => false,
        },
        .array => |array| comptimeOnly(array.child),
        .optional => |optional| comptimeOnly(optional.child),
        .error_union => |error_union| comptimeOnly(error_union.payload),
        .@"struct" => |structure| inline for (structure.field_types, structure.field_attrs) |Field, attributes| {
            if (!attributes.@"comptime" and comptimeOnly(Field)) break true;
        } else false,
        .@"union" => |tagged| inline for (tagged.field_types) |Field| {
            if (comptimeOnly(Field)) break true;
        } else false,
        else => false,
    };
}

/// The runtime integer a comptime integer is shown as, or null when no
/// 128-bit integer holds it (`1 << 200`): such a value is simply not shown.
fn IntCarrier(comptime value: comptime_int) ?type {
    if (std.math.minInt(i128) <= value and value <= std.math.maxInt(i128)) return i128;
    if (0 <= value and value <= std.math.maxInt(u128)) return u128;
    return null;
}

// The `pub inline` entry points below stay inline only for what needs the
// call site: `@inComptime()` and materialising comptime numbers. The
// formatting lives in ordinary functions, so their buffers (~70 KB) take
// stack once, at the innermost call, instead of in every frame of the
// user's function: a 200-deep recursion with two probes overflowed.
pub fn logSourceLoop(comptime meta: LogLoopMeta, value: anytype) void {
    if (@inComptime()) return;
    switch (@typeInfo(@TypeOf(value))) {
        // `const limit = 1 << 200;` named by a loop condition is valid
        // Zig, and forcing it into `i128` was a compile error: past what a
        // 128-bit integer holds the marker carries no value.
        .comptime_int => if (comptime IntCarrier(value)) |Carrier| {
            const materialized: Carrier = value;
            emitLogSourceLoop(meta, &materialized);
        } else logSource(.{ .file_id = meta.file_id, .line = meta.line, .column = meta.column }),
        .comptime_float => {
            const materialized: f128 = value;
            emitLogSourceLoop(meta, &materialized);
        },
        else => {
            if (comptime comptimeOnly(@TypeOf(value))) return logSource(.{ .file_id = meta.file_id, .line = meta.line, .column = meta.column });
            const materialized = value;
            emitLogSourceLoop(meta, &materialized);
        },
    }
}

fn emitLogSourceLoop(comptime meta: LogLoopMeta, value_ptr: anytype) void {
    var value_buffer: [MAX_PREVIEW]u8 = undefined;
    var value_writer: std.Io.Writer = .fixed(&value_buffer);
    renderPreview(&value_writer, value_ptr) catch {
        value_writer = .fixed(&value_buffer);
        value_writer.writeAll("<preview unavailable>") catch return;
    };

    var marker_buffer: [MAX_PREVIEW + 256]u8 = undefined;
    var marker_writer: std.Io.Writer = .fixed(&marker_buffer);
    marker_writer.print("\x1eATOMIS_LOG:{d}:{d}:{d}:{d}:{d}:{s}:", .{
        meta.file_id,
        meta.line,
        meta.column,
        meta.loop_line,
        meta.loop_column,
        meta.loop_name,
    }) catch return;
    marker_writer.writeAll(value_writer.buffered()) catch return;
    marker_writer.writeByte('\x1f') catch return;

    while (!lock.tryLock()) std.atomic.spinLoopHint();
    defer lock.unlock();
    writeAllFd(2, marker_writer.buffered());
}

pub fn probe(comptime probe_id: []const u8, value: anytype, comptime meta: ProbeMeta) void {
    if (@inComptime()) return;
    switch (@typeInfo(@TypeOf(value))) {
        .comptime_int => if (comptime IntCarrier(value)) |Carrier| {
            const materialized: Carrier = value;
            emit(probe_id, &materialized, meta);
        },
        .comptime_float => {
            const materialized: f128 = value;
            emit(probe_id, &materialized, meta);
        },
        else => {
            if (comptime comptimeOnly(@TypeOf(value))) return;
            const materialized = value;
            emit(probe_id, &materialized, meta);
        },
    }
}

/// Appends the optional low-level layout fields (bits/sizeBytes/alignBytes
/// and struct field offsets) that power the editor's peek panel. All type
/// facts are comptime; only the field previews render at runtime.
fn appendLayout(event_writer: *std.Io.Writer, value_ptr: anytype) !void {
    const T = @TypeOf(value_ptr.*);
    switch (@typeInfo(T)) {
        .int => try event_writer.print(",\"bits\":{d}", .{@bitSizeOf(T)}),
        .bool => try event_writer.writeAll(",\"bits\":1"),
        else => {},
    }
    switch (@typeInfo(T)) {
        .int, .float, .bool, .@"struct", .array, .@"enum", .optional, .pointer, .vector, .@"union" => {
            try event_writer.print(",\"sizeBytes\":{d},\"alignBytes\":{d}", .{ @sizeOf(T), @alignOf(T) });
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .@"struct" => |structure| if (structure.layout != .@"packed" and !structure.is_tuple and structure.field_names.len > 0 and structure.field_names.len <= 12) {
            try event_writer.writeAll(",\"fields\":[");
            comptime var first = true;
            inline for (structure.field_names, structure.field_types, structure.field_attrs) |name, Field, attributes| {
                if (!attributes.@"comptime") {
                    if (!first) try event_writer.writeByte(',');
                    first = false;
                    try event_writer.writeAll("{\"name\":");
                    try appendJsonString(event_writer, name);
                    try event_writer.writeAll(",\"typeName\":");
                    try appendJsonString(event_writer, @typeName(Field));
                    try event_writer.print(",\"offset\":{d},\"size\":{d},\"preview\":", .{ @offsetOf(T, name), @sizeOf(Field) });
                    var field_buffer: [256]u8 = undefined;
                    var field_writer: std.Io.Writer = .fixed(field_buffer[0 .. field_buffer.len - 8]);
                    renderPreview(&field_writer, &@field(value_ptr.*, name)) catch {};
                    try appendJsonString(event_writer, field_writer.buffered());
                    try event_writer.writeByte('}');
                }
            }
            try event_writer.writeAll("]");
        },
        else => {},
    }
}

/// The record up to its hit count and sequence, which are added when it
/// is sent.
fn writeEvent(event_writer: *std.Io.Writer, comptime probe_id: []const u8, value_ptr: anytype, comptime meta: ProbeMeta) !void {
    var preview_buffer: [MAX_PREVIEW]u8 = undefined;
    var preview_writer: std.Io.Writer = .fixed(preview_buffer[0 .. MAX_PREVIEW - 8]);
    var truncated = false;
    renderPreview(&preview_writer, value_ptr) catch {
        truncated = true;
    };
    const preview = preview_writer.buffered();

    try event_writer.writeAll("{\"protocolVersion\":1,\"kind\":\"probe_value\",\"probeId\":");
    try appendJsonString(event_writer, probe_id);
    try event_writer.writeAll(",\"name\":");
    try appendJsonString(event_writer, meta.name);
    try event_writer.print(",\"line\":{d},\"column\":{d},\"typeName\":", .{ meta.line, meta.column });
    try appendJsonString(event_writer, @typeName(@TypeOf(value_ptr.*)));
    try event_writer.writeAll(",\"preview\":");
    try appendJsonString(event_writer, preview);
    try appendLayout(event_writer, value_ptr);
    try event_writer.print(",\"truncated\":{s}", .{if (truncated) "true" else "false"});
}

fn send(event: []const u8, hits: u32) void {
    var tail_buffer: [64]u8 = undefined;
    var tail: std.Io.Writer = .fixed(&tail_buffer);
    while (!lock.tryLock()) std.atomic.spinLoopHint();
    defer lock.unlock();
    // Numbered under the write lock, so records leave in sequence order.
    tail.print(",\"hits\":{d},\"sequence\":{d}}}\n", .{ hits, sequence.fetchAdd(1, .monotonic) + 1 }) catch return;
    writeAllFd3(event);
    writeAllFd3(tail.buffered());
}

/// Stores `event` as the probe's snapshot of hit `hit`, unless a newer one
/// is there already. Writers take turns on `busy`; a contended one waits
/// for the copy in progress, then stores its own if it is newer.
fn publish(probe_state: *Probe, hit: u32, event: []const u8) void {
    // Counted before `busy` is taken and after it is let go: a signal
    // handler that probes anywhere in between finds the count non-zero
    // and never waits for a `busy` its own thread holds.
    publishing += 1;
    defer publishing -= 1;
    if (publishing > 1) {
        // A signal handler on a thread inside `publish`: it must not wait
        // for the writer it interrupted, so it stores only if it is free.
        if (probe_state.busy.swap(true, .acquire)) return;
    } else {
        while (probe_state.busy.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    testInterrupt(probe_state);
    defer {
        testInterrupt(probe_state);
        probe_state.busy.store(false, .release);
    }
    store(probe_state, hit, event);
}

/// Test builds: a "signal handler" run on this thread while it holds a
/// `busy`, right after taking it and right before letting it go.
var test_interrupt: if (@import("builtin").is_test) ?*const fn (*Probe) void else void =
    if (@import("builtin").is_test) null else {};

fn testInterrupt(probe_state: *Probe) void {
    if (@import("builtin").is_test) if (test_interrupt) |interrupt| interrupt(probe_state);
}

/// `publish`'s copy, with `busy` held.
fn store(probe_state: *Probe, hit: u32, event: []const u8) void {
    if (hit <= probe_state.snapshot.load(.monotonic)) return;
    const len = if (event.len <= MAX_PENDING_EVENT) event.len else 0;
    // Odd: a copy taken from here on is thrown away. A read-modify-write,
    // so the stores below cannot move before it (Zig 0.17 has no fences).
    const version = probe_state.version.fetchAdd(1, .acq_rel);
    var word: usize = 0;
    while (word * @sizeOf(usize) < len) : (word += 1) {
        var bytes: [@sizeOf(usize)]u8 = @splat(0);
        const from = word * @sizeOf(usize);
        const to = @min(from + @sizeOf(usize), len);
        @memcpy(bytes[0 .. to - from], event[from..to]);
        @atomicStore(usize, &probe_state.event[word], @bitCast(bytes), .monotonic);
    }
    probe_state.len.store(len, .monotonic);
    // Sequentially consistent: a hit that stores this and then fails to
    // take `sending` relies on the holder seeing it (see `sendLatest`).
    probe_state.snapshot.store(hit, .seq_cst);
    probe_state.version.store(version + 2, .release);
}

const Snapshot = struct { hit: u32, len: usize };

/// Copies the snapshot into `copy`; null if writers kept overlapping it.
fn readSnapshot(probe_state: *Probe, copy: *[EVENT_WORDS]usize) ?Snapshot {
    var attempt: u32 = 0;
    while (attempt < 64) : (attempt += 1) {
        const version = probe_state.version.load(.acquire);
        if (version & 1 != 0) {
            std.atomic.spinLoopHint();
            continue;
        }
        const hit = probe_state.snapshot.load(.monotonic);
        const len = @min(probe_state.len.load(.monotonic), MAX_PENDING_EVENT);
        const words = (len + @sizeOf(usize) - 1) / @sizeOf(usize);
        for (copy[0..words], probe_state.event[0..words]) |*to, *from| to.* = @atomicLoad(usize, from, .monotonic);
        // A read-modify-write that changes nothing: unlike a load, it keeps
        // the copy above from moving after it (Zig 0.17 has no fences).
        if (probe_state.version.fetchAdd(0, .acq_rel) != version) continue;
        return .{ .hit = hit, .len = len };
    }
    return null;
}

/// A record a hit formatted itself: sent as it is when it is the newest,
/// which also covers one too long for the snapshot.
const Own = struct { hit: u32, event: []const u8 };

/// With `sending` held: writes the newest of `own` and the snapshot if it
/// is newer than every record sent.
fn sendNewest(probe_state: *Probe, own: ?Own) void {
    const sent = probe_state.sent.load(.monotonic);
    if (own) |mine| if (probe_state.snapshot.load(.seq_cst) <= mine.hit) {
        if (mine.hit <= sent) return;
        probe_state.sent.store(mine.hit, .monotonic);
        send(mine.event, mine.hit);
        return;
    };
    var copy: [EVENT_WORDS]usize = undefined;
    if (readSnapshot(probe_state, &copy)) |snapshot| {
        if (snapshot.hit <= sent) return;
        probe_state.sent.store(snapshot.hit, .monotonic);
        if (snapshot.len > 0) send(std.mem.sliceAsBytes(copy[0..])[0..snapshot.len], snapshot.hit);
        return;
    }
    // Writers kept overlapping the copy: what this hit has, if newer; the
    // snapshot is sent by a later pass.
    if (own) |mine| if (mine.hit > sent) {
        probe_state.sent.store(mine.hit, .monotonic);
        send(mine.event, mine.hit);
    };
}

/// Sends the probe's newest record if no newer one was sent, from the one
/// thread holding `sending`. The caller has spent the first record of the
/// budget (or this is the final flush). A thread that finds `sending`
/// taken returns at once: the holder, once it lets go, looks at the
/// snapshot again and sends a newer one it finds there. The release and
/// that look, like the hit's store of the snapshot and its attempt to take
/// `sending`, are sequentially consistent, so one of the two always sees
/// the other.
fn sendLatest(probe_state: *Probe, own: ?Own, final: bool) void {
    var mine = own;
    var round: u32 = 0;
    while (round < 8) : (round += 1) {
        if (probe_state.sending.swap(true, .seq_cst)) return;
        sendNewest(probe_state, mine);
        probe_state.sending.store(false, .seq_cst);
        mine = null;
        if (probe_state.snapshot.load(.seq_cst) <= probe_state.sent.load(.monotonic)) return;
        if (!final and !spend()) return;
    }
}

fn emit(comptime probe_id: []const u8, value_ptr: anytype, comptime meta: ProbeMeta) void {
    const probe_state = &ProbeState(probe_id).state;
    const hits = probe_state.hits.fetchAdd(1, .monotonic) + 1;
    const direct = hits <= MAX_HITS_PER_PROBE and spend();
    // A hit older than the record waiting is not even formatted.
    const stale = !direct and (hits <= probe_state.snapshot.load(.monotonic) or hits <= probe_state.sent.load(.monotonic));
    var event_buffer: [MAX_EVENT]u8 = undefined;
    var event: []const u8 = &.{};
    if (!stale) {
        var event_writer: std.Io.Writer = .fixed(if (direct) &event_buffer else event_buffer[0..MAX_PENDING_EVENT]);
        const fits = if (writeEvent(&event_writer, probe_id, value_ptr, meta)) true else |_| false;
        if (direct and !fits) return;
        if (fits) event = event_writer.buffered();
        publish(probe_state, hits, event);
        if (!probe_state.listed.swap(true, .acq_rel)) {
            var head = waiting_probes.load(.acquire);
            while (true) {
                probe_state.next = head;
                head = waiting_probes.cmpxchgWeak(head, probe_state, .acq_rel, .acquire) orelse break;
            }
        }
    }
    if (direct) {
        sendLatest(probe_state, .{ .hit = hits, .event = event }, false);
    } else if (hits & (hits - 1) == 0 and spend()) {
        sendLatest(probe_state, null, false);
    }
}

/// Sends what the probes still hold. Deferred at the top of `main` by the
/// instrumenter. A hit while it sends (another thread still running) is
/// sent by a further pass; a few at most, so it always ends.
pub fn flush() void {
    // A program may run main at comptime (`comptime { main(); }`): there
    // is nothing to send, and the state below exists only at run time.
    if (@inComptime()) return;
    var pass: u32 = 0;
    while (pass < 3) : (pass += 1) {
        var sent_any = false;
        var next = waiting_probes.load(.acquire);
        while (next) |probe_state| : (next = probe_state.next) {
            if (probe_state.snapshot.load(.monotonic) <= probe_state.sent.load(.monotonic)) continue;
            sendLatest(probe_state, null, true);
            sent_any = true;
        }
        if (!sent_any) return;
    }
}

test "preview scalar and JSON escaping" {
    var value: i32 = -42;
    var buffer: [128]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderPreview(&writer, &value);
    try std.testing.expectEqualStrings("-42", writer.buffered());

    var json_buffer: [128]u8 = undefined;
    var json_writer: std.Io.Writer = .fixed(&json_buffer);
    try appendJsonString(&json_writer, "a\n\"b");
    try std.testing.expectEqualStrings("\"a\\n\\\"b\"", json_writer.buffered());
}

test "preview values" {
    const Choice = enum { first, second };
    const Tagged = union(enum) { number: i32, empty };
    var boolean = true;
    var signed: i32 = -7;
    var unsigned: u64 = 9;
    var float: f64 = 1.5;
    var choice: Choice = .second;
    var optional_null: ?u8 = null;
    var optional_value: ?u8 = 3;
    var error_success: anyerror!i32 = 4;
    var error_value: anyerror!i32 = error.TestFailure;
    var string: []const u8 = "hello";
    var array = [_]i16{ 1, 2, 3 };
    var slice: []i16 = &array;
    var structure = struct { x: i32, ok: bool }{ .x = 3, .ok = true };
    var tuple = .{ @as(i32, 2), true };
    var tagged: Tagged = .{ .number = 8 };
    var pointee: i32 = 11;
    var pointer: *i32 = &pointee;
    inline for (.{
        &boolean,        &signed,        &unsigned,    &float,   &choice, &optional_null,
        &optional_value, &error_success, &error_value, &string,  &array,  &slice,
        &structure,      &tuple,         &tagged,      &pointer,
    }) |value| {
        var buffer: [512]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try renderPreview(&writer, value);
        try std.testing.expect(writer.buffered().len > 0);
    }
}

test "string literal pointers preview their text" {
    const text: *const [4:0]u8 = "hola";
    var buffer: [64]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try renderPreview(&writer, &text);
    try std.testing.expectEqualStrings("\"hola\"", writer.buffered());

    var numbers = [_]i16{ 1, 2 };
    const numbers_ptr: *const [2]i16 = &numbers;
    var array_writer: std.Io.Writer = .fixed(&buffer);
    try renderPreview(&array_writer, &numbers_ptr);
    try std.testing.expect(array_writer.buffered().len > 0);
}

test "layout metadata for ints and structs" {
    var flags: u8 = 43;
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try appendLayout(&writer, &flags);
    try std.testing.expectEqualStrings(",\"bits\":8,\"sizeBytes\":1,\"alignBytes\":1", writer.buffered());

    const Pixel = extern struct { r: u8, g: u8, b: u8, a: u8 };
    var px: Pixel = .{ .r = 255, .g = 128, .b = 64, .a = 255 };
    var struct_buffer: [1024]u8 = undefined;
    var struct_writer: std.Io.Writer = .fixed(&struct_buffer);
    try appendLayout(&struct_writer, &px);
    const rendered = struct_writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, rendered, "\"sizeBytes\":4") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "{\"name\":\"g\",\"typeName\":\"u8\",\"offset\":1,\"size\":1,\"preview\":\"128\"}") != null);

    var tuple = .{ @as(i32, 2), true };
    var tuple_writer: std.Io.Writer = .fixed(&struct_buffer);
    try appendLayout(&tuple_writer, &tuple);
    try std.testing.expect(std.mem.indexOf(u8, tuple_writer.buffered(), "fields") == null);
}

test "preview truncates through bounded writer" {
    var large: [100]u32 = @splat(123456);
    var buffer: [32]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try std.testing.expectError(error.WriteFailed, renderPreview(&writer, &large));
}

test "comptime-only types are recognised" {
    const Kind = enum { fast, slow };
    inline for (.{ type, comptime_int, @TypeOf(.fast), @TypeOf(null), struct { t: type }, ?type, [2]type }) |T| {
        try std.testing.expect(comptimeOnly(T));
    }
    inline for (.{ u8, []const u8, *const fn () void, Kind, struct { next: ?*@This() }, struct { comptime t: type = u8, x: i32 } }) |T| {
        try std.testing.expect(!comptimeOnly(T));
    }
}

test "probes of comptime-only values compile and observe nothing" {
    // `const T = @TypeOf(x);` instrumented was "cannot load comptime-only
    // type 'type'" in a valid program.
    const x: u16 = 7;
    const T = @TypeOf(x);
    probe("0123456789abcdef0123456789abcdef", T, .{ .line = 1, .column = 1, .name = "T" });
    probe("0123456789abcdef0123456789abcdef", .fast, .{ .line = 1, .column = 1, .name = "mode" });
    // Compiled, not run: it would print a plain log marker to stderr.
    var emit_marker = false;
    _ = &emit_marker;
    if (emit_marker) logSourceLoop(.{ .file_id = 0, .line = 1, .column = 1, .loop_line = 1, .loop_column = 1, .loop_name = "std" }, std);
}

test "comptime integers past 128 bits compile and observe nothing" {
    try std.testing.expectEqual(i128, IntCarrier(-1).?);
    try std.testing.expectEqual(u128, IntCarrier(std.math.maxInt(u128)).?);
    try std.testing.expect(IntCarrier(1 << 200) == null);
    try std.testing.expect(IntCarrier(std.math.minInt(i128) - 1) == null);
    const big = 1 << 200;
    probe("0123456789abcdef0123456789abcdef", big, .{ .line = 1, .column = 1, .name = "big" });
    var emit_marker = false;
    _ = &emit_marker;
    if (emit_marker) logSourceLoop(.{ .file_id = 0, .line = 1, .column = 1, .loop_line = 1, .loop_column = 1, .loop_name = "big" }, big);
}

test "past its first hundred hits a probe keeps its latest record for the flush" {
    for (0..300) |n| emit("probe-a", &@as(u32, @intCast(n)), .{ .line = 1, .column = 1, .name = "a" });
    const state = &ProbeState("probe-a").state;
    try std.testing.expectEqual(@as(u32, 300), state.hits.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 300), state.snapshot.load(.monotonic));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceAsBytes(state.event[0..])[0..state.len.load(.monotonic)], "\"preview\":\"299\"") != null);
    // Another id has a state of its own. Its one hit was sent as it came.
    emit("probe-b", &@as(u32, 7), .{ .line = 1, .column = 1, .name = "b" });
    try std.testing.expectEqual(@as(u32, 1), ProbeState("probe-b").state.hits.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 1), ProbeState("probe-b").state.sent.load(.monotonic));
    flush();
    try std.testing.expectEqual(@as(u32, 300), state.sent.load(.monotonic));
    // A hundred and one more ids of a hundred hits each overrun the run:
    // their last hits wait for the flush instead.
    @setEvalBranchQuota(100_000);
    inline for (0..101) |n| {
        for (0..MAX_HITS_PER_PROBE) |hit| {
            emit(std.fmt.comptimePrint("budget-{d}", .{n}), &@as(usize, hit), .{ .line = 1, .column = 1, .name = "v" });
        }
    }
    try std.testing.expect(records.load(.monotonic) >= MAX_RECORDS);
    try std.testing.expect(ProbeState("budget-100").state.snapshot.load(.monotonic) > ProbeState("budget-100").state.sent.load(.monotonic));
}

/// The `"hits":N` of each record `name` sent, in the order they were written.
fn sentHits(records_text: []const u8, name: []const u8, into: []u32) ![]u32 {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, records_text, '\n');
    var needle_buffer: [64]u8 = undefined;
    const needle = try std.fmt.bufPrint(&needle_buffer, "\"name\":\"{s}\"", .{name});
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, needle) == null) continue;
        const at = std.mem.indexOf(u8, line, "\"hits\":") orelse return error.NoHits;
        const digits = line[at + 7 ..];
        const end = std.mem.indexOfScalar(u8, digits, ',') orelse return error.NoHits;
        into[count] = try std.fmt.parseInt(u32, digits[0..end], 10);
        count += 1;
    }
    return into[0..count];
}

fn hammer(times: u32) void {
    var n: u32 = 0;
    while (n < times) : (n += 1) emit("stress", &n, .{ .line = 1, .column = 1, .name = "stress" });
}

test "threads hitting one probe: its records leave in hit order, and the last has the true count" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const buffer = try std.testing.allocator.alloc(u8, 8 << 20);
    defer std.testing.allocator.free(buffer);
    var capture: std.Io.Writer = .fixed(buffer);
    test_capture = &capture;
    defer test_capture = null;
    // A fresh run's budget: an earlier test spent it.
    records.store(0, .monotonic);
    const threads = 8;
    const per_thread = 20_000;
    var workers: [threads]std.Thread = undefined;
    for (&workers) |*worker| worker.* = try std.Thread.spawn(.{}, hammer, .{per_thread});
    for (workers) |worker| worker.join();
    flush();
    var hits_buffer: [4096]u32 = undefined;
    const sent = try sentHits(capture.buffered(), "stress", &hits_buffer);
    // Not a count of records: a hit can find another's newer value already
    // stored (or the sender busy) and leave it to that one, so how many of
    // the first hundred go out depends on the schedule. Their order and the
    // last count do not.
    try std.testing.expect(sent.len > 0);
    for (sent[0 .. sent.len - 1], sent[1..]) |before, after| {
        if (after <= before) {
            std.debug.print("records out of hit order: {d} then {d}\n", .{ before, after });
            return error.OutOfOrder;
        }
    }
    try std.testing.expectEqual(@as(u32, threads * per_thread), sent[sent.len - 1]);
}

fn hitOnce(value: u32) void {
    emit("contended", &value, .{ .line = 1, .column = 1, .name = "contended" });
}

test "a hit that finds another writing the snapshot stores its own value after it" {
    if (@import("builtin").single_threaded) return error.SkipZigTest;
    const state = &ProbeState("contended").state;
    // Past the direct hits, so the next one only waits in the snapshot.
    state.hits.store(1000, .monotonic);
    // Another writer holds the snapshot.
    state.busy.store(true, .release);
    const worker = try std.Thread.spawn(.{}, hitOnce, .{@as(u32, 42)});
    while (state.hits.load(.monotonic) == 1000) std.atomic.spinLoopHint();
    std.testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
    state.busy.store(false, .release);
    worker.join();
    try std.testing.expectEqual(@as(u32, 1001), state.snapshot.load(.monotonic));
    try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceAsBytes(state.event[0..])[0..state.len.load(.monotonic)], "\"preview\":\"42\"") != null);
}

fn interruptOnce(probe_state: *Probe) void {
    // The handler runs once per window, and not inside itself.
    const self = struct {
        var depth: u32 = 0;
    };
    if (self.depth > 0) return;
    self.depth += 1;
    defer self.depth -= 1;
    interrupted += 1;
    publish(probe_state, 1_000_000 + interrupted, "{}");
}
var interrupted: u32 = 0;

test "a signal handler that probes while its thread holds the snapshot does not wait for it" {
    const state = &ProbeState("interrupted").state;
    test_interrupt = &interruptOnce;
    defer test_interrupt = null;
    interrupted = 0;
    // Hangs here, on a `busy` this very thread holds, if the handler can
    // find the count at zero.
    publish(state, 7, "{\"preview\":\"7\"}");
    // Interrupted right after taking `busy` and right before letting it go.
    try std.testing.expectEqual(@as(u32, 2), interrupted);
    // The handler's values were dropped; the interrupted store stands.
    try std.testing.expectEqual(@as(u32, 7), state.snapshot.load(.monotonic));
    try std.testing.expect(!state.busy.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), publishing);
}
