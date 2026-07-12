//! Pure split-tree to pixel-rectangle projection.
//!
//! This module deliberately has no Win32 or renderer dependency. The native
//! runtime consumes the projected leaf and divider rectangles after all
//! rounding has been resolved here.

const std = @import("std");

pub const Rect = struct {
    x: i32 = 0,
    y: i32 = 0,
    width: i32 = 0,
    height: i32 = 0,

    fn normalized(self: Rect) Rect {
        return .{
            .x = self.x,
            .y = self.y,
            .width = @max(0, self.width),
            .height = @max(0, self.height),
        };
    }
};

pub fn Leaf(comptime Tree: type) type {
    return struct {
        handle: Tree.Node.Handle,
        rect: Rect,
    };
}

pub fn Divider(comptime Tree: type) type {
    return struct {
        handle: Tree.Node.Handle,
        layout: Tree.Split.Layout,
        rect: Rect,
        bounds: Rect,
    };
}

pub fn Result(comptime Tree: type) type {
    return struct {
        leaves: []Leaf(Tree),
        dividers: []Divider(Tree),

        pub fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            alloc.free(self.leaves);
            alloc.free(self.dividers);
            self.* = undefined;
        }
    };
}

/// Project `tree` into `bounds`, reserving `divider_thickness` pixels between
/// siblings. A zoomed leaf is the only emitted leaf and occupies all bounds.
pub fn project(
    comptime Tree: type,
    alloc: std.mem.Allocator,
    tree: *const Tree,
    bounds_: Rect,
    divider_thickness_: i32,
) std.mem.Allocator.Error!Result(Tree) {
    var leaves: std.ArrayListUnmanaged(Leaf(Tree)) = .empty;
    errdefer leaves.deinit(alloc);
    var dividers: std.ArrayListUnmanaged(Divider(Tree)) = .empty;
    errdefer dividers.deinit(alloc);

    if (!tree.isEmpty()) {
        const bounds = bounds_.normalized();
        const divider_thickness = @max(0, divider_thickness_);

        if (tree.zoomed) |handle| {
            switch (tree.nodes[handle.idx()]) {
                .leaf => try leaves.append(alloc, .{
                    .handle = handle,
                    .rect = bounds,
                }),
                .split => unreachable,
            }
        } else {
            try projectNode(
                Tree,
                alloc,
                tree,
                .root,
                bounds,
                divider_thickness,
                &leaves,
                &dividers,
            );
        }
    }

    const owned_leaves = try leaves.toOwnedSlice(alloc);
    errdefer alloc.free(owned_leaves);
    const owned_dividers = try dividers.toOwnedSlice(alloc);
    return .{ .leaves = owned_leaves, .dividers = owned_dividers };
}

/// Reproject into an existing result whose tree structure and zoom state have
/// not changed. This is used by live divider drag so pointer motion performs
/// no allocation. Structural callers must use `project` instead.
pub fn reproject(
    comptime Tree: type,
    tree: *const Tree,
    bounds_: Rect,
    divider_thickness_: i32,
    result: *Result(Tree),
) void {
    var leaf_index: usize = 0;
    var divider_index: usize = 0;
    const bounds = bounds_.normalized();
    const divider_thickness = @max(0, divider_thickness_);

    if (!tree.isEmpty()) {
        if (tree.zoomed) |handle| {
            std.debug.assert(result.leaves.len == 1);
            std.debug.assert(result.dividers.len == 0);
            result.leaves[0] = .{ .handle = handle, .rect = bounds };
            leaf_index = 1;
        } else {
            projectNodeInPlace(
                Tree,
                tree,
                .root,
                bounds,
                divider_thickness,
                result,
                &leaf_index,
                &divider_index,
            );
        }
    }
    std.debug.assert(leaf_index == result.leaves.len);
    std.debug.assert(divider_index == result.dividers.len);
}

fn projectNode(
    comptime Tree: type,
    alloc: std.mem.Allocator,
    tree: *const Tree,
    handle: Tree.Node.Handle,
    bounds: Rect,
    divider_thickness: i32,
    leaves: *std.ArrayListUnmanaged(Leaf(Tree)),
    dividers: *std.ArrayListUnmanaged(Divider(Tree)),
) std.mem.Allocator.Error!void {
    switch (tree.nodes[handle.idx()]) {
        .leaf => try leaves.append(alloc, .{
            .handle = handle,
            .rect = bounds,
        }),
        .split => |split| {
            const rects = partition(split.layout, split.ratio, bounds, divider_thickness);

            try dividers.append(alloc, .{
                .handle = handle,
                .layout = split.layout,
                .rect = rects.divider,
                .bounds = bounds,
            });
            try projectNode(
                Tree,
                alloc,
                tree,
                split.left,
                rects.left,
                divider_thickness,
                leaves,
                dividers,
            );
            try projectNode(
                Tree,
                alloc,
                tree,
                split.right,
                rects.right,
                divider_thickness,
                leaves,
                dividers,
            );
        },
    }
}

