//! Inter-process Communication to a running Ghostty instance from a separate
//! process.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = @import("../quirks.zig").inlineAssert;
const configpkg = @import("../config.zig");
const lib = @import("../lib/main.zig");

pub const instance_id = @import("instance_id.zig");

pub const Errors = error{
    /// The IPC failed. If a function returns this error, it's expected that
    /// an a more specific error message will have been written to stderr (or
    /// otherwise shown to the user in an appropriate way).
    IPCFailed,
};

/// Owned per-window values interpreted from an IPC new-window argument list.
///
/// This is shared by application runtimes so an exact argument vector has one
/// meaning independent of the transport that delivered it. Callers must keep
/// the value alive until the receiving runtime has cloned the values into its
/// surface configuration.
pub const NewWindowOverrides = struct {
    command: ?configpkg.Command = null,
    working_directory: ?[:0]const u8 = null,
    title: ?[:0]const u8 = null,

    pub fn deinit(self: *NewWindowOverrides, alloc: Allocator) void {
        if (self.command) |*command| command.deinit(alloc);
        if (self.working_directory) |value| alloc.free(value);
        if (self.title) |value| alloc.free(value);
        self.* = .{};
    }

    fn replaceCommand(
        self: *NewWindowOverrides,
        alloc: Allocator,
        command: configpkg.Command,
    ) void {
        if (self.command) |*previous| previous.deinit(alloc);
        self.command = command;
    }

    fn replaceString(
        self: *NewWindowOverrides,
        alloc: Allocator,
        field: enum { working_directory, title },
        value: []const u8,
    ) Allocator.Error!void {
        const copy = try alloc.dupeZ(u8, value);
        switch (field) {
            .working_directory => {
                if (self.working_directory) |previous| alloc.free(previous);
                self.working_directory = copy;
            },
            .title => {
                if (self.title) |previous| alloc.free(previous);
                self.title = copy;
            },
        }
    }
};

pub const ParseNewWindowError = Allocator.Error || error{
    EmptyArguments,
    MissingCommand,
    ValueRequired,
};

fn cloneCommand(
    alloc: Allocator,
    command: configpkg.Command,
) Allocator.Error!configpkg.Command {
    return switch (command) {
        .shell => |value| .{ .shell = try alloc.dupeZ(u8, value) },
        .direct => |values| direct: {
            const copy = try alloc.alloc([:0]const u8, values.len);
            var initialized: usize = 0;
            errdefer {
                for (copy[0..initialized]) |value| alloc.free(value);
                alloc.free(copy);
            }
            for (values, copy) |value, *destination| {
                destination.* = try alloc.dupeZ(u8, value);
                initialized += 1;
            }
            break :direct .{ .direct = copy };
        },
    };
}

fn parseCommand(
    alloc: Allocator,
    value: []const u8,
) ParseNewWindowError!configpkg.Command {
    // Parse into temporary storage, then make one transactionally owned copy
    // so replacing an earlier --command value is safe under every allocation
    // failure.
    var arena: std.heap.ArenaAllocator = .init(alloc);
    defer arena.deinit();
    var parsed: configpkg.Command = undefined;
    try parsed.parseCLI(arena.allocator(), value);
    return try cloneCommand(alloc, parsed);
}

/// Interpret the exact argv elements carried by `Action.NewWindow`.
///
/// Unknown configuration arguments are intentionally ignored: `+new-window`
/// accepts ordinary configuration flags but only command, working directory,
/// and title are per-window overrides. Once `-e` is seen, all later elements
/// are opaque direct-command arguments, including empty strings and values that
/// resemble configuration flags.
pub fn parseNewWindowArguments(
    alloc: Allocator,
    arguments: ?[]const [:0]const u8,
) ParseNewWindowError!NewWindowOverrides {
    const values = arguments orelse return .{};
    if (values.len == 0) return error.EmptyArguments;

    var result: NewWindowOverrides = .{};
    errdefer result.deinit(alloc);

    var direct: std.ArrayListUnmanaged([:0]const u8) = .empty;
    defer {
        for (direct.items) |value| alloc.free(value);
        direct.deinit(alloc);
    }

    var e_seen = false;
    for (values) |argument| {
        if (e_seen) {
            const copy = try alloc.dupeZ(u8, argument);
            errdefer alloc.free(copy);
            try direct.append(alloc, copy);
            continue;
        }

        if (std.mem.eql(u8, argument, "-e")) {
            e_seen = true;
            continue;
        }

        if (lib.cutPrefix(u8, argument, "--command=")) |value| {
            const command = try parseCommand(alloc, value);
            result.replaceCommand(alloc, command);
            continue;
        }

        if (lib.cutPrefix(u8, argument, "--working-directory=")) |value| {
            try result.replaceString(
                alloc,
                .working_directory,
                std.mem.trim(u8, value, &std.ascii.whitespace),
            );
            continue;
        }

        if (lib.cutPrefix(u8, argument, "--title=")) |value| {
            try result.replaceString(
                alloc,
                .title,
                std.mem.trim(u8, value, &std.ascii.whitespace),
            );
        }
    }

    if (e_seen) {
        if (direct.items.len == 0) return error.MissingCommand;
        const command: configpkg.Command = .{
            .direct = try direct.toOwnedSlice(alloc),
        };
        direct = .empty;
        result.replaceCommand(alloc, command);
    }

    return result;
}

