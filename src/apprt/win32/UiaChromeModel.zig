//! Pure immutable model for the Win32 UI Automation tab-page chrome.
//!
//! The model deliberately owns only copied UTF-16 strings, scalar identities,
//! HWND values represented as integers, and physical-pixel rectangles. It has
//! no COM, Window, Tab, Surface, split-tree, or renderer dependency. Providers
//! can therefore retain a snapshot across application mutations without
//! retaining live application objects.

const UiaChromeModel = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = Allocator.Error || error{
    InvalidSource,
    Overflow,
};

pub const Orientation = enum {
    horizontal,
    vertical,
};

pub const Rect = struct {
    x: f64 = 0,
    y: f64 = 0,
    width: f64 = 0,
    height: f64 = 0,

    pub fn isValid(self: Rect) bool {
        if (!std.math.isFinite(self.x) or
            !std.math.isFinite(self.y) or
            !std.math.isFinite(self.width) or
            !std.math.isFinite(self.height) or
            self.width < 0 or
            self.height < 0)
        {
            return false;
        }

        return std.math.isFinite(self.x + self.width) and
            std.math.isFinite(self.y + self.height);
    }

    pub fn contains(self: Rect, x: f64, y: f64) bool {
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) return false;
        if (self.width == 0 or self.height == 0) return false;
        return x >= self.x and y >= self.y and
            x < self.x + self.width and y < self.y + self.height;
    }

    pub fn eql(self: Rect, other: Rect) bool {
        return self.x == other.x and
            self.y == other.y and
            self.width == other.width and
            self.height == other.height;
    }
};

pub const Range = struct {
    start: u32 = 0,
    len: u32 = 0,

    pub fn end(self: Range) u32 {
        return self.start + self.len;
    }
};

pub const SourceRoot = struct {
    name: []const u16,
    automation_id: []const u16,
    hwnd: usize,
    bounds: Rect,
    offscreen: bool = false,
};

pub const SourcePane = struct {
    /// Process-monotonic identity. This also becomes the pane node identity.
    pane_id: u64,
    name: []const u16,
    automation_id: []const u16,
    host_hwnd: usize,
    bounds: Rect,
    offscreen: bool = false,
    enabled: bool = true,
    active: bool = false,
    focused: bool = false,
};

pub const SourceSplit = struct {
    /// IDs must remain stable for revisions within `structure_generation` and
    /// must not be reused by a later structure generation.
    group_id: u64,
    divider_id: u64,
    handle_index: u32,
    orientation: Orientation,
    left: u32,
    right: u32,
    group_name: []const u16,
    group_automation_id: []const u16,
    divider_name: []const u16,
    divider_automation_id: []const u16,
    bounds: Rect,
    divider_bounds: Rect,
    containing_bounds: Rect,
    divider_thickness: f64,
    offscreen: bool = false,
    enabled: bool = true,
};

pub const SourceNode = union(enum) {
    pane: SourcePane,
    split: SourceSplit,
};

/// Borrowed pointer-free source captured after native layout commits.
pub const Source = struct {
    provider_id: u64,
    revision: u64,
    structure_generation: u64,
    root: SourceRoot,
    nodes: []const SourceNode,
    root_node: ?u32,
    /// When non-null, only this pane belongs to the navigable graph. Other
    /// panes are retained as resolvable offscreen elements and all groups and
    /// dividers are omitted.
    zoomed_pane_id: ?u64 = null,
};

pub const Root = struct {
    name: []u16,
    automation_id: []u16,
    hwnd: usize,
    bounds: Rect,
    offscreen: bool,
    children: Range = .{},
};

pub const NodeKind = enum(u8) {
    split_group = 1,
    pane = 2,
    divider = 3,
};

pub const Parent = union(enum) {
    root,
    node: u32,
};

pub const Siblings = struct {
    previous: ?u32 = null,
    next: ?u32 = null,
};

pub const Target = union(NodeKind) {
    split_group: struct {
        generation: u64,
        handle_index: u32,
        orientation: Orientation,
    },
    pane: struct {
        pane_id: u64,
        host_hwnd: usize,
        active: bool,
        focused: bool,
        visual_number: u32,
    },
    divider: struct {
        generation: u64,
        handle_index: u32,
        orientation: Orientation,
        containing_bounds: Rect,
        thickness: f64,
    },
};

pub const Node = struct {
    id: u64,
    kind: NodeKind,
    parent: ?Parent,
    siblings: Siblings = .{},
    children: Range = .{},
    name: []u16,
    automation_id: []u16,
    bounds: Rect,
    offscreen: bool,
    enabled: bool,
    target: Target,
    depth: u32,

    pub fn isControl(self: Node) bool {
        _ = self;
        return true;
    }

    pub fn isContent(self: Node) bool {
        return self.kind != .divider;
    }
};

/// Stable lookup key retained by a provider child. Pane keys deliberately do
/// not include a structure generation. Group and divider keys do.
pub const NodeKey = struct {
    kind: NodeKind,
    id: u64,
    generation: ?u64,

    pub fn eql(self: NodeKey, other: NodeKey) bool {
        return self.kind == other.kind and
            self.id == other.id and
            self.generation == other.generation;
    }
};

pub const Element = union(enum) {
    root,
    node: u32,
};

pub const NavigationDirection = enum {
    parent,
    next_sibling,
    previous_sibling,
    first_child,
    last_child,
};

/// UIA runtime IDs are arrays of signed 32-bit integers. Splitting both u64
/// values preserves their full identity without depending on pointer width.
pub const RuntimeId = [6]i32;
pub const uia_append_runtime_id: i32 = 3;

alloc: Allocator,
provider_id: u64,
revision: u64,
structure_generation: u64,
root: Root,
nodes: []Node,
children: []u32,

pub const Shared = struct {
    ref_count: std.atomic.Value(usize) = .init(1),
    value: UiaChromeModel,

    pub fn create(alloc: Allocator, source: Source) Error!*Shared {
        const self = try alloc.create(Shared);
        errdefer alloc.destroy(self);
        self.* = .{ .value = try UiaChromeModel.init(alloc, source) };
        return self;
    }

    pub fn addRef(self: *Shared) void {
        _ = self.ref_count.fetchAdd(1, .monotonic);
    }

    pub fn release(self: *Shared) void {
        const previous = self.ref_count.fetchSub(1, .release);
        std.debug.assert(previous > 0);
        if (previous != 1) return;
        _ = self.ref_count.load(.acquire);
        const alloc = self.value.alloc;
        self.value.deinit();
        alloc.destroy(self);
    }
};