fn projectNodeInPlace(
    comptime Tree: type,
    tree: *const Tree,
    handle: Tree.Node.Handle,
    bounds: Rect,
    divider_thickness: i32,
    result: *Result(Tree),
    leaf_index: *usize,
    divider_index: *usize,
) void {
    switch (tree.nodes[handle.idx()]) {
        .leaf => {
            std.debug.assert(leaf_index.* < result.leaves.len);
            result.leaves[leaf_index.*] = .{ .handle = handle, .rect = bounds };
            leaf_index.* += 1;
        },
        .split => |split| {
            const rects = partition(split.layout, split.ratio, bounds, divider_thickness);
            std.debug.assert(divider_index.* < result.dividers.len);
            result.dividers[divider_index.*] = .{
                .handle = handle,
                .layout = split.layout,
                .rect = rects.divider,
                .bounds = bounds,
            };
            divider_index.* += 1;
            projectNodeInPlace(
                Tree,
                tree,
                split.left,
                rects.left,
                divider_thickness,
                result,
                leaf_index,
                divider_index,
            );
            projectNodeInPlace(
                Tree,
                tree,
                split.right,
                rects.right,
                divider_thickness,
                result,
                leaf_index,
                divider_index,
            );
        },
    }
}

const Partition = struct {
    left: Rect,
    divider: Rect,
    right: Rect,
};

fn partition(
    layout: anytype,
    ratio_: f16,
    bounds: Rect,
    divider_thickness: i32,
) Partition {
    const axis_size = switch (layout) {
        .horizontal => bounds.width,
        .vertical => bounds.height,
    };
    const gap = @min(divider_thickness, axis_size);
    const available = axis_size - gap;
    const ratio = std.math.clamp(@as(f64, @floatCast(ratio_)), 0.0, 1.0);
    const left_size: i32 = @intFromFloat(@round(
        @as(f64, @floatFromInt(available)) * ratio,
    ));
    const right_size = available - left_size;

    const left: Rect = switch (layout) {
        .horizontal => .{
            .x = bounds.x,
            .y = bounds.y,
            .width = left_size,
            .height = bounds.height,
        },
        .vertical => .{
            .x = bounds.x,
            .y = bounds.y,
            .width = bounds.width,
            .height = left_size,
        },
    };
    const divider: Rect = switch (layout) {
        .horizontal => .{
            .x = bounds.x + left_size,
            .y = bounds.y,
            .width = gap,
            .height = bounds.height,
        },
        .vertical => .{
            .x = bounds.x,
            .y = bounds.y + left_size,
            .width = bounds.width,
            .height = gap,
        },
    };
    const right: Rect = switch (layout) {
        .horizontal => .{
            .x = divider.x + gap,
            .y = bounds.y,
            .width = right_size,
            .height = bounds.height,
        },
        .vertical => .{
            .x = bounds.x,
            .y = divider.y + gap,
            .width = bounds.width,
            .height = right_size,
        },
    };
    return .{ .left = left, .divider = divider, .right = right };
}

const datastruct = @import("../../datastruct/main.zig");

const TestView = struct {
    id: u8,

    pub fn ref(self: *TestView) *TestView {
        return self;
    }

    pub fn unref(_: *TestView) void {}

    pub fn eql(self: *const TestView, other: *const TestView) bool {
        return self == other;
    }
};

const TestTree = datastruct.SplitTree(TestView);

fn findLeaf(result: *const Result(TestTree), tree: *const TestTree, id: u8) Rect {
    for (result.leaves) |leaf| {
        if (tree.nodes[leaf.handle.idx()].leaf.id == id) return leaf.rect;
    }
    unreachable;
}

fn initThreeWayTree(
    alloc: std.mem.Allocator,
    views: *[3]TestView,
) !TestTree {
    var first = try TestTree.init(alloc, &views[0]);
    defer first.deinit();
    var second = try TestTree.init(alloc, &views[1]);
    defer second.deinit();
    var third = try TestTree.init(alloc, &views[2]);
    defer third.deinit();

    var side_by_side = try first.split(alloc, .root, .right, 0.5, &second);
    defer side_by_side.deinit();
    return side_by_side.split(alloc, .root, .down, 0.5, &third);
}

test "SplitLayout horizontal odd width has exact accounting" {
    const alloc = std.testing.allocator;
    var views = [_]TestView{ .{ .id = 1 }, .{ .id = 2 } };
    var left = try TestTree.init(alloc, &views[0]);
    defer left.deinit();
    var right = try TestTree.init(alloc, &views[1]);
    defer right.deinit();
    var tree = try left.split(alloc, .root, .right, 0.5, &right);
    defer tree.deinit();

    var result = try project(TestTree, alloc, &tree, .{
        .x = 10,
        .y = 20,
        .width = 10,
        .height = 7,
    }, 1);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 2), result.leaves.len);
    try std.testing.expectEqual(@as(usize, 1), result.dividers.len);
    try std.testing.expectEqual(Rect{
        .x = 10,
        .y = 20,
        .width = 5,
        .height = 7,
    }, findLeaf(&result, &tree, 1));
    try std.testing.expectEqual(Rect{
        .x = 16,
        .y = 20,
        .width = 4,
        .height = 7,
    }, findLeaf(&result, &tree, 2));
    try std.testing.expectEqual(Rect{
        .x = 15,
        .y = 20,
        .width = 1,
        .height = 7,
    }, result.dividers[0].rect);

    // Live divider updates reuse the exact result allocation.
    const leaves_ptr = result.leaves.ptr;
    const dividers_ptr = result.dividers.ptr;
    tree.resizeInPlace(.root, 0.25);
    reproject(TestTree, &tree, .{
        .x = 10,
        .y = 20,
        .width = 10,
        .height = 7,
    }, 1, &result);
    try std.testing.expectEqual(leaves_ptr, result.leaves.ptr);
    try std.testing.expectEqual(dividers_ptr, result.dividers.ptr);
    try std.testing.expectEqual(@as(i32, 2), findLeaf(&result, &tree, 1).width);
    try std.testing.expectEqual(@as(i32, 7), findLeaf(&result, &tree, 2).width);
}