pub const Target = union(Key) {
    /// Open up a new window in a custom instance of Ghostty.
    class: [:0]const u8,

    /// Detect which instance to open a new window in.
    detect,

    // Sync with: ghostty_ipc_target_tag_e
    pub const Key = enum(c_int) {
        class,
        detect,

        test "ghostty.h Target.Key" {
            try lib.checkGhosttyHEnum(Key, "GHOSTTY_IPC_TARGET_");
        }
    };

    // Sync with: ghostty_ipc_target_u
    pub const CValue = extern union {
        class: [*:0]const u8,
        detect: void,
    };

    // Sync with: ghostty_ipc_target_s
    pub const C = extern struct {
        key: Key,
        value: CValue,
    };

    /// Convert to ghostty_ipc_target_s.
    pub fn cval(self: Target) C {
        return .{
            .key = @as(Key, self),
            .value = switch (self) {
                .class => |class| .{ .class = class.ptr },
                .detect => .{ .detect = {} },
            },
        };
    }
};

pub const Action = union(enum) {
    // A GUIDE TO ADDING NEW ACTIONS:
    //
    // 1. Add the action to the `Key` enum. The order of the enum matters
    //    because it maps directly to the libghostty C enum. For ABI
    //    compatibility, new actions should be added to the end of the enum.
    //
    // 2. Add the action and optional value to the Action union.
    //
    // 3. If the value type is not void, ensure the value is C ABI
    //    compatible (extern). If it is not, add a `C` decl to the value
    //    and a `cval` function to convert to the C ABI compatible value.
    //
    // 4. Update `include/ghostty.h`: add the new key, value, and union
    //    entry. If the value type is void then only the key needs to be
    //    added. Ensure the order matches exactly with the Zig code.

    /// The arguments to pass to Ghostty as the command.
    new_window: NewWindow,

    /// Toggle the quick terminal.
    toggle_quick_terminal: void,

    pub const NewWindow = struct {
        /// A list of command arguments to launch in the new window. If this is
        /// `null` the command configured in the config or the user's default
        /// shell should be launched.
        ///
        /// It is an error for this to be non-`null`, but zero length.
        arguments: ?[][:0]const u8,

        pub const C = extern struct {
            /// null terminated list of arguments
            /// it will be null itself if there are no arguments
            arguments: ?[*]?[*:0]const u8,

            pub fn deinit(self: *NewWindow.C, alloc: Allocator) void {
                if (self.arguments) |arguments| alloc.free(arguments);
            }
        };

        pub fn cval(self: *NewWindow, alloc: Allocator) Allocator.Error!NewWindow.C {
            var result: NewWindow.C = undefined;

            if (self.arguments) |arguments| {
                result.arguments = try alloc.alloc([*:0]const u8, arguments.len + 1);

                for (arguments, 0..) |argument, i|
                    result.arguments[i] = argument.ptr;

                // add null terminator
                result.arguments[arguments.len] = null;
            } else {
                result.arguments = null;
            }

            return result;
        }
    };

    /// Sync with: ghostty_ipc_action_tag_e
    pub const Key = enum(c_int) {
        new_window,
        toggle_quick_terminal,

        test "ghostty.h Action.Key" {
            try lib.checkGhosttyHEnum(Key, "GHOSTTY_IPC_ACTION_");
        }
    };

    /// Sync with: ghostty_ipc_action_u
    pub const CValue = cvalue: {
        const key_fields = @typeInfo(Key).@"enum".fields;
        var union_fields: [key_fields.len]std.builtin.Type.UnionField = undefined;
        for (key_fields, 0..) |field, i| {
            const action = @unionInit(Action, field.name, undefined);
            const Type = t: {
                const Type = @TypeOf(@field(action, field.name));
                // Types can provide custom types for their CValue.
                if (Type != void and @hasDecl(Type, "C")) break :t Type.C;
                break :t Type;
            };

            union_fields[i] = .{
                .name = field.name,
                .type = Type,
                .alignment = @alignOf(Type),
            };
        }

        break :cvalue @Type(.{ .@"union" = .{
            .layout = .@"extern",
            .tag_type = null,
            .fields = &union_fields,
            .decls = &.{},
        } });
    };

    /// Sync with: ghostty_ipc_action_s
    pub const C = extern struct {
        key: Key,
        value: CValue,
    };

    comptime {
        // For ABI compatibility, we expect that this is our union size.
        // At the time of writing, we don't promise ABI compatibility
        // so we can change this but I want to be aware of it.
        assert(@sizeOf(CValue) == switch (@sizeOf(usize)) {
            4 => 4,
            8 => 8,
            else => unreachable,
        });
    }

    /// Returns the value type for the given key.
    pub fn Value(comptime key: Key) type {
        inline for (@typeInfo(Action).@"union".fields) |field| {
            const field_key = @field(Key, field.name);
            if (field_key == key) return field.type;
        }

        unreachable;
    }

    /// Convert to ghostty_ipc_action_s.
    pub fn cval(self: Action, alloc: Allocator) C {
        const value: CValue = switch (self) {
            inline else => |v, tag| @unionInit(
                CValue,
                @tagName(tag),
                if (@TypeOf(v) != void and @hasDecl(@TypeOf(v), "cval")) v.cval(alloc) else v,
            ),
        };

        return .{
            .key = @as(Key, self),
            .value = value,
        };
    }
};