pub fn init(alloc: Allocator, source: Source) Error!UiaChromeModel {
    if (source.provider_id == 0 or source.structure_generation == 0 or
        source.root.hwnd == 0 or !source.root.bounds.isValid())
    {
        return error.InvalidSource;
    }
    if (source.root_node == null and
        (source.nodes.len != 0 or source.zoomed_pane_id != null))
    {
        return error.InvalidSource;
    }
    if (source.root_node != null and source.nodes.len == 0)
        return error.InvalidSource;
    _ = try index32(source.nodes.len);

    const root_name = try alloc.dupe(u16, source.root.name);
    errdefer alloc.free(root_name);
    const root_automation_id = try alloc.dupe(u16, source.root.automation_id);
    errdefer alloc.free(root_automation_id);

    const scratch = blk: {
        const visit = try alloc.alloc(Visit, source.nodes.len);
        errdefer alloc.free(visit);
        break :blk .{
            .visit = visit,
            .visual_numbers = try alloc.alloc(u32, source.nodes.len),
        };
    };
    var builder: Builder = .{
        .alloc = alloc,
        .source = source,
        .visit = scratch.visit,
        .visual_numbers = scratch.visual_numbers,
    };
    defer builder.deinit();
    @memset(builder.visit, .unseen);
    @memset(builder.visual_numbers, 0);

    if (source.root_node) |root_index| {
        try builder.validateNode(root_index);
        for (builder.visit) |state| {
            if (state != .done) return error.InvalidSource;
        }
        if (source.zoomed_pane_id) |zoomed| {
            if (builder.focused_pane_id) |focused| {
                if (focused != zoomed) return error.InvalidSource;
            }
            if (builder.active_pane_id) |active| {
                if (active != zoomed) return error.InvalidSource;
            }
        }

        if (source.zoomed_pane_id) |pane_id| {
            const children_start = try builder.reserveChildren(1);
            try builder.buildZoomPanes(
                root_index,
                pane_id,
                source.root.offscreen,
            );
            const visible = builder.findPaneIndex(pane_id) orelse
                return error.InvalidSource;
            builder.nodes.items[visible].parent = .root;
            builder.children.items[children_start] = visible;
            builder.root_children = .{
                .start = try index32(children_start),
                .len = 1,
            };
        } else {
            const children_start = try builder.reserveChildren(1);
            const child = try builder.buildNode(
                root_index,
                .root,
                1,
                source.root.offscreen,
            );
            builder.children.items[children_start] = child;
            builder.root_children = .{
                .start = try index32(children_start),
                .len = 1,
            };
        }
    }
    try builder.validateBuiltFocus();

    const nodes = try builder.nodes.toOwnedSlice(alloc);
    errdefer deinitNodes(alloc, nodes);
    const children = try builder.children.toOwnedSlice(alloc);

    return .{
        .alloc = alloc,
        .provider_id = source.provider_id,
        .revision = source.revision,
        .structure_generation = source.structure_generation,
        .root = .{
            .name = root_name,
            .automation_id = root_automation_id,
            .hwnd = source.root.hwnd,
            .bounds = source.root.bounds,
            .offscreen = source.root.offscreen,
            .children = builder.root_children,
        },
        .nodes = nodes,
        .children = children,
    };
}

pub fn deinit(self: *UiaChromeModel) void {
    self.alloc.free(self.root.name);
    self.alloc.free(self.root.automation_id);
    deinitNodes(self.alloc, self.nodes);
    self.alloc.free(self.children);
    self.* = undefined;
}

pub fn nodeKey(self: *const UiaChromeModel, index: u32) NodeKey {
    const node = self.nodes[index];
    return .{
        .kind = node.kind,
        .id = node.id,
        .generation = switch (node.kind) {
            .pane => null,
            .split_group, .divider => self.structure_generation,
        },
    };
}

pub fn resolve(self: *const UiaChromeModel, key: NodeKey) ?u32 {
    if (key.kind != .pane and key.generation != self.structure_generation)
        return null;
    if (key.kind == .pane and key.generation != null) return null;

    for (self.nodes, 0..) |node, i| {
        if (node.kind == key.kind and node.id == key.id)
            return @intCast(i);
    }
    return null;
}

pub fn navigate(
    self: *const UiaChromeModel,
    element: Element,
    direction: NavigationDirection,
) ?Element {
    return switch (element) {
        .root => switch (direction) {
            .first_child => self.childAt(self.root.children, 0),
            .last_child => if (self.root.children.len == 0)
                null
            else
                self.childAt(self.root.children, self.root.children.len - 1),
            .parent, .next_sibling, .previous_sibling => null,
        },
        .node => |index| blk: {
            if (index >= self.nodes.len) break :blk null;
            const node = self.nodes[index];
            break :blk switch (direction) {
                .parent => if (node.parent) |parent| switch (parent) {
                    .root => .root,
                    .node => |parent_index| .{ .node = parent_index },
                } else null,
                .next_sibling => if (node.siblings.next) |next|
                    .{ .node = next }
                else
                    null,
                .previous_sibling => if (node.siblings.previous) |previous|
                    .{ .node = previous }
                else
                    null,
                .first_child => self.childAt(node.children, 0),
                .last_child => if (node.children.len == 0)
                    null
                else
                    self.childAt(node.children, node.children.len - 1),
            };
        },
    };
}

pub fn elementFromPoint(
    self: *const UiaChromeModel,
    x: f64,
    y: f64,
) ?Element {
    if (self.root.offscreen or !self.root.bounds.contains(x, y)) return null;

    // A divider is a precise visible action target and wins over containing
    // groups at its boundary.
    var deepest_divider: ?u32 = null;
    for (self.nodes, 0..) |node, i| {
        if (node.parent != null and !node.offscreen and
            node.kind == .divider and node.bounds.contains(x, y))
        {
            if (deepest_divider == null or
                node.depth > self.nodes[deepest_divider.?].depth)
            {
                deepest_divider = @intCast(i);
            }
        }
    }
    if (deepest_divider) |index| return .{ .node = index };

    var deepest_pane: ?u32 = null;
    for (self.nodes, 0..) |node, i| {
        if (node.parent != null and !node.offscreen and
            node.kind == .pane and node.bounds.contains(x, y))
        {
            if (deepest_pane == null or
                node.depth > self.nodes[deepest_pane.?].depth)
            {
                deepest_pane = @intCast(i);
            }
        }
    }
    if (deepest_pane) |index| return .{ .node = index };

    var deepest: ?u32 = null;
    for (self.nodes, 0..) |node, i| {
        if (node.parent == null or node.offscreen or
            node.kind != .split_group or !node.bounds.contains(x, y))
        {
            continue;
        }
        if (deepest == null or node.depth > self.nodes[deepest.?].depth)
            deepest = @intCast(i);
    }
    if (deepest) |index| return .{ .node = index };
    return .root;
}

pub fn focusedPane(self: *const UiaChromeModel) ?u32 {
    for (self.nodes, 0..) |node, i| {
        if (node.kind != .pane or node.parent == null or node.offscreen)
            continue;
        if (node.target.pane.focused) return @intCast(i);
    }
    return null;
}

pub fn runtimeId(self: *const UiaChromeModel, index: u32) ?RuntimeId {
    if (index >= self.nodes.len) return null;
    const node = self.nodes[index];
    return .{
        uia_append_runtime_id,
        high32(self.provider_id),
        low32(self.provider_id),
        @intFromEnum(node.kind),
        high32(node.id),
        low32(node.id),
    };
}

fn childAt(self: *const UiaChromeModel, range: Range, offset: u32) ?Element {
    if (offset >= range.len) return null;
    const child_index = self.children[range.start + offset];
    return .{ .node = child_index };
}

pub const Property = enum {
    name,
    bounds,
    offscreen,
    focus,
};

pub const Subject = union(enum) {
    root,
    node: NodeKey,
};

pub const PropertyChange = struct {
    subject: Subject,
    property: Property,
};

pub const Diff = struct {
    alloc: Allocator,
    structure_changed: bool,
    properties: []PropertyChange,

    pub fn deinit(self: *Diff) void {
        self.alloc.free(self.properties);
        self.* = undefined;
    }
};

/// Selects only the signals that the caller has listeners for. An empty mask,
/// or a structure-only mask, performs no allocation.
pub const DiffMask = packed struct(u5) {
    structure: bool = false,
    name: bool = false,
    bounds: bool = false,
    offscreen: bool = false,
    focus: bool = false,

    pub const all: DiffMask = .{
        .structure = true,
        .name = true,
        .bounds = true,
        .offscreen = true,
        .focus = true,
    };

    fn wantsProperties(self: DiffMask) bool {
        return self.name or self.bounds or self.offscreen or self.focus;
    }
};

