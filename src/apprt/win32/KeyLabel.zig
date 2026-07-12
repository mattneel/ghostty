//! Human-readable Windows labels for shared keybinding triggers.

const std = @import("std");
const input = @import("../../input.zig");

/// Format a trigger for native Windows UI. Returns false when the trigger has
/// no useful presentation (unidentified or catch-all).
pub fn format(
    writer: *std.Io.Writer,
    trigger: input.Binding.Trigger,
) std.Io.Writer.Error!bool {
    if (trigger.mods.super) try writer.writeAll("Win+");
    if (trigger.mods.ctrl) try writer.writeAll("Ctrl+");
    if (trigger.mods.alt) try writer.writeAll("Alt+");
    if (trigger.mods.shift) try writer.writeAll("Shift+");

    return switch (trigger.key) {
        .physical => |key| formatPhysical(writer, key),
        .unicode => |codepoint| formatUnicode(writer, codepoint),
        .catch_all => false,
    };
}

fn formatUnicode(
    writer: *std.Io.Writer,
    codepoint_: u21,
) std.Io.Writer.Error!bool {
    const codepoint = if (codepoint_ <= std.math.maxInt(u8) and
        std.ascii.isAlphabetic(@intCast(codepoint_)))
        @as(u21, std.ascii.toUpper(@intCast(codepoint_)))
    else
        codepoint_;

    var encoded: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(codepoint, &encoded) catch return false;
    try writer.writeAll(encoded[0..len]);
    return true;
}

fn formatPhysical(
    writer: *std.Io.Writer,
    key: input.Key,
) std.Io.Writer.Error!bool {
    const key_value = @intFromEnum(key);
    if (key_value >= @intFromEnum(input.Key.key_a) and
        key_value <= @intFromEnum(input.Key.key_z))
    {
        try writer.writeByte(@intCast('A' +
            key_value - @intFromEnum(input.Key.key_a)));
        return true;
    }
    if (key_value >= @intFromEnum(input.Key.digit_0) and
        key_value <= @intFromEnum(input.Key.digit_9))
    {
        try writer.writeByte(@intCast('0' +
            key_value - @intFromEnum(input.Key.digit_0)));
        return true;
    }
    if (key_value >= @intFromEnum(input.Key.numpad_0) and
        key_value <= @intFromEnum(input.Key.numpad_9))
    {
        try writer.print("Numpad {d}", .{
            key_value - @intFromEnum(input.Key.numpad_0),
        });
        return true;
    }
    if (key_value >= @intFromEnum(input.Key.f1) and
        key_value <= @intFromEnum(input.Key.f25))
    {
        try writer.print("F{d}", .{key_value - @intFromEnum(input.Key.f1) + 1});
        return true;
    }

    const label: ?[]const u8 = switch (key) {
        .unidentified => return false,
        .backquote => "`",
        .backslash => "\\",
        .bracket_left => "[",
        .bracket_right => "]",
        .comma => ",",
        .equal => "=",
        .minus => "-",
        .period => ".",
        .quote => "'",
        .semicolon => ";",
        .slash => "/",
        .space => "Space",
        .tab => "Tab",
        .enter => "Enter",
        .escape => "Escape",
        .backspace => "Backspace",
        .delete => "Delete",
        .insert => "Insert",
        .home => "Home",
        .end => "End",
        .page_up => "Page Up",
        .page_down => "Page Down",
        .arrow_up => "Up",
        .arrow_down => "Down",
        .arrow_left => "Left",
        .arrow_right => "Right",
        .caps_lock => "Caps Lock",
        .num_lock => "Num Lock",
        .context_menu => "Menu",
        .alt_left => "Left Alt",
        .alt_right => "Right Alt",
        .control_left => "Left Ctrl",
        .control_right => "Right Ctrl",
        .meta_left => "Left Win",
        .meta_right => "Right Win",
        .shift_left => "Left Shift",
        .shift_right => "Right Shift",
        .numpad_add => "Numpad +",
        .numpad_subtract => "Numpad -",
        .numpad_multiply => "Numpad *",
        .numpad_divide => "Numpad /",
        .numpad_decimal => "Numpad .",
        .numpad_enter => "Numpad Enter",
        .numpad_equal => "Numpad =",
        else => null,
    };
    if (label) |value| {
        try writer.writeAll(value);
        return true;
    }

    try formatEnumName(writer, @tagName(key));
    return true;
}

fn formatEnumName(writer: *std.Io.Writer, name: []const u8) !void {
    var start_word = true;
    for (name) |byte| {
        if (byte == '_') {
            try writer.writeByte(' ');
            start_word = true;
            continue;
        }
        try writer.writeByte(if (start_word)
            std.ascii.toUpper(byte)
        else
            byte);
        start_word = false;
    }
}

test "KeyLabel formats modifiers and physical keys" {
    const testing = std.testing;
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();

    try testing.expect(try format(&buffer.writer, .{
        .mods = .{ .super = true, .ctrl = true, .alt = true, .shift = true },
        .key = .{ .physical = .key_w },
    }));
    try testing.expectEqualStrings("Win+Ctrl+Alt+Shift+W", buffer.written());

    buffer.clearRetainingCapacity();
    try testing.expect(try format(&buffer.writer, .{
        .key = .{ .physical = .page_down },
    }));
    try testing.expectEqualStrings("Page Down", buffer.written());

    buffer.clearRetainingCapacity();
    try testing.expect(try format(&buffer.writer, .{
        .key = .{ .physical = .numpad_7 },
    }));
    try testing.expectEqualStrings("Numpad 7", buffer.written());
}

test "KeyLabel formats Unicode and rejects non-presentable keys" {
    const testing = std.testing;
    var buffer: std.Io.Writer.Allocating = .init(testing.allocator);
    defer buffer.deinit();

    try testing.expect(try format(&buffer.writer, .{
        .mods = .{ .ctrl = true },
        .key = .{ .unicode = 'é' },
    }));
    try testing.expectEqualStrings("Ctrl+é", buffer.written());

    buffer.clearRetainingCapacity();
    try testing.expect(!try format(&buffer.writer, .{ .key = .catch_all }));
    try testing.expectEqual(@as(usize, 0), buffer.written().len);

    try testing.expect(!try format(&buffer.writer, .{
        .key = .{ .physical = .unidentified },
    }));
}
