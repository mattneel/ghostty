//! Win32 keyboard translation into Ghostty's physical-key plus UTF-8 model.

const std = @import("std");
const input = @import("../../input.zig");
const c = @import("../../os/windows/c.zig").c;

pub const Translation = struct {
    event: input.KeyEvent,
    utf8: [32]u8 = undefined,
    utf8_len: u8 = 0,

    pub fn finalize(self: *Translation) input.KeyEvent {
        var event = self.event;
        event.utf8 = self.utf8[0..self.utf8_len];
        return event;
    }
};

/// Decoder for committed UTF-16 text delivered independently of a physical
/// key message (for example by an input method or accessibility tool).
pub const Utf16Decoder = struct {
    high_surrogate: ?u16 = null,

    pub fn reset(self: *Utf16Decoder) void {
        self.high_surrogate = null;
    }

    pub fn push(
        self: *Utf16Decoder,
        unit: u16,
        output: *[4]u8,
    ) !?[]const u8 {
        const codepoint: u21 = if (self.high_surrogate) |high| codepoint: {
            self.high_surrogate = null;
            if (!std.unicode.utf16IsLowSurrogate(unit))
                return error.ExpectedSecondSurrogateHalf;
            const pair = [2]u16{ high, unit };
            break :codepoint try std.unicode.utf16DecodeSurrogatePair(&pair);
        } else if (std.unicode.utf16IsHighSurrogate(unit)) {
            self.high_surrogate = unit;
            return null;
        } else if (std.unicode.utf16IsLowSurrogate(unit)) {
            return error.UnpairedLowSurrogate;
        } else @intCast(unit);

        const length = try std.unicode.utf8Encode(codepoint, output);
        return output[0..length];
    }
};

pub fn translateKey(
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) !Translation {
    const action: input.Action = switch (message) {
        c.WM_KEYUP, c.WM_SYSKEYUP => .release,
        c.WM_KEYDOWN, c.WM_SYSKEYDOWN => if (keyWasDown(lparam)) .repeat else .press,
        else => return error.NotAKeyMessage,
    };
    const scan_code = messageScanCode(@intCast(wparam), lparam);
    const physical_key = keyFromScanCode(scan_code);
    const mods = modifiers(physical_key, action);

    var result: Translation = .{ .event = .{
        .action = action,
        .key = physical_key,
        .mods = mods,
        .unshifted_codepoint = unshiftedCodepoint(@intCast(wparam)),
    } };
    if (action == .release) return result;

    var keyboard_state: [256]c.BYTE = undefined;
    if (c.GetKeyboardState(&keyboard_state) == 0) return error.GetKeyboardStateFailed;

    var utf16: [8]u16 = undefined;
    const count = c.ToUnicodeEx(
        @intCast(wparam),
        scan_code & 0xff,
        &keyboard_state,
        &utf16,
        utf16.len,
        0,
        c.GetKeyboardLayout(0),
    );
    if (count == 0) return result;

    const units: usize = @intCast(@abs(@as(i64, count)));
    if (units > utf16.len) return error.UnexpectedUnicodeLength;
    if (units == 1 and utf16[0] < 0x20) return result;
    result.utf8_len = @intCast(try std.unicode.utf16LeToUtf8(
        &result.utf8,
        utf16[0..units],
    ));
    result.event.composing = count < 0;

    // These modifiers participated in producing the text. AltGr appears to
    // Win32 as right Alt plus a synthetic Ctrl press; consuming both prevents
    // an AltGr character from accidentally matching a Ctrl+Alt binding.
    result.event.consumed_mods.shift = mods.shift and
        singleCodepoint(utf16[0..units]) != result.event.unshifted_codepoint;
    if (mods.alt and mods.sides.alt == .right and mods.ctrl) {
        result.event.consumed_mods.alt = true;
        result.event.consumed_mods.ctrl = true;
    }

    return result;
}

pub fn scanCode(lparam: c.LPARAM) u32 {
    const bits: usize = @bitCast(lparam);
    const base: u32 = @truncate(bits >> 16);
    return (base & 0xff) | (if ((bits & (@as(usize, 1) << 24)) != 0)
        @as(u32, 0xe000)
    else
        0);
}

/// Hardware key messages carry the scan code in `lParam`, but accessibility
/// tools and input synthesizers are allowed to omit it. Recover the extended
/// scan code from the virtual key so those events retain physical-key
/// semantics too.
pub fn messageScanCode(vkey: c.UINT, lparam: c.LPARAM) u32 {
    const encoded = scanCode(lparam);
    if ((encoded & 0xff) != 0) return encoded;
    return c.MapVirtualKeyW(vkey, c.MAPVK_VK_TO_VSC_EX);
}

