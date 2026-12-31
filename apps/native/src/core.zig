//! All that needs no window: the talk with the server, and what the app knows. `zig build core` tests it.
test {
    _ = @import("frames.zig");
    _ = @import("net.zig");
    _ = @import("sidecar.zig");
    _ = @import("language.zig");
    _ = @import("values.zig");
    _ = @import("paths.zig");
    _ = @import("wire.zig");
    _ = @import("output.zig");
    _ = @import("run.zig");
    _ = @import("preferences.zig");
    _ = @import("session.zig");
    _ = @import("client.zig");
    _ = @import("arrivals.zig");
    _ = @import("http.zig");
    _ = @import("demos.zig");
    _ = @import("overlay.zig");
}