/// Compute post-publication signals from two complete immutable values. On
/// allocation failure no partial Diff escapes and both snapshots are untouched.
/// Property changes are grouped in deterministic signal order: name, bounds,
/// offscreen, then focus loss followed by focus gain. Within each property,
/// the root precedes retained nodes in the old snapshot's visual DFS order.
pub fn diff(
    alloc: Allocator,
    old: *const UiaChromeModel,
    new: *const UiaChromeModel,
    mask: DiffMask,
) Allocator.Error!Diff {
    var properties: std.ArrayList(PropertyChange) = .empty;
    defer properties.deinit(alloc);

    var new_index: std.AutoHashMapUnmanaged(NodeKey, u32) = .empty;
    defer new_index.deinit(alloc);
    if (mask.wantsProperties()) {
        try new_index.ensureTotalCapacity(alloc, @intCast(new.nodes.len));
        for (new.nodes, 0..) |_, index| {
            const result = new_index.getOrPutAssumeCapacity(
                new.nodeKey(@intCast(index)),
            );
            std.debug.assert(!result.found_existing);
            result.value_ptr.* = @intCast(index);
        }
    }

    if (mask.name) {
        if (!std.mem.eql(u16, old.root.name, new.root.name))
            try properties.append(alloc, .{ .subject = .root, .property = .name });
        for (old.nodes, 0..) |old_node, old_node_index| {
            if (old_node.kind == .divider) continue;
            const key = old.nodeKey(@intCast(old_node_index));
            const retained_index = new_index.get(key) orelse continue;
            if (!std.mem.eql(u16, old_node.name, new.nodes[retained_index].name))
                try properties.append(alloc, .{
                    .subject = .{ .node = key },
                    .property = .name,
                });
        }
    }

    if (mask.bounds) {
        if (!old.root.bounds.eql(new.root.bounds))
            try properties.append(alloc, .{ .subject = .root, .property = .bounds });
        for (old.nodes, 0..) |old_node, old_node_index| {
            const key = old.nodeKey(@intCast(old_node_index));
            const retained_index = new_index.get(key) orelse continue;
            if (!old_node.bounds.eql(new.nodes[retained_index].bounds))
                try properties.append(alloc, .{
                    .subject = .{ .node = key },
                    .property = .bounds,
                });
        }
    }

    if (mask.offscreen) {
        if (old.root.offscreen != new.root.offscreen)
            try properties.append(alloc, .{ .subject = .root, .property = .offscreen });
        for (old.nodes, 0..) |old_node, old_node_index| {
            const key = old.nodeKey(@intCast(old_node_index));
            const retained_index = new_index.get(key) orelse continue;
            if (old_node.offscreen != new.nodes[retained_index].offscreen)
                try properties.append(alloc, .{
                    .subject = .{ .node = key },
                    .property = .offscreen,
                });
        }
    }

    if (mask.focus) {
        // Losing focus is published before gaining focus so a client never
        // observes two retained panes as focused while consuming the batch.
        inline for (.{ true, false }) |old_focused| {
            for (old.nodes, 0..) |old_node, old_node_index| {
                if (old_node.kind != .pane or
                    old_node.target.pane.focused != old_focused)
                {
                    continue;
                }
                const key = old.nodeKey(@intCast(old_node_index));
                const retained_index = new_index.get(key) orelse continue;
                const new_focused = new.nodes[retained_index].target.pane.focused;
                if (new_focused == old_focused) continue;
                try properties.append(alloc, .{
                    .subject = .{ .node = key },
                    .property = .focus,
                });
            }
        }
    }

    return .{
        .alloc = alloc,
        .structure_changed = mask.structure and
            (old.provider_id != new.provider_id or
                old.root.hwnd != new.root.hwnd or
                !navigableGraphEql(old, new)),
        .properties = try properties.toOwnedSlice(alloc),
    };
}

fn navigableGraphEql(
    old: *const UiaChromeModel,
    new: *const UiaChromeModel,
) bool {
    return elementTreeEql(old, .root, new, .root);
}

fn elementTreeEql(
    old: *const UiaChromeModel,
    old_element: Element,
    new: *const UiaChromeModel,
    new_element: Element,
) bool {
    const old_children = elementChildren(old, old_element);
    const new_children = elementChildren(new, new_element);
    if (old_children.len != new_children.len) return false;

    for (0..old_children.len) |offset| {
        const old_index = old.children[old_children.start + @as(u32, @intCast(offset))];
        const new_index = new.children[new_children.start + @as(u32, @intCast(offset))];
        if (!old.nodeKey(old_index).eql(new.nodeKey(new_index))) return false;
        if (!elementTreeEql(
            old,
            .{ .node = old_index },
            new,
            .{ .node = new_index },
        )) return false;
    }
    return true;
}

fn elementChildren(model: *const UiaChromeModel, element: Element) Range {
    return switch (element) {
        .root => model.root.children,
        .node => |index| model.nodes[index].children,
    };
}

const Visit = enum { unseen, visiting, done };