test "IPC new window overrides null and empty argument states" {
    const testing = std.testing;

    var none = try parseNewWindowArguments(testing.allocator, null);
    defer none.deinit(testing.allocator);
    try testing.expect(none.command == null);
    try testing.expect(none.working_directory == null);
    try testing.expect(none.title == null);

    const empty = [_][:0]const u8{};
    try testing.expectError(
        error.EmptyArguments,
        parseNewWindowArguments(testing.allocator, &empty),
    );
}

test "IPC new window overrides parse recognized values with last value wins" {
    const testing = std.testing;
    const values = [_][:0]const u8{
        "--title=ignored",
        "--working-directory= C:\\Program Files\\Ghostty ",
        "--command=echo first",
        "--font-size=18",
        "--command=shell: printf 'hello world'",
        "--title=  final title  ",
    };
    var parsed = try parseNewWindowArguments(testing.allocator, &values);
    defer parsed.deinit(testing.allocator);

    try testing.expect(parsed.command != null);
    try testing.expect(parsed.command.? == .shell);
    try testing.expectEqualStrings("printf 'hello world'", parsed.command.?.shell);
    try testing.expectEqualStrings(
        "C:\\Program Files\\Ghostty",
        parsed.working_directory.?,
    );
    try testing.expectEqualStrings("final title", parsed.title.?);
}

test "IPC new window overrides preserve exact direct argv after -e" {
    const testing = std.testing;
    const values = [_][:0]const u8{
        "--command=ignored",
        "--title=before",
        "-e",
        "C:\\Program Files\\Ghostty\\tool.exe",
        "",
        "quote\"inside",
        "trailing\\",
        "snowman-\u{2603}",
        "--title=not-an-override",
    };
    var parsed = try parseNewWindowArguments(testing.allocator, &values);
    defer parsed.deinit(testing.allocator);

    try testing.expect(parsed.command != null);
    try testing.expect(parsed.command.? == .direct);
    const direct = parsed.command.?.direct;
    try testing.expectEqual(@as(usize, 6), direct.len);
    try testing.expectEqualStrings("C:\\Program Files\\Ghostty\\tool.exe", direct[0]);
    try testing.expectEqualStrings("", direct[1]);
    try testing.expectEqualStrings("quote\"inside", direct[2]);
    try testing.expectEqualStrings("trailing\\", direct[3]);
    try testing.expectEqualStrings("snowman-\u{2603}", direct[4]);
    try testing.expectEqualStrings("--title=not-an-override", direct[5]);
    try testing.expectEqualStrings("before", parsed.title.?);
}

test "IPC new window overrides reject a bare command marker and empty command" {
    const testing = std.testing;
    const bare_e = [_][:0]const u8{"-e"};
    try testing.expectError(
        error.MissingCommand,
        parseNewWindowArguments(testing.allocator, &bare_e),
    );

    const empty_command = [_][:0]const u8{"--command=   "};
    try testing.expectError(
        error.ValueRequired,
        parseNewWindowArguments(testing.allocator, &empty_command),
    );
}

test "IPC new window overrides are transactional at every allocation failure" {
    const testing = std.testing;
    const Harness = struct {
        fn run(alloc: Allocator) !void {
            const values = [_][:0]const u8{
                "--command=direct: one two three",
                "--working-directory=C:\\Program Files\\Ghostty",
                "--title=\u{65e5}\u{672c}\u{8a9e}",
                "-e",
                "tool.exe",
                "",
                "last",
            };
            var parsed = try parseNewWindowArguments(alloc, &values);
            defer parsed.deinit(alloc);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Harness.run, .{});
}
