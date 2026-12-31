//! The top edge of a window without a strip for its title, which is how it is on a Mac: the system
//! leaves its three buttons over whatever Atomis draws in the corner. That is the side bar, or the
//! tabs when there is none, or a line of its own when there is neither.
const gpuzi = @import("gpuzi");
const action_zig = @import("action.zig");
const look = @import("look.zig");
const page_zig = @import("page.zig");
const ui = @import("ui.zig");
const Page = page_zig.Page;
const Context = gpuzi.Context(Page);

/// The first pixel of the first of the three. With this they are in the middle of the line.
pub const buttons_at = [2]i32{ 18, 15 };
pub const line_height: comptime_int = 44;
const key: u64 = 7 << 32;
pub const tabs_key = key + 3;
pub const panel_key = key + 4;

pub const Corner = enum { of_system, side_bar, tabs, alone };

/// How much of the line the three buttons take. Nothing in full screen, and out of a Mac.
pub fn taken(context: *const Context) f32 {
    return @floatFromInt(context.window_state().system_buttons.width);
}

/// Whether the top of the window is of Atomis. In full screen it stays as it was, without the buttons.
pub fn is_ours(context: *const Context) bool {
    return taken(context) > 0 or (action_zig.is_mac and context.window_state().is_full_screen);
}

/// A row at the top edge: as high as the line when the window has it.
pub fn row(context: *const Context, gap: f32, usual: gpuzi.Edges, is_in_corner: bool) gpuzi.Style {
    var style = ui.row(gap, usual);
    if (!is_ours(context)) return style;
    style.height = .{ .points = line_height };
    style.shrink = 0;
    style.padding.top = 0;
    style.padding.bottom = 0;
    if (is_in_corner) style.padding.left = @max(taken(context), usual.left);
    return style;
}

/// Pulling a row of the top moves the window, and what is pressed inside of it goes first.
pub fn keys(context: *const Context) *const gpuzi.Keys {
    return if (is_ours(context)) &.{ .moves_window = true } else &.{};
}

/// The first line of the side bar, with the button that hides it at the other end.
pub fn add_side_line(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    if (!is_ours(context)) return;
    try builder.open(.{ .key = key, .style = row(context, 0, ui.edges(0, 10), true), .keys = keys(context) });
    try ui.space(builder);
    try ui.icon_button(page, context, builder, .{
        .key = key + 1,
        .icon = .panel_left,
        .tip = action_zig.shown("Hide tree (Ctrl+B)"),
    }, context.on_with(.press, page_zig.Press{ .what = .toggle_tree }));
    builder.close();
}

/// The line of a window that has nothing else there. The buttons need it, and in full screen there
/// are none.
pub fn add_line(context: *const Context, builder: *gpuzi.Builder, fill: gpuzi.Color) !void {
    if (taken(context) == 0) return;
    try builder.leaf(.{ .key = key + 2, .fill = fill, .style = row(context, 0, ui.edges(0, 0), true), .keys = keys(context) });
}
