//! Owned, DPI-aware fonts for native Win32 controls.

const std = @import("std");
const c = @import("../../os/windows/c.zig").c;

pub const Message = struct {
    handle: c.HFONT = null,

    /// Replace the current font transactionally and apply it to every control.
    /// The old font stays alive until all controls reference the replacement.
    pub fn update(
        self: *Message,
        dpi_: c.UINT,
        controls: []const c.HWND,
    ) !void {
        const replacement = try createMessage(normalizeDpi(dpi_));
        for (controls) |control| {
            if (control == null) continue;
            _ = c.SendMessageW(
                control,
                c.WM_SETFONT,
                @intFromPtr(replacement),
                1,
            );
        }

        const previous = self.handle;
        self.handle = replacement;
        if (previous != null) _ = c.DeleteObject(@ptrCast(previous));
    }

    pub fn deinit(self: *Message) void {
        if (self.handle) |font| _ = c.DeleteObject(@ptrCast(font));
        self.* = .{};
    }
};

pub fn normalizeDpi(dpi: c.UINT) c.UINT {
    return if (dpi == 0)
        @intCast(c.USER_DEFAULT_SCREEN_DPI)
    else
        dpi;
}

pub fn scale(dpi_: c.UINT, logical: i32) i32 {
    return c.MulDiv(
        logical,
        @intCast(normalizeDpi(dpi_)),
        c.USER_DEFAULT_SCREEN_DPI,
    );
}

pub fn logFont(font: c.HFONT) !c.LOGFONTW {
    var result: c.LOGFONTW = undefined;
    if (c.GetObjectW(
        @ptrCast(font),
        @sizeOf(c.LOGFONTW),
        @ptrCast(&result),
    ) != @sizeOf(c.LOGFONTW)) return error.GetFontObjectFailed;
    return result;
}

fn createMessage(dpi: c.UINT) !c.HFONT {
    var metrics: c.NONCLIENTMETRICSW = std.mem.zeroes(c.NONCLIENTMETRICSW);
    metrics.cbSize = @sizeOf(c.NONCLIENTMETRICSW);
    if (c.SystemParametersInfoForDpi(
        c.SPI_GETNONCLIENTMETRICS,
        @sizeOf(c.NONCLIENTMETRICSW),
        @ptrCast(&metrics),
        0,
        dpi,
    ) == 0) return error.GetNonClientMetricsFailed;
    return c.CreateFontIndirectW(&metrics.lfMessageFont) orelse
        error.CreateMessageFontFailed;
}

test "Win32 control message font scales with DPI" {
    const testing = std.testing;
    var normal: Message = .{};
    defer normal.deinit();
    try normal.update(96, &.{});
    var scaled: Message = .{};
    defer scaled.deinit();
    try scaled.update(192, &.{});

    const normal_logfont = try logFont(normal.handle);
    const scaled_logfont = try logFont(scaled.handle);
    try testing.expect(@abs(scaled_logfont.lfHeight) > @abs(normal_logfont.lfHeight));
    try testing.expectEqual(@as(i32, 16), scale(192, 8));
}