const Builder = struct {
    alloc: Allocator,
    source: Source,
    visit: []Visit,
    visual_numbers: []u32,
    pane_count: u32 = 0,
    focused_pane_id: ?u64 = null,
    active_pane_id: ?u64 = null,
    ids: std.AutoHashMapUnmanaged(u64, void) = .{},
    split_handles: std.AutoHashMapUnmanaged(u32, void) = .{},
    nodes: std.ArrayList(Node) = .empty,
    children: std.ArrayList(u32) = .empty,
    root_children: Range = .{},

    fn deinit(self: *Builder) void {
        for (self.nodes.items) |*node| deinitNode(self.alloc, node);
        self.nodes.deinit(self.alloc);
        self.children.deinit(self.alloc);
        self.ids.deinit(self.alloc);
        self.split_handles.deinit(self.alloc);
        self.alloc.free(self.visit);
        self.alloc.free(self.visual_numbers);
    }

    fn validateNode(self: *Builder, source_index: u32) Error!void {
        if (source_index >= self.source.nodes.len) return error.InvalidSource;
        switch (self.visit[source_index]) {
            .unseen => self.visit[source_index] = .visiting,
            .visiting, .done => return error.InvalidSource,
        }

        switch (self.source.nodes[source_index]) {
            .pane => |pane| {
                if (pane.pane_id == 0 or pane.host_hwnd == 0 or
                    !pane.bounds.isValid()) return error.InvalidSource;
                try self.validateId(pane.pane_id);
                if (pane.focused and !pane.active) return error.InvalidSource;
                if (pane.focused) {
                    if (self.focused_pane_id != null) return error.InvalidSource;
                    self.focused_pane_id = pane.pane_id;
                }
                if (pane.active) {
                    if (self.active_pane_id != null) return error.InvalidSource;
                    self.active_pane_id = pane.pane_id;
                }
                self.pane_count = std.math.add(u32, self.pane_count, 1) catch
                    return error.Overflow;
                self.visual_numbers[source_index] = self.pane_count;
            },
            .split => |split| {
                if (split.group_id == 0 or split.divider_id == 0 or
                    !split.bounds.isValid() or
                    !split.divider_bounds.isValid() or
                    !split.containing_bounds.isValid() or
                    !std.math.isFinite(split.divider_thickness) or
                    split.divider_thickness < 0)
                {
                    return error.InvalidSource;
                }
                try self.validateId(split.group_id);
                try self.validateId(split.divider_id);
                const handle = try self.split_handles.getOrPut(
                    self.alloc,
                    split.handle_index,
                );
                if (handle.found_existing) return error.InvalidSource;
                try self.validateNode(split.left);
                try self.validateNode(split.right);
            },
        }
        self.visit[source_index] = .done;
    }

    fn validateId(self: *Builder, id: u64) Error!void {
        const result = try self.ids.getOrPut(self.alloc, id);
        if (result.found_existing) return error.InvalidSource;
    }

    fn validateBuiltFocus(self: *const Builder) Error!void {
        for (self.nodes.items) |node| {
            if (node.kind == .pane and node.target.pane.focused and
                (node.parent == null or node.offscreen))
            {
                return error.InvalidSource;
            }
        }
    }

    fn buildNode(
        self: *Builder,
        source_index: u32,
        parent: Parent,
        depth: u32,
        ancestor_offscreen: bool,
    ) Error!u32 {
        return switch (self.source.nodes[source_index]) {
            .pane => |pane| self.appendPane(
                source_index,
                pane,
                parent,
                depth,
                ancestor_offscreen or pane.offscreen,
            ),
            .split => |split| self.appendSplit(
                split,
                parent,
                depth,
                ancestor_offscreen,
            ),
        };
    }

    fn appendPane(
        self: *Builder,
        source_index: u32,
        pane: SourcePane,
        parent: ?Parent,
        depth: u32,
        offscreen: bool,
    ) Error!u32 {
        const strings = try self.copyStrings(pane.name, pane.automation_id);
        return self.appendNode(.{
            .id = pane.pane_id,
            .kind = .pane,
            .parent = parent,
            .name = strings.name,
            .automation_id = strings.automation_id,
            .bounds = pane.bounds,
            .offscreen = offscreen,
            .enabled = pane.enabled,
            .target = .{ .pane = .{
                .pane_id = pane.pane_id,
                .host_hwnd = pane.host_hwnd,
                .active = pane.active,
                .focused = pane.focused,
                .visual_number = self.visual_numbers[source_index],
            } },
            .depth = depth,
        });
    }

    fn appendSplit(
        self: *Builder,
        split: SourceSplit,
        parent: Parent,
        depth: u32,
        ancestor_offscreen: bool,
    ) Error!u32 {
        const child_depth = std.math.add(u32, depth, 1) catch
            return error.Overflow;
        const group_strings = try self.copyStrings(
            split.group_name,
            split.group_automation_id,
        );
        const offscreen = ancestor_offscreen or split.offscreen;
        const group_index = try self.appendNode(.{
            .id = split.group_id,
            .kind = .split_group,
            .parent = parent,
            .name = group_strings.name,
            .automation_id = group_strings.automation_id,
            .bounds = split.bounds,
            .offscreen = offscreen,
            .enabled = split.enabled,
            .target = .{ .split_group = .{
                .generation = self.source.structure_generation,
                .handle_index = split.handle_index,
                .orientation = split.orientation,
            } },
            .depth = depth,
        });

        const children_start = try self.reserveChildren(3);
        self.nodes.items[group_index].children = .{
            .start = try index32(children_start),
            .len = 3,
        };

        const left = try self.buildNode(
            split.left,
            .{ .node = group_index },
            child_depth,
            offscreen,
        );
        const divider_strings = try self.copyStrings(
            split.divider_name,
            split.divider_automation_id,
        );
        const divider = try self.appendNode(.{
            .id = split.divider_id,
            .kind = .divider,
            .parent = .{ .node = group_index },
            .name = divider_strings.name,
            .automation_id = divider_strings.automation_id,
            .bounds = split.divider_bounds,
            .offscreen = offscreen,
            .enabled = split.enabled,
            .target = .{ .divider = .{
                .generation = self.source.structure_generation,
                .handle_index = split.handle_index,
                .orientation = split.orientation,
                .containing_bounds = split.containing_bounds,
                .thickness = split.divider_thickness,
            } },
            .depth = child_depth,
        });
        const right = try self.buildNode(
            split.right,
            .{ .node = group_index },
            child_depth,
            offscreen,
        );

        self.children.items[children_start..][0..3].* = .{ left, divider, right };
        self.nodes.items[left].siblings.next = divider;
        self.nodes.items[divider].siblings = .{ .previous = left, .next = right };
        self.nodes.items[right].siblings.previous = divider;
        return group_index;
    }

    fn buildZoomPanes(
        self: *Builder,
        source_index: u32,
        pane_id: u64,
        ancestor_offscreen: bool,
    ) Error!void {
        switch (self.source.nodes[source_index]) {
            .pane => |pane| {
                const visible = pane.pane_id == pane_id;
                _ = try self.appendPane(
                    source_index,
                    pane,
                    null,
                    1,
                    ancestor_offscreen or pane.offscreen or !visible,
                );
            },
            .split => |split| {
                const offscreen = ancestor_offscreen or split.offscreen;
                try self.buildZoomPanes(split.left, pane_id, offscreen);
                try self.buildZoomPanes(split.right, pane_id, offscreen);
            },
        }
    }

    fn appendNode(self: *Builder, node: Node) Error!u32 {
        errdefer {
            self.alloc.free(node.name);
            self.alloc.free(node.automation_id);
        }
        const index = try index32(self.nodes.items.len);
        try self.nodes.append(self.alloc, node);
        return index;
    }

    const OwnedStrings = struct {
        name: []u16,
        automation_id: []u16,
    };

    fn copyStrings(
        self: *Builder,
        name: []const u16,
        automation_id: []const u16,
    ) Allocator.Error!OwnedStrings {
        const owned_name = try self.alloc.dupe(u16, name);
        errdefer self.alloc.free(owned_name);
        return .{
            .name = owned_name,
            .automation_id = try self.alloc.dupe(u16, automation_id),
        };
    }

    fn reserveChildren(self: *Builder, count: usize) Error!usize {
        const start = self.children.items.len;
        _ = try index32(std.math.add(usize, start, count) catch
            return error.Overflow);
        try self.children.appendNTimes(self.alloc, 0, count);
        return start;
    }

    fn findPaneIndex(self: *const Builder, pane_id: u64) ?u32 {
        for (self.nodes.items, 0..) |node, i| {
            if (node.kind == .pane and node.id == pane_id) return @intCast(i);
        }
        return null;
    }
};

fn deinitNodes(alloc: Allocator, nodes: []Node) void {
    for (nodes) |*node| deinitNode(alloc, node);
    alloc.free(nodes);
}

fn deinitNode(alloc: Allocator, node: *Node) void {
    alloc.free(node.name);
    alloc.free(node.automation_id);
}

fn index32(value: usize) Error!u32 {
    return std.math.cast(u32, value) orelse error.Overflow;
}

fn high32(value: u64) i32 {
    return @bitCast(@as(u32, @truncate(value >> 32)));
}

fn low32(value: u64) i32 {
    return @bitCast(@as(u32, @truncate(value)));
}

const testing = std.testing;

const test_root_name = std.unicode.utf8ToUtf16LeStringLiteral("Terminal tab");
const test_root_id = std.unicode.utf8ToUtf16LeStringLiteral("tab-page");
const test_pane_a_name = std.unicode.utf8ToUtf16LeStringLiteral("Terminal \u{1F642} A");
const test_pane_b_name = std.unicode.utf8ToUtf16LeStringLiteral("Terminal \u{03B2} B");
const test_pane_c_name = std.unicode.utf8ToUtf16LeStringLiteral("Terminal \u{6771} C");
const test_group_name = std.unicode.utf8ToUtf16LeStringLiteral("Split group");
const test_divider_name = std.unicode.utf8ToUtf16LeStringLiteral("Split divider");

