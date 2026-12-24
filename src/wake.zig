//! A thread that waits for a language server, because the window waits only for its own things. It
//! reads nothing: it sends an empty line through a channel, and the window reads what there is.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");

pub const Wake = struct {
    thread: ?std.Thread = null,
    /// The window writes a byte here after it read everything, and closes it at the end.
    ask: std.c.fd_t = -1,
    asked: std.c.fd_t = -1,

    pub fn start(wake: *Wake, link: *const c.server, end: gpuzi.ChannelEnd) !void {
        var pipe: [2]std.c.fd_t = undefined;
        if (std.c.pipe(&pipe) != 0) return error.NoPipe;
        wake.asked = pipe[0];
        wake.ask = pipe[1];
        errdefer wake.stop();
        const files: Files = .{ .asked = pipe[0], .in = link.in, .out = link.out };
        wake.thread = try std.Thread.spawn(.{}, wait, .{ files, end });
        wake.again(link);
    }

    /// The next thing that the server says, or that it can read more, wakes the window. Somebody
    /// calls it after reading what there was, and after anything that is said to the server.
    pub fn again(wake: *const Wake, link: *const c.server) void {
        if (wake.thread == null or link.out < 0) return;
        const is_sending: u8 = @intFromBool(c.server_is_sending(link));
        _ = std.c.write(wake.ask, &.{is_sending}, 1);
    }

    /// Before the server ends, which closes its files.
    pub fn stop(wake: *Wake) void {
        if (wake.ask >= 0) _ = std.c.close(wake.ask);
        if (wake.thread) |thread| thread.join();
        if (wake.asked >= 0) _ = std.c.close(wake.asked);
        wake.* = .{};
    }

    const Files = struct { asked: std.c.fd_t, in: std.c.fd_t, out: std.c.fd_t };

    fn wait(files: Files, end: gpuzi.ChannelEnd) void {
        defer end.close();
        while (true) {
            var is_sending: [1]u8 = undefined;
            if (std.c.read(files.asked, &is_sending, 1) != 1) return;
            var polled = [_]std.c.pollfd{
                .{ .fd = files.asked, .events = std.c.POLL.IN, .revents = 0 },
                .{ .fd = files.out, .events = std.c.POLL.IN, .revents = 0 },
                .{ .fd = if (is_sending[0] == 1) files.in else -1, .events = std.c.POLL.OUT, .revents = 0 },
            };
            if (std.c.poll(&polled, polled.len, -1) < 0) continue;
            if (polled[0].revents & std.c.POLL.HUP != 0) return;
            // Now something waits to be sent, or nothing does.
            if (polled[0].revents != 0) continue;
            if (!end.send("\n")) return;
        }
    }
};
