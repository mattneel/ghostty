//! Shared application-instance identity rules.
//!
//! Ghostty's application class is also its single-instance routing identity.
//! Keep this module independent of configuration and transport code so that
//! every application runtime and build-time consumer can use the same rules.

const std = @import("std");
const builtin = @import("builtin");
const build_config = @import("../build_config.zig");

/// The stable application ID before build-mode differentiation.
pub const base_application_id: [:0]const u8 = build_config.bundle_id;

/// The application ID used when no valid explicit class is selected.
///
/// Safety-enabled builds intentionally use a distinct identity so that a
/// development build can run alongside an optimized release build.
pub const application_id: [:0]const u8 = applicationIdForMode(builtin.mode);

/// Returns the default application ID for an optimization mode.
pub fn applicationIdForMode(comptime mode: std.builtin.OptimizeMode) [:0]const u8 {
    return switch (mode) {
        .Debug, .ReleaseSafe => base_application_id ++ "-debug",
        .ReleaseFast, .ReleaseSmall => base_application_id,
    };
}

pub const Error = error{InvalidApplicationId};

/// The result of selecting an optional configured application class.
///
/// `invalid_explicit` distinguishes a normal absent value from the invalid
/// value that a configuration caller should warn about before using the
/// fallback ID.
pub const Fallback = struct {
    id: [:0]const u8,
    invalid_explicit: bool,
};

/// Returns whether `id` follows the GApplication/D-Bus application-ID grammar.
///
/// Application IDs contain at least two nonempty period-separated elements,
/// are at most 255 bytes, and use only ASCII letters, digits, underscores, or
/// hyphens. A component may not begin with a digit.
pub fn isValid(id: []const u8) bool {
    if (id.len == 0 or id.len > 255) return false;

    var at_component_start = true;
    var has_period = false;

    for (id) |byte| {
        if (byte == '.') {
            if (at_component_start) return false;

            has_period = true;
            at_component_start = true;
            continue;
        }

        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-')
            return false;
        if (at_component_start and std.ascii.isDigit(byte)) return false;

        at_component_start = false;
    }

    return has_period and !at_component_start;
}

/// Selects an optional explicit ID, rejecting invalid explicit values.
///
/// This is the strict path for command-line IPC targets: invalid user input
/// must produce a diagnostic instead of silently routing to another instance.
pub fn resolve(explicit: ?[:0]const u8) Error![:0]const u8 {
    const id = explicit orelse return application_id;
    if (!isValid(id)) return error.InvalidApplicationId;
    return id;
}

/// Selects an optional explicit ID and falls back to `application_id`.
///
/// This is the configuration path. Callers can use `invalid_explicit` to emit
/// their platform-appropriate warning without coupling this module to logging.
pub fn resolveOrDefault(explicit: ?[:0]const u8) Fallback {
    const id = explicit orelse return .{
        .id = application_id,
        .invalid_explicit = false,
    };

    if (!isValid(id)) return .{
        .id = application_id,
        .invalid_explicit = true,
    };

    return .{
        .id = id,
        .invalid_explicit = false,
    };
}

test "IPC application identity build default" {
    try std.testing.expectEqualStrings(build_config.bundle_id, base_application_id);
    try std.testing.expectEqualStrings(
        build_config.bundle_id ++ "-debug",
        applicationIdForMode(.Debug),
    );
    try std.testing.expectEqualStrings(
        build_config.bundle_id ++ "-debug",
        applicationIdForMode(.ReleaseSafe),
    );
    try std.testing.expectEqualStrings(
        build_config.bundle_id,
        applicationIdForMode(.ReleaseFast),
    );
    try std.testing.expectEqualStrings(
        build_config.bundle_id,
        applicationIdForMode(.ReleaseSmall),
    );
    try std.testing.expectEqualStrings(
        applicationIdForMode(builtin.mode),
        application_id,
    );
}

test "IPC application identity GApplication grammar accepts valid IDs" {
    const valid = [_][]const u8{
        "a.b",
        "com.mitchellh.ghostty",
        "com.mitchellh.ghostty-debug",
        "org.gnome.SessionManager",
        "org._7_zip.Archiver",
        "A0._-",
        "_.-",
    };

    for (valid) |id| {
        errdefer std.log.err("expected valid application ID: {s}", .{id});
        try std.testing.expect(isValid(id));
    }
}

test "IPC application identity GApplication grammar rejects invalid IDs" {
    const invalid = [_][]const u8{
        "",
        "ghostty",
        ".ghostty",
        "ghostty.",
        "com..ghostty",
        "7zip.org",
        "org.7zip",
        "com/ghostty",
        "com:ghostty",
        "com ghostty",
        "com.ghostty!",
        "com.ghost\x00ty",
        "com.gh\xC3\xB6stty",
    };

    for (invalid) |id| {
        errdefer std.log.err("expected invalid application ID: {any}", .{id});
        try std.testing.expect(!isValid(id));
    }
}

test "IPC application identity GApplication grammar enforces byte limit" {
    var maximum: [255]u8 = undefined;
    @memset(&maximum, 'a');
    maximum[1] = '.';
    try std.testing.expect(isValid(&maximum));

    var oversized: [256]u8 = undefined;
    @memset(&oversized, 'a');
    oversized[1] = '.';
    try std.testing.expect(!isValid(&oversized));
}

test "IPC application identity strict resolution preserves explicit ID exactly" {
    const explicit: [:0]const u8 = "org.example.Custom";
    const selected = try resolve(explicit);

    try std.testing.expectEqualStrings(explicit, selected);
    try std.testing.expectEqual(@intFromPtr(explicit.ptr), @intFromPtr(selected.ptr));
    try std.testing.expectEqualStrings(application_id, try resolve(null));
    try std.testing.expectError(
        error.InvalidApplicationId,
        resolve("not-an-application-id"),
    );
}

test "IPC application identity fallback resolution reports invalid explicit ID" {
    const absent = resolveOrDefault(null);
    try std.testing.expectEqualStrings(application_id, absent.id);
    try std.testing.expect(!absent.invalid_explicit);

    const explicit: [:0]const u8 = "org.example.Custom";
    const valid = resolveOrDefault(explicit);
    try std.testing.expectEqualStrings(explicit, valid.id);
    try std.testing.expectEqual(@intFromPtr(explicit.ptr), @intFromPtr(valid.id.ptr));
    try std.testing.expect(!valid.invalid_explicit);

    const invalid = resolveOrDefault("not-an-application-id");
    try std.testing.expectEqualStrings(application_id, invalid.id);
    try std.testing.expect(invalid.invalid_explicit);
}