fn testPane(
    id: u64,
    name: []const u16,
    bounds: Rect,
) SourceNode {
    return .{ .pane = .{
        .pane_id = id,
        .name = name,
        .automation_id = name,
        .host_hwnd = @intCast(1000 + id),
        .bounds = bounds,
    } };
}

fn testSplit(
    group_id: u64,
    divider_id: u64,
    handle_index: u32,
    orientation: Orientation,
    left: u32,
    right: u32,
    bounds: Rect,
    divider_bounds: Rect,
) SourceNode {
    return .{ .split = .{
        .group_id = group_id,
        .divider_id = divider_id,
        .handle_index = handle_index,
        .orientation = orientation,
        .left = left,
        .right = right,
        .group_name = test_group_name,
        .group_automation_id = test_group_name,
        .divider_name = test_divider_name,
        .divider_automation_id = test_divider_name,
        .bounds = bounds,
        .divider_bounds = divider_bounds,
        .containing_bounds = bounds,
        .divider_thickness = if (orientation == .horizontal)
            divider_bounds.width
        else
            divider_bounds.height,
    } };
}

fn nestedSource(
    nodes: []const SourceNode,
    generation: u64,
    zoomed: ?u64,
) Source {
    return .{
        .provider_id = 0xFEDCBA9876543210,
        .revision = 7,
        .structure_generation = generation,
        .root = .{
            .name = test_root_name,
            .automation_id = test_root_id,
            .hwnd = 99,
            .bounds = .{ .x = -200, .y = -100, .width = 300, .height = 200 },
        },
        .nodes = nodes,
        .root_node = 4,
        .zoomed_pane_id = zoomed,
    };
}

fn twoPaneSource(nodes: []const SourceNode, generation: u64) Source {
    return .{
        .provider_id = 0xFEDCBA9876543210,
        .revision = 7,
        .structure_generation = generation,
        .root = .{
            .name = test_root_name,
            .automation_id = test_root_id,
            .hwnd = 99,
            .bounds = .{ .x = -200, .y = -100, .width = 300, .height = 200 },
        },
        .nodes = nodes,
        .root_node = 2,
    };
}

fn testGroupId(generation: u64, handle_index: u32) u64 {
    return (generation << 32) | handle_index;
}

fn testDividerId(generation: u64, handle_index: u32) u64 {
    return (generation << 32) | 0x80000000 | handle_index;
}

fn adversarialNodes(generation: u64) [5]SourceNode {
    // Arena order is C, A, B, nested(A,B), root(nested,C). Visual order must
    // come from recursion rather than this backing-array order.
    return .{
        testPane(303, test_pane_c_name, .{ .x = -200, .y = 1, .width = 300, .height = 99 }),
        testPane(101, test_pane_a_name, .{ .x = -200, .y = -100, .width = 149, .height = 100 }),
        testPane(202, test_pane_b_name, .{ .x = -49, .y = -100, .width = 149, .height = 100 }),
        testSplit(testGroupId(generation, 3), testDividerId(generation, 3), 3, .horizontal, 1, 2, .{ .x = -200, .y = -100, .width = 300, .height = 100 }, .{ .x = -51, .y = -100, .width = 2, .height = 100 }),
        testSplit(testGroupId(generation, 4), testDividerId(generation, 4), 4, .vertical, 3, 0, .{ .x = -200, .y = -100, .width = 300, .height = 200 }, .{ .x = -200, .y = 0, .width = 300, .height = 1 }),
    };
}

fn twoPaneNodes(generation: u64) [3]SourceNode {
    return .{
        testPane(101, test_pane_a_name, .{ .x = -200, .y = -100, .width = 149, .height = 100 }),
        testPane(202, test_pane_b_name, .{ .x = -49, .y = -100, .width = 149, .height = 100 }),
        testSplit(testGroupId(generation, 3), testDividerId(generation, 3), 3, .horizontal, 0, 1, .{ .x = -200, .y = -100, .width = 300, .height = 100 }, .{ .x = -51, .y = -100, .width = 2, .height = 100 }),
    };
}

fn expectNode(element: ?Element) !u32 {
    const value = element orelse return error.TestExpectedEqual;
    return switch (value) {
        .root => error.TestExpectedEqual,
        .node => |index| index,
    };
}

fn testPropertyChange(
    kind: NodeKind,
    id: u64,
    generation: ?u64,
    property: Property,
) PropertyChange {
    return .{
        .subject = .{ .node = .{
            .kind = kind,
            .id = id,
            .generation = generation,
        } },
        .property = property,
    };
}

fn expectPropertyChanges(
    expected: []const PropertyChange,
    actual: []const PropertyChange,
) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |expected_change, actual_change|
        try testing.expectEqualDeep(expected_change, actual_change);
}

test "UIA chrome model nested visual order and navigation" {
    const source_nodes = adversarialNodes(11);
    var model = try UiaChromeModel.init(testing.allocator, nestedSource(&source_nodes, 11, null));
    defer model.deinit();

    try testing.expectEqual(@as(usize, 7), model.nodes.len);
    const root_group = try expectNode(model.navigate(.root, .first_child));
    try testing.expectEqual(NodeKind.split_group, model.nodes[root_group].kind);
    try testing.expectEqual(testGroupId(11, 4), model.nodes[root_group].id);
    try testing.expectEqual(
        Element{ .node = root_group },
        model.navigate(.root, .last_child).?,
    );
    try testing.expect(model.navigate(.root, .parent) == null);
    try testing.expect(model.navigate(.root, .next_sibling) == null);
    try testing.expect(model.navigate(.root, .previous_sibling) == null);
    try testing.expectEqual(Element.root, model.navigate(.{ .node = root_group }, .parent).?);
    try testing.expect(model.navigate(.{ .node = root_group }, .next_sibling) == null);
    try testing.expect(model.navigate(.{ .node = root_group }, .previous_sibling) == null);

    const nested_group = try expectNode(model.navigate(.{ .node = root_group }, .first_child));
    const root_divider = try expectNode(model.navigate(.{ .node = nested_group }, .next_sibling));
    const pane_c = try expectNode(model.navigate(.{ .node = root_divider }, .next_sibling));
    try testing.expectEqual(testDividerId(11, 4), model.nodes[root_divider].id);
    try testing.expectEqual(@as(u64, 303), model.nodes[pane_c].id);
    try testing.expectEqual(
        Element{ .node = pane_c },
        model.navigate(.{ .node = root_group }, .last_child).?,
    );
    try testing.expect(model.navigate(.{ .node = pane_c }, .next_sibling) == null);
    try testing.expectEqual(
        Element{ .node = root_divider },
        model.navigate(.{ .node = pane_c }, .previous_sibling).?,
    );
    try testing.expectEqual(
        Element{ .node = root_group },
        model.navigate(.{ .node = nested_group }, .parent).?,
    );

    const pane_a = try expectNode(model.navigate(.{ .node = nested_group }, .first_child));
    const nested_divider = try expectNode(model.navigate(.{ .node = pane_a }, .next_sibling));
    const pane_b = try expectNode(model.navigate(.{ .node = nested_divider }, .next_sibling));
    try testing.expect(model.navigate(.{ .node = pane_a }, .previous_sibling) == null);
    try testing.expect(model.navigate(.{ .node = pane_b }, .next_sibling) == null);
    try testing.expect(model.navigate(.{ .node = pane_a }, .first_child) == null);
    try testing.expect(model.navigate(.{ .node = pane_a }, .last_child) == null);
    try testing.expectEqual(
        Element{ .node = pane_b },
        model.navigate(.{ .node = nested_group }, .last_child).?,
    );
    try testing.expectEqual(@as(u32, 1), model.nodes[pane_a].target.pane.visual_number);
    try testing.expectEqual(@as(u32, 2), model.nodes[pane_b].target.pane.visual_number);
    try testing.expectEqual(@as(u32, 3), model.nodes[pane_c].target.pane.visual_number);
    try testing.expect(model.nodes[nested_group].isControl());
    try testing.expect(model.nodes[nested_group].isContent());
    try testing.expect(model.nodes[pane_a].isContent());
    try testing.expect(!model.nodes[nested_divider].isContent());
}