/// Windows represents AltGr as a synthetic left-Control event immediately
/// followed by an extended right-Alt event with the same message timestamp.
/// Suppress that fake Control press so it cannot trigger a Ctrl binding before
/// the AltGr character arrives.
pub fn isSyntheticAltGrControlPress(
    hwnd: c.HWND,
    message: c.UINT,
    wparam: c.WPARAM,
    lparam: c.LPARAM,
) bool {
    if ((message != c.WM_KEYDOWN and message != c.WM_SYSKEYDOWN) or
        wparam != c.VK_CONTROL or keyWasDown(lparam) or
        keyFromScanCode(messageScanCode(@intCast(wparam), lparam)) != .control_left)
    {
        return false;
    }

    var next: c.MSG = std.mem.zeroes(c.MSG);
    if (c.PeekMessageW(
        &next,
        hwnd,
        c.WM_KEYFIRST,
        c.WM_KEYLAST,
        c.PM_NOREMOVE,
    ) == 0) return false;

    return isAltGrPair(
        @bitCast(c.GetMessageTime()),
        next,
    );
}

fn isAltGrPair(control_time: c.DWORD, next: c.MSG) bool {
    return next.time == control_time and
        (next.message == c.WM_KEYDOWN or next.message == c.WM_SYSKEYDOWN) and
        (next.wParam == c.VK_MENU or next.wParam == c.VK_RMENU) and
        keyFromScanCode(messageScanCode(@intCast(next.wParam), next.lParam)) == .alt_right;
}

pub fn isSyntheticAltGrControlRelease(
    alt_up_time: ?c.DWORD,
    control_up_time: c.DWORD,
) bool {
    return alt_up_time != null and alt_up_time.? == control_up_time;
}

/// ToUnicodeEx stores a pending dead key in thread-local keyboard-layout
/// state. Drain it when the surface loses focus so it cannot compose with an
/// unrelated key after focus returns.
pub fn clearDeadKeyState() void {
    var keyboard_state = std.mem.zeroes([256]c.BYTE);
    var utf16: [8]u16 = undefined;
    const layout = c.GetKeyboardLayout(0);
    const space_scan = c.MapVirtualKeyExW(
        c.VK_SPACE,
        c.MAPVK_VK_TO_VSC,
        layout,
    );

    for (0..4) |_| {
        const count = c.ToUnicodeEx(
            c.VK_SPACE,
            space_scan,
            &keyboard_state,
            &utf16,
            utf16.len,
            0,
            layout,
        );
        if (count >= 0) return;
    }
}

fn singleCodepoint(units: []const u16) ?u21 {
    return switch (units.len) {
        1 => if (std.unicode.utf16IsHighSurrogate(units[0]) or
            std.unicode.utf16IsLowSurrogate(units[0]))
            null
        else
            @intCast(units[0]),
        2 => pair: {
            if (!std.unicode.utf16IsHighSurrogate(units[0]) or
                !std.unicode.utf16IsLowSurrogate(units[1])) break :pair null;
            const value = [2]u16{ units[0], units[1] };
            break :pair std.unicode.utf16DecodeSurrogatePair(&value) catch null;
        },
        else => null,
    };
}

pub fn keyFromScanCode(scan_code: u32) input.Key {
    for (input.keycodes.entries) |entry| {
        if (entry.native == scan_code) return entry.key;
    }
    return .unidentified;
}

fn keyWasDown(lparam: c.LPARAM) bool {
    const bits: usize = @bitCast(lparam);
    return (bits & (@as(usize, 1) << 30)) != 0;
}

fn pressed(vkey: c_int) bool {
    return (c.GetKeyState(vkey) & @as(c.SHORT, @bitCast(@as(u16, 0x8000)))) != 0;
}

fn toggled(vkey: c_int) bool {
    return (c.GetKeyState(vkey) & 1) != 0;
}

