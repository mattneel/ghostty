//! Pure validation policy for restoring focus after a modeless popup closes.

const std = @import("std");

pub const Target = enum {
    none,
    preferred_child,
    surface_default,
};

pub const State = struct {
    owner_eligible: bool,
    invoking_surface_live: bool,
    invoking_surface_selected: bool,
    preferred_child_live: bool,
    preferred_child_visible: bool,
    preferred_child_within_surface: bool,
};

pub fn choose(state: State) Target {
    if (!state.owner_eligible or
        !state.invoking_surface_live or
        !state.invoking_surface_selected) return .none;
    if (state.preferred_child_live and
        state.preferred_child_visible and
        state.preferred_child_within_surface) return .preferred_child;
    return .surface_default;
}

test "Win32 popup focus restore validates owner and exact surface" {
    const valid: State = .{
        .owner_eligible = true,
        .invoking_surface_live = true,
        .invoking_surface_selected = true,
        .preferred_child_live = true,
        .preferred_child_visible = true,
        .preferred_child_within_surface = true,
    };
    try std.testing.expectEqual(Target.preferred_child, choose(valid));

    inline for (.{ "owner_eligible", "invoking_surface_live", "invoking_surface_selected" }) |field| {
        var state = valid;
        @field(state, field) = false;
        try std.testing.expectEqual(Target.none, choose(state));
    }
}

test "Win32 popup focus restore rejects stale children without losing surface" {
    const valid: State = .{
        .owner_eligible = true,
        .invoking_surface_live = true,
        .invoking_surface_selected = true,
        .preferred_child_live = true,
        .preferred_child_visible = true,
        .preferred_child_within_surface = true,
    };
    inline for (.{
        "preferred_child_live",
        "preferred_child_visible",
        "preferred_child_within_surface",
    }) |field| {
        var state = valid;
        @field(state, field) = false;
        try std.testing.expectEqual(Target.surface_default, choose(state));
    }
}