test "UIA chrome model point hit prefers divider then pane and deepest group" {
    const source_nodes = adversarialNodes(11);
    var model = try UiaChromeModel.init(testing.allocator, nestedSource(&source_nodes, 11, null));
    defer model.deinit();

    const divider = try expectNode(model.elementFromPoint(-50, -25));
    try testing.expectEqual(NodeKind.divider, model.nodes[divider].kind);
    try testing.expectEqual(testDividerId(11, 3), model.nodes[divider].id);
    var overlap_nodes = adversarialNodes(11);
    overlap_nodes[3].split.divider_bounds.height = 101;
    var overlap_model = try UiaChromeModel.init(
        testing.allocator,
        nestedSource(&overlap_nodes, 11, null),
    );
    defer overlap_model.deinit();
    const overlapping_divider = try expectNode(overlap_model.elementFromPoint(-50, 0));
    try testing.expectEqual(
        testDividerId(11, 3),
        overlap_model.nodes[overlapping_divider].id,
    );

    const pane_b = try expectNode(model.elementFromPoint(0, -25));
    try testing.expectEqual(@as(u64, 202), model.nodes[pane_b].id);

    // Build a second immutable value with a zero pane rectangle. A point in
    // that gap resolves to the deepest containing group.
    var gap_nodes = adversarialNodes(11);
    gap_nodes[2].pane.bounds = .{};
    var gap_model = try UiaChromeModel.init(testing.allocator, nestedSource(&gap_nodes, 11, null));
    defer gap_model.deinit();
    const group = try expectNode(gap_model.elementFromPoint(0, -25));
    try testing.expectEqual(testGroupId(11, 3), gap_model.nodes[group].id);

    try testing.expect(model.elementFromPoint(100, 0) == null);
    try testing.expect(model.elementFromPoint(std.math.nan(f64), 0) == null);
}

test "UIA chrome model zoom retains panes offscreen and rejects old dividers" {
    const normal_nodes = adversarialNodes(20);
    var normal = try UiaChromeModel.init(testing.allocator, nestedSource(&normal_nodes, 20, null));
    defer normal.deinit();
    const zoomed_nodes = adversarialNodes(21);
    var zoomed = try UiaChromeModel.init(testing.allocator, nestedSource(&zoomed_nodes, 21, 202));
    defer zoomed.deinit();

    try testing.expectEqual(@as(usize, 3), zoomed.nodes.len);
    const visible = try expectNode(zoomed.navigate(.root, .first_child));
    try testing.expectEqual(@as(u64, 202), zoomed.nodes[visible].id);
    try testing.expect(!zoomed.nodes[visible].offscreen);
    try testing.expect(zoomed.navigate(.{ .node = visible }, .next_sibling) == null);

    const hidden_key = NodeKey{ .kind = .pane, .id = 101, .generation = null };
    const hidden = zoomed.resolve(hidden_key).?;
    try testing.expect(zoomed.nodes[hidden].offscreen);
    try testing.expect(zoomed.nodes[hidden].parent == null);
    try testing.expectEqual(@as(u32, 1), zoomed.nodes[hidden].target.pane.visual_number);

    const normal_pane = normal.resolve(.{
        .kind = .pane,
        .id = 202,
        .generation = null,
    }).?;
    const pane_key = normal.nodeKey(normal_pane);
    const zoomed_pane = zoomed.resolve(pane_key).?;
    try testing.expectEqual(normal.runtimeId(normal_pane).?, zoomed.runtimeId(zoomed_pane).?);

    const divider_index = normal.resolve(.{
        .kind = .divider,
        .id = testDividerId(20, 3),
        .generation = 20,
    }).?;
    const old_divider = normal.nodeKey(divider_index);
    try testing.expect(zoomed.resolve(old_divider) == null);

    const restored_nodes = adversarialNodes(22);
    var restored = try UiaChromeModel.init(testing.allocator, nestedSource(&restored_nodes, 22, null));
    defer restored.deinit();
    const restored_pane = restored.resolve(pane_key).?;
    try testing.expectEqual(normal.runtimeId(normal_pane).?, restored.runtimeId(restored_pane).?);
    try testing.expect(restored.resolve(old_divider) == null);
    const restored_divider = restored.resolve(.{
        .kind = .divider,
        .id = testDividerId(22, 3),
        .generation = 22,
    }).?;
    try testing.expect(!std.meta.eql(
        normal.runtimeId(divider_index).?,
        restored.runtimeId(restored_divider).?,
    ));
}

test "UIA chrome model propagates ancestor offscreen state" {
    var source_nodes = adversarialNodes(23);
    source_nodes[3].split.offscreen = true;
    var model = try UiaChromeModel.init(testing.allocator, nestedSource(&source_nodes, 23, null));
    defer model.deinit();

    inline for (.{ @as(u64, 101), @as(u64, 202) }) |pane_id| {
        const index = model.resolve(.{
            .kind = .pane,
            .id = pane_id,
            .generation = null,
        }).?;
        try testing.expect(model.nodes[index].offscreen);
    }
    const pane_c = model.resolve(.{ .kind = .pane, .id = 303, .generation = null }).?;
    try testing.expect(!model.nodes[pane_c].offscreen);

    var zoom_nodes = adversarialNodes(24);
    zoom_nodes[3].split.offscreen = true;
    var zoomed = try UiaChromeModel.init(testing.allocator, nestedSource(&zoom_nodes, 24, 101));
    defer zoomed.deinit();
    const visible = try expectNode(zoomed.navigate(.root, .first_child));
    try testing.expect(zoomed.nodes[visible].offscreen);
}

test "UIA chrome model focus runtime IDs Unicode and negative zero geometry" {
    var source_nodes = adversarialNodes(11);
    source_nodes[2].pane.focused = true;
    source_nodes[2].pane.active = true;
    source_nodes[0].pane.bounds = .{};
    var model = try UiaChromeModel.init(testing.allocator, nestedSource(&source_nodes, 11, null));
    defer model.deinit();

    const focused = model.focusedPane().?;
    try testing.expectEqual(@as(u64, 202), model.nodes[focused].id);
    try testing.expectEqualSlices(u16, test_pane_b_name, model.nodes[focused].name);
    try testing.expect(model.nodes[focused].name.ptr != test_pane_b_name.ptr);

    const id = model.runtimeId(focused).?;
    try testing.expectEqual(uia_append_runtime_id, id[0]);
    try testing.expectEqual(@as(i32, @bitCast(@as(u32, 0xFEDCBA98))), id[1]);
    try testing.expectEqual(@as(i32, @bitCast(@as(u32, 0x76543210))), id[2]);
    try testing.expectEqual(@as(i32, @intFromEnum(NodeKind.pane)), id[3]);
    try testing.expectEqual(@as(i32, 202), id[5]);

    const pane_c_index = model.resolve(.{ .kind = .pane, .id = 303, .generation = null }).?;
    try testing.expect(model.nodes[pane_c_index].bounds.eql(.{}));
    try testing.expect(!model.nodes[pane_c_index].bounds.contains(0, 0));
}