fn modifiers(physical_key: input.Key, action: input.Action) input.Mods {
    var result: input.Mods = .{
        .shift = pressed(c.VK_SHIFT),
        .ctrl = pressed(c.VK_CONTROL),
        .alt = pressed(c.VK_MENU),
        .super = pressed(c.VK_LWIN) or pressed(c.VK_RWIN),
        .caps_lock = toggled(c.VK_CAPITAL),
        .num_lock = toggled(c.VK_NUMLOCK),
        .sides = .{
            .shift = if (pressed(c.VK_RSHIFT)) .right else .left,
            .ctrl = if (pressed(c.VK_RCONTROL)) .right else .left,
            .alt = if (pressed(c.VK_RMENU)) .right else .left,
            .super = if (pressed(c.VK_RWIN)) .right else .left,
        },
    };

    const down = action != .release;
    switch (physical_key) {
        .shift_left => {
            const other_down = pressed(c.VK_RSHIFT);
            result.shift = down or other_down;
            result.sides.shift = if (down or !other_down) .left else .right;
        },
        .shift_right => {
            const other_down = pressed(c.VK_LSHIFT);
            result.shift = down or other_down;
            result.sides.shift = if (down) .right else .left;
        },
        .control_left => {
            const other_down = pressed(c.VK_RCONTROL);
            result.ctrl = down or other_down;
            result.sides.ctrl = if (down or !other_down) .left else .right;
        },
        .control_right => {
            const other_down = pressed(c.VK_LCONTROL);
            result.ctrl = down or other_down;
            result.sides.ctrl = if (down) .right else .left;
        },
        .alt_left => {
            const other_down = pressed(c.VK_RMENU);
            result.alt = down or other_down;
            result.sides.alt = if (down or !other_down) .left else .right;
        },
        .alt_right => {
            const other_down = pressed(c.VK_LMENU);
            result.alt = down or other_down;
            result.sides.alt = if (down) .right else .left;
        },
        .meta_left => {
            const other_down = pressed(c.VK_RWIN);
            result.super = down or other_down;
            result.sides.super = if (down or !other_down) .left else .right;
        },
        .meta_right => {
            const other_down = pressed(c.VK_LWIN);
            result.super = down or other_down;
            result.sides.super = if (down) .right else .left;
        },
        else => {},
    }
    return result;
}

pub fn currentModifiers() input.Mods {
    return modifiers(.unidentified, .press);
}

fn unshiftedCodepoint(vkey: c.UINT) u21 {
    var value = c.MapVirtualKeyW(vkey, c.MAPVK_VK_TO_CHAR);
    value &= 0x7fff_ffff;
    if (value >= 'A' and value <= 'Z') value += 'a' - 'A';
    return std.math.cast(u21, value) orelse 0;
}

test "extended scan-code extraction" {
    const testing = std.testing;
    try testing.expectEqual(@as(u32, 0x001e), scanCode(@bitCast(@as(usize, 0x001e0000))));
    try testing.expectEqual(@as(u32, 0xe01d), scanCode(@bitCast(@as(usize, 0x011d0000))));
    try testing.expectEqual(input.Key.key_a, keyFromScanCode(0x001e));
    try testing.expectEqual(input.Key.enter, keyFromScanCode(0x001c));
    try testing.expectEqual(input.Key.control_right, keyFromScanCode(0xe01d));
}

test "committed UTF-16 surrogate decoding" {
    const testing = std.testing;
    var decoder: Utf16Decoder = .{};
    var output: [4]u8 = undefined;

    try testing.expect(try decoder.push(0xd83d, &output) == null);
    const emoji = (try decoder.push(0xde80, &output)).?;
    try testing.expectEqualStrings("🚀", emoji);

    try testing.expectError(error.UnpairedLowSurrogate, decoder.push(0xdc00, &output));
    try testing.expect(try decoder.push(0xd800, &output) == null);
    try testing.expectError(error.ExpectedSecondSurrogateHalf, decoder.push('A', &output));
    const ascii = (try decoder.push('A', &output)).?;
    try testing.expectEqualStrings("A", ascii);
}

test "synthetic AltGr pair classification" {
    var next: c.MSG = std.mem.zeroes(c.MSG);
    next.message = c.WM_SYSKEYDOWN;
    next.wParam = c.VK_MENU;
    next.lParam = @bitCast(@as(usize, 0x0138_0000));
    next.time = 42;

    try std.testing.expect(isAltGrPair(42, next));
    try std.testing.expect(!isAltGrPair(41, next));
    next.lParam = @bitCast(@as(usize, 0x0038_0000));
    try std.testing.expect(!isAltGrPair(42, next));

    try std.testing.expect(isSyntheticAltGrControlRelease(42, 42));
    try std.testing.expect(!isSyntheticAltGrControlRelease(42, 43));
    try std.testing.expect(!isSyntheticAltGrControlRelease(null, 42));
}

test "consumed Shift requires a changed codepoint" {
    try std.testing.expectEqual(@as(?u21, ' '), singleCodepoint(&.{' '}));
    try std.testing.expectEqual(@as(?u21, 'A'), singleCodepoint(&.{'A'}));
    try std.testing.expectEqual(
        @as(?u21, 0x1f680),
        singleCodepoint(&.{ 0xd83d, 0xde80 }),
    );
    try std.testing.expect(singleCodepoint(&.{ 0xd83d, 'A' }) == null);
}
