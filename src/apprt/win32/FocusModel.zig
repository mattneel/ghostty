//! Pure logical-focus authority for one native Window.

const FocusModel = @This();

const std = @import("std");

/// The transition order is always blur followed by focus. Identities are
/// stable integer Surface addresses; this model never owns object pointers.
pub const Transition = struct {
    blur: ?usize = null,
    focus: ?usize = null,

    pub fn empty(self: Transition) bool {
        return self.blur == null and self.focus == null;
    }
};

pub const OwnerState = struct {
    visible: bool,
    minimized: bool,
    foreground: bool,
    closing: bool = false,

    pub fn eligible(self: OwnerState) bool {
        return self.visible and !self.minimized and self.foreground and
            !self.closing;
    }
};

eligible: bool = false,
native_surface: ?usize = null,
logical_surface: ?usize = null,

/// Reconcile owner eligibility and the Surface containing actual native focus.
/// Supplying a native Surface while ineligible remembers no latent focus: a
/// later restore must prove the current native focus again.
pub fn reconcile(
    self: *FocusModel,
    eligible: bool,
    native_surface: ?usize,
) Transition {
    self.eligible = eligible;
    self.native_surface = if (eligible) native_surface else null;
    const desired = self.native_surface;
    if (desired == self.logical_surface) return .{};

    const result: Transition = .{
        .blur = self.logical_surface,
        .focus = desired,
    };
    self.logical_surface = desired;
    return result;
}

pub fn focused(self: *const FocusModel) ?usize {
    return self.logical_surface;
}

test "Win32 focus model internal moves are deduplicated" {
    var model: FocusModel = .{};
    try std.testing.expect((model.reconcile(true, 11)).empty() == false);
    try std.testing.expectEqual(@as(?usize, 11), model.focused());
    try std.testing.expect((model.reconcile(true, 11)).empty());
    try std.testing.expect((model.reconcile(true, 11)).empty());
}

test "Win32 focus model owner eligibility rejects every passive state" {
    try std.testing.expect((OwnerState{
        .visible = true,
        .minimized = false,
        .foreground = true,
    }).eligible());
    try std.testing.expect(!(OwnerState{
        .visible = false,
        .minimized = false,
        .foreground = true,
    }).eligible());
    try std.testing.expect(!(OwnerState{
        .visible = true,
        .minimized = true,
        .foreground = true,
    }).eligible());
    try std.testing.expect(!(OwnerState{
        .visible = true,
        .minimized = false,
        .foreground = false,
    }).eligible());
    try std.testing.expect(!(OwnerState{
        .visible = true,
        .minimized = false,
        .foreground = true,
        .closing = true,
    }).eligible());
}

test "Win32 focus model switches surfaces in blur then focus order" {
    var model: FocusModel = .{};
    _ = model.reconcile(true, 11);
    const transition = model.reconcile(true, 22);
    try std.testing.expectEqual(@as(?usize, 11), transition.blur);
    try std.testing.expectEqual(@as(?usize, 22), transition.focus);
    try std.testing.expectEqual(@as(?usize, 22), model.focused());
}

test "Win32 focus model popup and external focus retain no logical focus" {
    var model: FocusModel = .{};
    _ = model.reconcile(true, 11);
    const blur = model.reconcile(true, null);
    try std.testing.expectEqual(@as(?usize, 11), blur.blur);
    try std.testing.expectEqual(@as(?usize, null), blur.focus);
    try std.testing.expect((model.reconcile(true, null)).empty());
}

test "Win32 focus model owner loss blurs once and restore never guesses" {
    var model: FocusModel = .{};
    _ = model.reconcile(true, 11);
    const blur = model.reconcile(false, 11);
    try std.testing.expectEqual(@as(?usize, 11), blur.blur);
    try std.testing.expectEqual(@as(?usize, null), model.focused());
    try std.testing.expect((model.reconcile(false, 11)).empty());
    try std.testing.expect((model.reconcile(true, null)).empty());

    const restore = model.reconcile(true, 11);
    try std.testing.expectEqual(@as(?usize, 11), restore.focus);
}

test "Win32 focus model destruction clears the exact identity" {
    var model: FocusModel = .{};
    _ = model.reconcile(true, 44);
    const transition = model.reconcile(true, null);
    try std.testing.expectEqual(@as(?usize, 44), transition.blur);
    try std.testing.expectEqual(@as(?usize, null), model.focused());
}