test "UIA chrome model diff emits mapped retained properties in deterministic order" {
    const generation = 30;
    const changed_root_name = std.unicode.utf8ToUtf16LeStringLiteral("Changed tab");
    const changed_group_name = std.unicode.utf8ToUtf16LeStringLiteral("Changed group");
    const changed_pane_name = std.unicode.utf8ToUtf16LeStringLiteral("Changed pane");
    const ignored_id = std.unicode.utf8ToUtf16LeStringLiteral("changed-id");
    const ignored_divider_name = std.unicode.utf8ToUtf16LeStringLiteral("Changed divider");

    var old_nodes = adversarialNodes(30);
    var new_nodes = adversarialNodes(30);
    old_nodes[1].pane.active = true;
    old_nodes[1].pane.focused = true;
    new_nodes[2].pane.active = true;
    new_nodes[2].pane.focused = true;
    new_nodes[4].split.group_name = changed_group_name;
    new_nodes[4].split.bounds.y += 3;
    new_nodes[1].pane.name = changed_pane_name;
    new_nodes[1].pane.automation_id = ignored_id;
    new_nodes[1].pane.enabled = false;
    new_nodes[3].split.divider_name = ignored_divider_name;
    new_nodes[3].split.divider_automation_id = ignored_id;
    new_nodes[3].split.divider_bounds.x += 1;
    new_nodes[2].pane.bounds.x += 2;
    new_nodes[0].pane.offscreen = true;

    const old_source = nestedSource(&old_nodes, generation, null);
    var new_source = nestedSource(&new_nodes, generation, null);
    new_source.root.name = changed_root_name;
    new_source.root.automation_id = ignored_id;
    new_source.root.bounds.x += 1;

    var old = try UiaChromeModel.init(testing.allocator, old_source);
    defer old.deinit();
    var new = try UiaChromeModel.init(testing.allocator, new_source);
    defer new.deinit();
    var changes = try diff(testing.allocator, &old, &new, .all);
    defer changes.deinit();

    try testing.expect(!changes.structure_changed);
    const expected = [_]PropertyChange{
        .{ .subject = .root, .property = .name },
        testPropertyChange(.split_group, testGroupId(generation, 4), generation, .name),
        testPropertyChange(.pane, 101, null, .name),
        .{ .subject = .root, .property = .bounds },
        testPropertyChange(.split_group, testGroupId(generation, 4), generation, .bounds),
        testPropertyChange(.divider, testDividerId(generation, 3), generation, .bounds),
        testPropertyChange(.pane, 202, null, .bounds),
        testPropertyChange(.pane, 303, null, .offscreen),
        testPropertyChange(.pane, 101, null, .focus),
        testPropertyChange(.pane, 202, null, .focus),
    };
    try expectPropertyChanges(&expected, changes.properties);
}

test "UIA chrome model diff mask allocates and reports only requested signals" {
    const generation = 34;
    const changed_root_name = std.unicode.utf8ToUtf16LeStringLiteral("Changed tab");
    const changed_pane_name = std.unicode.utf8ToUtf16LeStringLiteral("Changed pane");
    var old_nodes = adversarialNodes(generation);
    var new_nodes = adversarialNodes(generation);
    old_nodes[1].pane.active = true;
    old_nodes[1].pane.focused = true;
    new_nodes[2].pane.active = true;
    new_nodes[2].pane.focused = true;
    new_nodes[1].pane.name = changed_pane_name;
    const old_source = nestedSource(&old_nodes, generation, null);
    var new_source = nestedSource(&new_nodes, generation, null);
    new_source.provider_id += 1;
    new_source.root.name = changed_root_name;

    var old = try UiaChromeModel.init(testing.allocator, old_source);
    defer old.deinit();
    var new = try UiaChromeModel.init(testing.allocator, new_source);
    defer new.deinit();

    var no_alloc = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    var none = try diff(no_alloc.allocator(), &old, &new, .{});
    defer none.deinit();
    try testing.expect(!none.structure_changed);
    try expectPropertyChanges(&.{}, none.properties);

    var structure_no_alloc = testing.FailingAllocator.init(
        testing.allocator,
        .{ .fail_index = 0 },
    );
    var structure = try diff(
        structure_no_alloc.allocator(),
        &old,
        &new,
        .{ .structure = true },
    );
    defer structure.deinit();
    try testing.expect(structure.structure_changed);
    try expectPropertyChanges(&.{}, structure.properties);

    var names = try diff(testing.allocator, &old, &new, .{ .name = true });
    defer names.deinit();
    try testing.expect(!names.structure_changed);
    const expected_names = [_]PropertyChange{
        .{ .subject = .root, .property = .name },
        testPropertyChange(.pane, 101, null, .name),
    };
    try expectPropertyChanges(&expected_names, names.properties);

    var focus = try diff(testing.allocator, &old, &new, .{ .focus = true });
    defer focus.deinit();
    try testing.expect(!focus.structure_changed);
    const expected_focus = [_]PropertyChange{
        testPropertyChange(.pane, 101, null, .focus),
        testPropertyChange(.pane, 202, null, .focus),
    };
    try expectPropertyChanges(&expected_focus, focus.properties);
}

test "UIA chrome model diff deduplicates no-op and unmapped metadata churn" {
    const generation = 35;
    const changed_id = std.unicode.utf8ToUtf16LeStringLiteral("changed-id");
    const changed_divider_name = std.unicode.utf8ToUtf16LeStringLiteral("Changed divider");
    const source_nodes = adversarialNodes(generation);
    var changed_nodes = adversarialNodes(generation);
    changed_nodes[1].pane.automation_id = changed_id;
    changed_nodes[1].pane.enabled = false;
    changed_nodes[3].split.group_automation_id = changed_id;
    changed_nodes[3].split.enabled = false;
    changed_nodes[3].split.divider_name = changed_divider_name;
    changed_nodes[3].split.divider_automation_id = changed_id;

    const old_source = nestedSource(&source_nodes, generation, null);
    var new_source = nestedSource(&changed_nodes, generation, null);
    new_source.revision += 1;
    new_source.root.automation_id = changed_id;
    var old = try UiaChromeModel.init(testing.allocator, old_source);
    defer old.deinit();
    var new = try UiaChromeModel.init(testing.allocator, new_source);
    defer new.deinit();

    var identical = try diff(testing.allocator, &old, &old, .all);
    defer identical.deinit();
    try testing.expect(!identical.structure_changed);
    try expectPropertyChanges(&.{}, identical.properties);

    var unmapped = try diff(testing.allocator, &old, &new, .all);
    defer unmapped.deinit();
    try testing.expect(!unmapped.structure_changed);
    try expectPropertyChanges(&.{}, unmapped.properties);
}

test "UIA chrome model diff detects split and pane add remove exactly once" {
    const two_nodes = twoPaneNodes(40);
    const three_nodes = adversarialNodes(41);
    var two = try UiaChromeModel.init(testing.allocator, twoPaneSource(&two_nodes, 40));
    defer two.deinit();
    var three = try UiaChromeModel.init(testing.allocator, nestedSource(&three_nodes, 41, null));
    defer three.deinit();

    var added = try diff(testing.allocator, &two, &three, .all);
    defer added.deinit();
    try testing.expect(added.structure_changed);
    try expectPropertyChanges(&.{}, added.properties);

    var removed = try diff(testing.allocator, &three, &two, .all);
    defer removed.deinit();
    try testing.expect(removed.structure_changed);
    try expectPropertyChanges(&.{}, removed.properties);
}