test "SplitLayout vertical and nested projection stays contained" {
    const alloc = std.testing.allocator;
    var views = [_]TestView{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 } };
    var tree = try initThreeWayTree(alloc, &views);
    defer tree.deinit();

    const bounds: Rect = .{ .width = 13, .height = 9 };
    var result = try project(TestTree, alloc, &tree, bounds, 1);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 3), result.leaves.len);
    try std.testing.expectEqual(@as(usize, 2), result.dividers.len);
    try std.testing.expectEqual(Rect{
        .width = 6,
        .height = 4,
    }, findLeaf(&result, &tree, 1));
    try std.testing.expectEqual(Rect{
        .x = 7,
        .width = 6,
        .height = 4,
    }, findLeaf(&result, &tree, 2));
    try std.testing.expectEqual(Rect{
        .y = 5,
        .width = 13,
        .height = 4,
    }, findLeaf(&result, &tree, 3));

    for (result.leaves) |leaf| {
        try std.testing.expect(leaf.rect.x >= bounds.x);
        try std.testing.expect(leaf.rect.y >= bounds.y);
        try std.testing.expect(leaf.rect.x + leaf.rect.width <= bounds.x + bounds.width);
        try std.testing.expect(leaf.rect.y + leaf.rect.height <= bounds.y + bounds.height);
    }
}

test "SplitLayout ratios zero and one remain nonnegative" {
    const alloc = std.testing.allocator;
    var views = [_]TestView{ .{ .id = 1 }, .{ .id = 2 } };
    var first = try TestTree.init(alloc, &views[0]);
    defer first.deinit();
    var second = try TestTree.init(alloc, &views[1]);
    defer second.deinit();

    inline for (.{ @as(f16, 0), @as(f16, 1) }) |ratio| {
        var tree = try first.split(alloc, .root, .down, ratio, &second);
        defer tree.deinit();
        var result = try project(TestTree, alloc, &tree, .{
            .width = 3,
            .height = 2,
        }, 5);
        defer result.deinit(alloc);

        try std.testing.expectEqual(@as(i32, 0), result.leaves[0].rect.height);
        try std.testing.expectEqual(@as(i32, 0), result.leaves[1].rect.height);
        try std.testing.expectEqual(@as(i32, 2), result.dividers[0].rect.height);
    }
}

test "SplitLayout zoom emits only the target over full bounds" {
    const alloc = std.testing.allocator;
    var views = [_]TestView{ .{ .id = 1 }, .{ .id = 2 }, .{ .id = 3 } };
    var tree = try initThreeWayTree(alloc, &views);
    defer tree.deinit();

    var target = tree.iterator();
    while (target.next()) |entry| {
        if (entry.view.id == 2) {
            tree.zoom(entry.handle);
            break;
        }
    }

    const bounds: Rect = .{ .x = -4, .y = 7, .width = 101, .height = 51 };
    var result = try project(TestTree, alloc, &tree, bounds, 9);
    defer result.deinit(alloc);

    try std.testing.expectEqual(@as(usize, 1), result.leaves.len);
    try std.testing.expectEqual(@as(usize, 0), result.dividers.len);
    try std.testing.expectEqual(@as(u8, 2), tree.nodes[result.leaves[0].handle.idx()].leaf.id);
    try std.testing.expectEqual(bounds, result.leaves[0].rect);
}

test "SplitLayout empty and negative bounds normalize safely" {
    const alloc = std.testing.allocator;
    var empty: TestTree = .empty;
    defer empty.deinit();
    var empty_result = try project(TestTree, alloc, &empty, .{}, 1);
    defer empty_result.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), empty_result.leaves.len);
    try std.testing.expectEqual(@as(usize, 0), empty_result.dividers.len);

    var view: TestView = .{ .id = 1 };
    var tree = try TestTree.init(alloc, &view);
    defer tree.deinit();
    var result = try project(TestTree, alloc, &tree, .{
        .x = 9,
        .y = 11,
        .width = -1,
        .height = -2,
    }, -1);
    defer result.deinit(alloc);
    try std.testing.expectEqual(Rect{ .x = 9, .y = 11 }, result.leaves[0].rect);
}