test "UIA chrome model diff zoom and restore visible membership" {
    var normal_nodes = adversarialNodes(50);
    normal_nodes[2].pane.active = true;
    normal_nodes[2].pane.focused = true;
    var zoom_nodes = adversarialNodes(51);
    zoom_nodes[2].pane.active = true;
    zoom_nodes[2].pane.focused = true;
    var restore_nodes = adversarialNodes(52);
    restore_nodes[2].pane.active = true;
    restore_nodes[2].pane.focused = true;

    var normal = try UiaChromeModel.init(testing.allocator, nestedSource(&normal_nodes, 50, null));
    defer normal.deinit();
    var zoomed = try UiaChromeModel.init(testing.allocator, nestedSource(&zoom_nodes, 51, 202));
    defer zoomed.deinit();
    var restored = try UiaChromeModel.init(testing.allocator, nestedSource(&restore_nodes, 52, null));
    defer restored.deinit();

    var zoom_changes = try diff(testing.allocator, &normal, &zoomed, .all);
    defer zoom_changes.deinit();
    try testing.expect(zoom_changes.structure_changed);
    const hidden = [_]PropertyChange{
        testPropertyChange(.pane, 101, null, .offscreen),
        testPropertyChange(.pane, 303, null, .offscreen),
    };
    try expectPropertyChanges(&hidden, zoom_changes.properties);

    var restore_changes = try diff(testing.allocator, &zoomed, &restored, .all);
    defer restore_changes.deinit();
    try testing.expect(restore_changes.structure_changed);
    const revealed = [_]PropertyChange{
        testPropertyChange(.pane, 101, null, .offscreen),
        testPropertyChange(.pane, 303, null, .offscreen),
    };
    try expectPropertyChanges(&revealed, restore_changes.properties);
}

test "UIA chrome model rejects malformed and overflowing source" {
    const source_nodes = adversarialNodes(11);
    var source = nestedSource(&source_nodes, 11, null);
    source.root.bounds = .{ .x = std.math.floatMax(f64), .width = std.math.floatMax(f64) };
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(testing.allocator, source));

    source = nestedSource(&source_nodes, 11, null);
    source.nodes = source.nodes[0..4];
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(testing.allocator, source));

    source = nestedSource(&source_nodes, 11, null);
    source.root.hwnd = 0;
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(testing.allocator, source));
    source = nestedSource(&source_nodes, 0, null);
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(testing.allocator, source));

    var cycle_nodes = adversarialNodes(11);
    cycle_nodes[3].split.left = 3;
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(
        testing.allocator,
        nestedSource(&cycle_nodes, 11, null),
    ));

    var duplicate_nodes = adversarialNodes(11);
    duplicate_nodes[3].split.group_id = duplicate_nodes[1].pane.pane_id;
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(
        testing.allocator,
        nestedSource(&duplicate_nodes, 11, null),
    ));

    var duplicate_handle_nodes = adversarialNodes(11);
    duplicate_handle_nodes[4].split.handle_index =
        duplicate_handle_nodes[3].split.handle_index;
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(
        testing.allocator,
        nestedSource(&duplicate_handle_nodes, 11, null),
    ));

    var focus_nodes = adversarialNodes(11);
    focus_nodes[1].pane.active = true;
    focus_nodes[1].pane.focused = true;
    focus_nodes[2].pane.active = true;
    focus_nodes[2].pane.focused = true;
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(
        testing.allocator,
        nestedSource(&focus_nodes, 11, null),
    ));
    focus_nodes = adversarialNodes(11);
    focus_nodes[1].pane.focused = true;
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(
        testing.allocator,
        nestedSource(&focus_nodes, 11, null),
    ));
    focus_nodes = adversarialNodes(11);
    focus_nodes[1].pane.active = true;
    focus_nodes[1].pane.focused = true;
    try testing.expectError(error.InvalidSource, UiaChromeModel.init(
        testing.allocator,
        nestedSource(&focus_nodes, 11, 202),
    ));

    try testing.expectError(error.Overflow, index32(@as(usize, std.math.maxInt(u32)) + 1));
}

test "UIA chrome model shared lifetime" {
    const source_nodes = adversarialNodes(11);
    const shared = try Shared.create(testing.allocator, nestedSource(&source_nodes, 11, null));
    shared.addRef();
    shared.release();
    try testing.expectEqual(@as(usize, 1), shared.ref_count.load(.monotonic));
    shared.release();
}

test "UIA chrome model allocation failures do not leak or publish partial state" {
    const Harness = struct {
        fn run(alloc: Allocator) !void {
            const source_nodes = adversarialNodes(11);
            const shared = try Shared.create(alloc, nestedSource(&source_nodes, 11, null));
            shared.release();
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Harness.run, .{});
}

test "UIA chrome model diff is transactional at every allocation failure" {
    var source_nodes = adversarialNodes(11);
    source_nodes[1].pane.active = true;
    source_nodes[1].pane.focused = true;
    var old = try UiaChromeModel.init(testing.allocator, nestedSource(&source_nodes, 11, null));
    defer old.deinit();
    var changed_nodes = adversarialNodes(11);
    changed_nodes[2].pane.active = true;
    changed_nodes[2].pane.focused = true;
    changed_nodes[1].pane.name = std.unicode.utf8ToUtf16LeStringLiteral("changed");
    changed_nodes[2].pane.bounds.x += 1;
    changed_nodes[0].pane.offscreen = true;
    var new = try UiaChromeModel.init(testing.allocator, nestedSource(&changed_nodes, 11, null));
    defer new.deinit();

    const Harness = struct {
        fn expectInputsUnchanged(a: *const UiaChromeModel, b: *const UiaChromeModel) !void {
            const old_a = a.resolve(.{ .kind = .pane, .id = 101, .generation = null }).?;
            const new_a = b.resolve(.{ .kind = .pane, .id = 101, .generation = null }).?;
            const new_b = b.resolve(.{ .kind = .pane, .id = 202, .generation = null }).?;
            const new_c = b.resolve(.{ .kind = .pane, .id = 303, .generation = null }).?;
            try testing.expectEqualSlices(u16, test_pane_a_name, a.nodes[old_a].name);
            try testing.expect(a.nodes[old_a].target.pane.focused);
            try testing.expectEqualSlices(u16, std.unicode.utf8ToUtf16LeStringLiteral("changed"), b.nodes[new_a].name);
            try testing.expect(!b.nodes[new_a].target.pane.focused);
            try testing.expect(b.nodes[new_b].target.pane.focused);
            try testing.expectEqual(@as(f64, -48), b.nodes[new_b].bounds.x);
            try testing.expect(b.nodes[new_c].offscreen);
        }

        fn run(alloc: Allocator, a: *const UiaChromeModel, b: *const UiaChromeModel) !void {
            var result = diff(alloc, a, b, .all) catch |err| {
                try expectInputsUnchanged(a, b);
                return err;
            };
            defer result.deinit();
            try expectInputsUnchanged(a, b);
            try testing.expect(!result.structure_changed);
            const expected = [_]PropertyChange{
                testPropertyChange(.pane, 101, null, .name),
                testPropertyChange(.pane, 202, null, .bounds),
                testPropertyChange(.pane, 303, null, .offscreen),
                testPropertyChange(.pane, 101, null, .focus),
                testPropertyChange(.pane, 202, null, .focus),
            };
            try expectPropertyChanges(&expected, result.properties);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Harness.run, .{ &old, &new });
    try Harness.expectInputsUnchanged(&old, &new);
}
