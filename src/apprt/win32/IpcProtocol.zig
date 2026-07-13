//! Versioned, allocation-safe byte codec for native Windows instance IPC.
//!
//! This module deliberately has no Win32 dependency. Transport code owns exact
//! reads and writes; this layer validates and encodes complete frames without
//! ever copying a native Zig or C layout onto the wire.

const std = @import("std");

pub const version: u16 = 1;
pub const header_size: usize = 32;
pub const max_frame_size: usize = 262_144;
pub const max_payload_size: usize = max_frame_size - header_size;
pub const max_argument_count: usize = 4_096;
pub const max_argument_size: usize = 131_072;
pub const null_argument_count: u32 = std.math.maxInt(u32);

pub const request_magic = [8]u8{ 'G', 'H', 'O', 'S', 'T', 'I', 'P', 'C' };
pub const response_magic = [8]u8{ 'G', 'H', 'O', 'S', 'T', 'I', 'P', 'R' };

pub const ActionTag = enum(u16) {
    new_window = 1,
    toggle_quick_terminal = 2,
};

/// V1 wire assignments. These values are part of the golden byte contract.
pub const Status = enum(u16) {
    performed = 1,
    unsupported = 2,
    invalid_request = 3,
    incompatible = 4,
    shutting_down = 5,
    action_failed = 6,
    timed_out = 7,

    /// Preserve the existing static IPC action contract: only performed is
    /// true, only unsupported is false, and every terminal failure is IPCFailed.
    pub fn result(self: Status) error{IPCFailed}!bool {
        return switch (self) {
            .performed => true,
            .unsupported => false,
            .invalid_request,
            .incompatible,
            .shutting_down,
            .action_failed,
            .timed_out,
            => error.IPCFailed,
        };
    }

    /// Specific, payload-free diagnostics for the later App.performIpc seam.
    pub fn diagnostic(self: Status) ?[]const u8 {
        return switch (self) {
            .performed, .unsupported => null,
            .invalid_request => "invalid IPC request",
            .incompatible => "incompatible IPC protocol",
            .shutting_down => "IPC server is shutting down",
            .action_failed => "IPC action failed",
            .timed_out => "IPC request timed out",
        };
    }
};

pub const ProtocolError = error{
    Truncated,
    TrailingData,
    InvalidMagic,
    IncompatibleVersion,
    InvalidHeaderSize,
    InvalidFlags,
    InvalidReserved,
    InvalidRequestId,
    UnknownAction,
    UnknownStatus,
    InvalidPayloadSize,
    EmptyArguments,
    TooManyArguments,
    ArgumentTooLarge,
    EmbeddedNul,
    InvalidUtf8,
    FrameTooLarge,
    RequestIdMismatch,
    Overflow,
};

pub const EncodeError = std.mem.Allocator.Error || ProtocolError;
pub const DecodeError = std.mem.Allocator.Error || ProtocolError;

pub const BorrowedAction = union(ActionTag) {
    new_window: ?[]const []const u8,
    toggle_quick_terminal,
};

pub const BorrowedRequest = struct {
    request_id: u64,
    action: BorrowedAction,
};

pub const OwnedAction = union(ActionTag) {
    new_window: ?[][:0]u8,
    toggle_quick_terminal,
};

/// A decoded request owns every argument and sentinel byte. It never retains
/// the source frame or any transport buffer.
pub const OwnedRequest = struct {
    alloc: std.mem.Allocator,
    request_id: u64,
    action: OwnedAction,

    pub fn deinit(self: *OwnedRequest) void {
        switch (self.action) {
            .new_window => |maybe_arguments| if (maybe_arguments) |arguments| {
                for (arguments) |argument| self.alloc.free(argument);
                self.alloc.free(arguments);
            },
            .toggle_quick_terminal => {},
        }
        self.* = undefined;
    }
};

pub const RequestHeader = struct {
    action: ActionTag,
    payload_size: u32,
    request_id: u64,
};

pub const HeaderRejection = struct {
    request_id: u64,
    status: Status,
    reason: ProtocolError,
};

/// Inspection of the stable 32-byte envelope. A server can correlate a V1
/// invalid-request response or a version-independent incompatible response
/// without re-reading raw offsets or interpreting an unknown payload.
pub const HeaderInspection = union(enum) {
    accepted: RequestHeader,
    rejected: HeaderRejection,
};

pub const Response = struct {
    status: Status,
    request_id: u64,
};

/// Convert a request decode failure to its protocol-level terminal status.
/// Version mismatch is incompatible, local allocation failure is an action
/// failure, and malformed V1 input is an invalid request.
pub fn requestErrorStatus(err: DecodeError) Status {
    return switch (err) {
        error.IncompatibleVersion => .incompatible,
        error.OutOfMemory => .action_failed,
        else => .invalid_request,
    };
}

/// Encode a complete request into newly owned bytes. Validation and size
/// computation finish before allocation, so no partial frame can escape.
pub fn encodeRequest(
    alloc: std.mem.Allocator,
    request: BorrowedRequest,
) EncodeError![]u8 {
    return switch (request.action) {
        .new_window => |arguments| encodeNewWindowRequest(
            alloc,
            request.request_id,
            arguments,
        ),
        .toggle_quick_terminal => encodeEmptyRequest(
            alloc,
            request.request_id,
            .toggle_quick_terminal,
        ),
    };
}

/// Re-encode a decoded request without borrowing from its original frame.
pub fn encodeOwnedRequest(
    alloc: std.mem.Allocator,
    request: *const OwnedRequest,
) EncodeError![]u8 {
    return switch (request.action) {
        .new_window => |arguments| encodeNewWindowRequest(
            alloc,
            request.request_id,
            arguments,
        ),
        .toggle_quick_terminal => encodeEmptyRequest(
            alloc,
            request.request_id,
            .toggle_quick_terminal,
        ),
    };
}

/// Decode one exact request frame. A mismatched version returns immediately
/// after the fixed header prefix and never interprets that version's payload.
pub fn decodeRequest(
    alloc: std.mem.Allocator,
    frame: []const u8,
) DecodeError!OwnedRequest {
    if (frame.len < header_size) return error.Truncated;
    const header = try decodeRequestHeader(frame[0..header_size]);
    const frame_size = try checkedAdd(header_size, @as(usize, header.payload_size));
    if (frame_size > max_frame_size) return error.FrameTooLarge;
    if (frame.len < frame_size) return error.Truncated;
    if (frame.len > frame_size) return error.TrailingData;
    const payload = frame[header_size..frame_size];

    return switch (header.action) {
        .new_window => .{
            .alloc = alloc,
            .request_id = header.request_id,
            .action = .{ .new_window = try decodeNewWindowPayload(alloc, payload) },
        },
        .toggle_quick_terminal => if (payload.len == 0)
            .{
                .alloc = alloc,
                .request_id = header.request_id,
                .action = .toggle_quick_terminal,
            }
        else
            error.InvalidPayloadSize,
    };
}

/// Validate the fixed V1 request header. Bytes beyond the header belong to the
/// caller; this function only requires the exact 32-byte slice passed to it.
pub fn decodeRequestHeader(bytes: []const u8) ProtocolError!RequestHeader {
    return switch (try inspectRequestHeader(bytes)) {
        .accepted => |header| header,
        .rejected => |rejection| return rejection.reason,
    };
}

/// Read only the stable frame envelope needed for correlation and rejection.
/// An unknown version returns immediately after magic and nonzero request ID;
/// none of that version's V1-only fields or payload are interpreted.
pub fn inspectRequestHeader(bytes: []const u8) ProtocolError!HeaderInspection {
    if (bytes.len < header_size) return error.Truncated;
    if (bytes.len > header_size) return error.TrailingData;
    if (!std.mem.eql(u8, bytes[0..request_magic.len], &request_magic))
        return error.InvalidMagic;

    const request_id = readIntAt(u64, bytes, 20);
    if (request_id == 0) return error.InvalidRequestId;
    const wire_version = readIntAt(u16, bytes, 8);
    if (wire_version != version) return .{ .rejected = .{
        .request_id = request_id,
        .status = .incompatible,
        .reason = error.IncompatibleVersion,
    } };

    const header = decodeV1RequestHeader(bytes, request_id) catch |reason|
        return .{ .rejected = .{
            .request_id = request_id,
            .status = .invalid_request,
            .reason = reason,
        } };
    return .{ .accepted = header };
}

fn decodeV1RequestHeader(
    bytes: []const u8,
    request_id: u64,
) ProtocolError!RequestHeader {
    if (readIntAt(u16, bytes, 10) != header_size)
        return error.InvalidHeaderSize;

    const raw_action = readIntAt(u16, bytes, 12);
    const flags = readIntAt(u16, bytes, 14);
    if (flags != 0) return error.InvalidFlags;
    const payload_size = readIntAt(u32, bytes, 16);
    if (payload_size > max_payload_size) return error.FrameTooLarge;
    if (readIntAt(u32, bytes, 28) != 0) return error.InvalidReserved;
    const action = std.meta.intToEnum(ActionTag, raw_action) catch
        return error.UnknownAction;

    return .{
        .action = action,
        .payload_size = payload_size,
        .request_id = request_id,
    };
}

/// Encode the fixed, payload-free V1 response header.
pub fn encodeResponse(response: Response) ProtocolError![header_size]u8 {
    if (response.request_id == 0) return error.InvalidRequestId;
    var result: [header_size]u8 = undefined;
    var writer: SliceWriter = .{ .bytes = &result };
    writer.writeBytes(&response_magic);
    writer.writeInt(u16, version);
    writer.writeInt(u16, header_size);
    writer.writeInt(u16, @intFromEnum(response.status));
    writer.writeInt(u16, 0);
    writer.writeInt(u32, 0);
    writer.writeInt(u64, response.request_id);
    writer.writeInt(u32, 0);
    std.debug.assert(writer.index == result.len);
    return result;
}

/// Decode and correlate one exact V1 response header.
pub fn decodeResponse(
    frame: []const u8,
    expected_request_id: u64,
) ProtocolError!Response {
    if (frame.len < header_size) return error.Truncated;
    if (frame.len > header_size) return error.TrailingData;
    if (!std.mem.eql(u8, frame[0..response_magic.len], &response_magic))
        return error.InvalidMagic;

    const wire_version = readIntAt(u16, frame, 8);
    if (wire_version != version) return error.IncompatibleVersion;
    if (readIntAt(u16, frame, 10) != header_size)
        return error.InvalidHeaderSize;
    const raw_status = readIntAt(u16, frame, 12);
    if (readIntAt(u16, frame, 14) != 0) return error.InvalidFlags;
    if (readIntAt(u32, frame, 16) != 0) return error.InvalidPayloadSize;
    const request_id = readIntAt(u64, frame, 20);
    if (request_id == 0) return error.InvalidRequestId;
    if (readIntAt(u32, frame, 28) != 0) return error.InvalidReserved;
    const status = std.meta.intToEnum(Status, raw_status) catch
        return error.UnknownStatus;
    if (request_id != expected_request_id) return error.RequestIdMismatch;
    return .{ .status = status, .request_id = request_id };
}

fn encodeNewWindowRequest(
    alloc: std.mem.Allocator,
    request_id: u64,
    arguments: anytype,
) EncodeError![]u8 {
    if (request_id == 0) return error.InvalidRequestId;
    const payload_size = try newWindowPayloadSize(arguments);
    const frame_size = try checkedAdd(header_size, payload_size);
    if (frame_size > max_frame_size) return error.FrameTooLarge;

    const frame = try alloc.alloc(u8, frame_size);
    errdefer alloc.free(frame);
    var writer: SliceWriter = .{ .bytes = frame };
    writeRequestHeader(
        &writer,
        .new_window,
        @intCast(payload_size),
        request_id,
    );
    writeNewWindowPayload(&writer, arguments);
    std.debug.assert(writer.index == frame.len);
    return frame;
}

fn encodeEmptyRequest(
    alloc: std.mem.Allocator,
    request_id: u64,
    action: ActionTag,
) EncodeError![]u8 {
    if (request_id == 0) return error.InvalidRequestId;
    const frame = try alloc.alloc(u8, header_size);
    errdefer alloc.free(frame);
    var writer: SliceWriter = .{ .bytes = frame };
    writeRequestHeader(&writer, action, 0, request_id);
    std.debug.assert(writer.index == frame.len);
    return frame;
}

fn newWindowPayloadSize(arguments: anytype) ProtocolError!usize {
    const values = arguments orelse return @sizeOf(u32);
    if (values.len == 0) return error.EmptyArguments;
    if (values.len > max_argument_count) return error.TooManyArguments;

    var result: usize = @sizeOf(u32);
    for (values) |argument| {
        const bytes: []const u8 = argument;
        if (bytes.len > max_argument_size) return error.ArgumentTooLarge;
        if (std.mem.indexOfScalar(u8, bytes, 0) != null)
            return error.EmbeddedNul;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
        result = try checkedAdd(result, @sizeOf(u32));
        result = try checkedAdd(result, bytes.len);
        if (result > max_payload_size) return error.FrameTooLarge;
    }
    return result;
}

fn writeRequestHeader(
    writer: *SliceWriter,
    action: ActionTag,
    payload_size: u32,
    request_id: u64,
) void {
    writer.writeBytes(&request_magic);
    writer.writeInt(u16, version);
    writer.writeInt(u16, header_size);
    writer.writeInt(u16, @intFromEnum(action));
    writer.writeInt(u16, 0);
    writer.writeInt(u32, payload_size);
    writer.writeInt(u64, request_id);
    writer.writeInt(u32, 0);
    std.debug.assert(writer.index == header_size);
}

fn writeNewWindowPayload(writer: *SliceWriter, arguments: anytype) void {
    const values = arguments orelse {
        writer.writeInt(u32, null_argument_count);
        return;
    };
    writer.writeInt(u32, @intCast(values.len));
    for (values) |argument| {
        const bytes: []const u8 = argument;
        writer.writeInt(u32, @intCast(bytes.len));
        writer.writeBytes(bytes);
    }
}

/// Validate the complete payload before taking ownership of any field. This
/// makes malformed text and lengths allocation-free rejection paths.
fn decodeNewWindowPayload(
    alloc: std.mem.Allocator,
    payload: []const u8,
) DecodeError!?[][:0]u8 {
    const count = try validateNewWindowPayload(payload);
    if (count == null) return null;

    const arguments = try alloc.alloc([:0]u8, count.?);
    var initialized: usize = 0;
    errdefer {
        for (arguments[0..initialized]) |argument| alloc.free(argument);
        alloc.free(arguments);
    }

    var cursor: SliceReader = .{ .bytes = payload };
    _ = try cursor.readInt(u32);
    while (initialized < arguments.len) : (initialized += 1) {
        const byte_length: usize = @intCast(try cursor.readInt(u32));
        const bytes = try cursor.readBytes(byte_length);
        arguments[initialized] = try alloc.dupeZ(u8, bytes);
    }
    std.debug.assert(cursor.index == payload.len);
    return arguments;
}

fn validateNewWindowPayload(payload: []const u8) ProtocolError!?usize {
    var cursor: SliceReader = .{ .bytes = payload };
    const raw_count = try cursor.readInt(u32);
    if (raw_count == null_argument_count) {
        if (cursor.index != payload.len) return error.TrailingData;
        return null;
    }
    if (raw_count == 0) return error.EmptyArguments;
    if (raw_count > max_argument_count) return error.TooManyArguments;

    const count: usize = @intCast(raw_count);
    for (0..count) |_| {
        const raw_length = try cursor.readInt(u32);
        if (raw_length > max_argument_size) return error.ArgumentTooLarge;
        const bytes = try cursor.readBytes(@intCast(raw_length));
        if (std.mem.indexOfScalar(u8, bytes, 0) != null)
            return error.EmbeddedNul;
        if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;
    }
    if (cursor.index != payload.len) return error.TrailingData;
    return count;
}

const SliceWriter = struct {
    bytes: []u8,
    index: usize = 0,

    fn writeBytes(self: *SliceWriter, value: []const u8) void {
        const end = self.index + value.len;
        std.debug.assert(end <= self.bytes.len);
        @memcpy(self.bytes[self.index..end], value);
        self.index = end;
    }

    fn writeInt(self: *SliceWriter, comptime T: type, value: T) void {
        const end = self.index + @sizeOf(T);
        std.debug.assert(end <= self.bytes.len);
        std.mem.writeInt(
            T,
            self.bytes[self.index..][0..@sizeOf(T)],
            value,
            .little,
        );
        self.index = end;
    }
};

const SliceReader = struct {
    bytes: []const u8,
    index: usize = 0,

    fn readBytes(self: *SliceReader, length: usize) ProtocolError![]const u8 {
        const end = try checkedAdd(self.index, length);
        if (end > self.bytes.len) return error.Truncated;
        const result = self.bytes[self.index..end];
        self.index = end;
        return result;
    }

    fn readInt(self: *SliceReader, comptime T: type) ProtocolError!T {
        const bytes = try self.readBytes(@sizeOf(T));
        return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
    }
};

fn readIntAt(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn checkedAdd(a: usize, b: usize) ProtocolError!usize {
    return std.math.add(usize, a, b) catch error.Overflow;
}

fn setIntAt(
    comptime T: type,
    bytes: []u8,
    offset: usize,
    value: T,
) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}

fn expectRequestDecodeError(expected: anyerror, frame: []const u8) !void {
    var decoded = decodeRequest(std.testing.allocator, frame) catch |actual| {
        try std.testing.expectEqual(expected, actual);
        return;
    };
    decoded.deinit();
    return error.ExpectedRequestDecodeError;
}

test "Win32 IPC protocol exact request and response golden bytes" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const request_id: u64 = 0x0807_0605_0403_0201;
    const expected_request = [_]u8{
        'G',  'H',  'O',  'S',  'T',  'I',  'P',  'C',
        0x01, 0x00, 0x20, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x04, 0x00, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04,
        0x05, 0x06, 0x07, 0x08, 0x00, 0x00, 0x00, 0x00,
        0xFF, 0xFF, 0xFF, 0xFF,
    };
    const encoded = try encodeRequest(alloc, .{
        .request_id = request_id,
        .action = .{ .new_window = null },
    });
    defer alloc.free(encoded);
    try testing.expectEqualSlices(u8, &expected_request, encoded);

    var decoded = try decodeRequest(alloc, encoded);
    defer decoded.deinit();
    try testing.expectEqual(request_id, decoded.request_id);
    switch (decoded.action) {
        .new_window => |arguments| try testing.expectEqual(null, arguments),
        .toggle_quick_terminal => return error.UnexpectedGoldenAction,
    }
    const reencoded = try encodeOwnedRequest(alloc, &decoded);
    defer alloc.free(reencoded);
    try testing.expectEqualSlices(u8, encoded, reencoded);

    const multi_arguments = [_][]const u8{ "A", "" };
    const expected_multi_request = [_]u8{
        'G',  'H',  'O',  'S',  'T',  'I',  'P',  'C',
        0x01, 0x00, 0x20, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x0D, 0x00, 0x00, 0x00, 0x09, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x02, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x41, 0x00, 0x00, 0x00, 0x00,
    };
    const multi_request = try encodeRequest(alloc, .{
        .request_id = 9,
        .action = .{ .new_window = &multi_arguments },
    });
    defer alloc.free(multi_request);
    try testing.expectEqualSlices(u8, &expected_multi_request, multi_request);
    for (0..multi_request.len) |length|
        try expectRequestDecodeError(error.Truncated, multi_request[0..length]);

    const expected_quick_request = [_]u8{
        'G',  'H',  'O',  'S',  'T',  'I',  'P',  'C',
        0x01, 0x00, 0x20, 0x00, 0x02, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x0A, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    };
    const quick_request = try encodeRequest(alloc, .{
        .request_id = 10,
        .action = .toggle_quick_terminal,
    });
    defer alloc.free(quick_request);
    try testing.expectEqualSlices(u8, &expected_quick_request, quick_request);

    const expected_response = [_]u8{
        'G',  'H',  'O',  'S',  'T',  'I',  'P',  'R',
        0x01, 0x00, 0x20, 0x00, 0x01, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x01, 0x02, 0x03, 0x04,
        0x05, 0x06, 0x07, 0x08, 0x00, 0x00, 0x00, 0x00,
    };
    const response = try encodeResponse(.{
        .status = .performed,
        .request_id = request_id,
    });
    try testing.expectEqualSlices(u8, &expected_response, &response);
    const parsed_response = try decodeResponse(&response, request_id);
    try testing.expectEqual(Status.performed, parsed_response.status);
    try testing.expect(try parsed_response.status.result());

    try testing.expect(!(try Status.unsupported.result()));
    const status_cases = [_]struct { status: Status, wire: u16 }{
        .{ .status = .performed, .wire = 1 },
        .{ .status = .unsupported, .wire = 2 },
        .{ .status = .invalid_request, .wire = 3 },
        .{ .status = .incompatible, .wire = 4 },
        .{ .status = .shutting_down, .wire = 5 },
        .{ .status = .action_failed, .wire = 6 },
        .{ .status = .timed_out, .wire = 7 },
    };
    for (status_cases) |case| {
        try testing.expectEqual(case.wire, @intFromEnum(case.status));
        const wire_response = try encodeResponse(.{
            .status = case.status,
            .request_id = request_id,
        });
        try testing.expectEqual(case.wire, readIntAt(u16, &wire_response, 12));
        try testing.expectEqual(
            case.status,
            (try decodeResponse(&wire_response, request_id)).status,
        );
    }
    inline for (.{
        Status.invalid_request,
        Status.incompatible,
        Status.shutting_down,
        Status.action_failed,
        Status.timed_out,
    }) |status| {
        try testing.expectError(error.IPCFailed, status.result());
    }
    try testing.expectEqual(null, Status.performed.diagnostic());
    try testing.expectEqual(null, Status.unsupported.diagnostic());
    try testing.expectEqualStrings(
        "invalid IPC request",
        Status.invalid_request.diagnostic().?,
    );
    try testing.expectEqualStrings(
        "incompatible IPC protocol",
        Status.incompatible.diagnostic().?,
    );
    try testing.expectEqualStrings(
        "IPC server is shutting down",
        Status.shutting_down.diagnostic().?,
    );
    try testing.expectEqualStrings(
        "IPC action failed",
        Status.action_failed.diagnostic().?,
    );
    try testing.expectEqualStrings(
        "IPC request timed out",
        Status.timed_out.diagnostic().?,
    );
    try testing.expectEqual(
        Status.incompatible,
        requestErrorStatus(error.IncompatibleVersion),
    );
    try testing.expectEqual(
        Status.action_failed,
        requestErrorStatus(error.OutOfMemory),
    );
}

test "Win32 IPC protocol preserves exact owned argument boundaries" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const arguments = [_][]const u8{
        "",
        "日本語 🚀",
        "C:\\Program Files\\Ghostty\\ghostty.exe",
        "\"quoted value\"",
        "slash\\and/backslash",
    };
    const frame = try encodeRequest(alloc, .{
        .request_id = 42,
        .action = .{ .new_window = &arguments },
    });
    defer alloc.free(frame);

    var decoded = try decodeRequest(alloc, frame);
    defer decoded.deinit();
    const owned = switch (decoded.action) {
        .new_window => |value| value orelse return error.MissingOwnedArguments,
        .toggle_quick_terminal => return error.UnexpectedOwnedAction,
    };
    try testing.expectEqual(arguments.len, owned.len);
    for (arguments, owned) |expected, actual| {
        try testing.expectEqualSlices(u8, expected, actual);
        try testing.expectEqual(@as(u8, 0), actual.ptr[actual.len]);
    }

    const quick_frame = try encodeRequest(alloc, .{
        .request_id = 43,
        .action = .toggle_quick_terminal,
    });
    defer alloc.free(quick_frame);
    try testing.expectEqual(header_size, quick_frame.len);
    var quick = try decodeRequest(alloc, quick_frame);
    defer quick.deinit();
    try testing.expectEqual(@as(u64, 43), quick.request_id);
    switch (quick.action) {
        .toggle_quick_terminal => {},
        .new_window => return error.UnexpectedQuickTerminalAction,
    }
}

test "Win32 IPC protocol accepts exact limits and rejects maximum plus one" {
    const testing = std.testing;
    const alloc = testing.allocator;

    const empty_arguments = try alloc.alloc([]const u8, max_argument_count);
    defer alloc.free(empty_arguments);
    for (empty_arguments) |*argument| argument.* = "";
    const count_frame = try encodeRequest(alloc, .{
        .request_id = 1,
        .action = .{ .new_window = empty_arguments },
    });
    defer alloc.free(count_frame);
    var count_request = try decodeRequest(alloc, count_frame);
    defer count_request.deinit();
    try testing.expectEqual(
        max_argument_count,
        count_request.action.new_window.?.len,
    );

    const too_many = try alloc.alloc([]const u8, max_argument_count + 1);
    defer alloc.free(too_many);
    for (too_many) |*argument| argument.* = "";
    try testing.expectError(error.TooManyArguments, encodeRequest(alloc, .{
        .request_id = 2,
        .action = .{ .new_window = too_many },
    }));
    try testing.expectError(error.EmptyArguments, encodeRequest(alloc, .{
        .request_id = 3,
        .action = .{ .new_window = &.{} },
    }));

    const max_argument = try alloc.alloc(u8, max_argument_size);
    defer alloc.free(max_argument);
    @memset(max_argument, 'a');
    const max_argument_frame = try encodeRequest(alloc, .{
        .request_id = 4,
        .action = .{ .new_window = &.{max_argument} },
    });
    defer alloc.free(max_argument_frame);
    var max_argument_request = try decodeRequest(alloc, max_argument_frame);
    defer max_argument_request.deinit();
    try testing.expectEqual(
        max_argument_size,
        max_argument_request.action.new_window.?[0].len,
    );

    const oversized_argument = try alloc.alloc(u8, max_argument_size + 1);
    defer alloc.free(oversized_argument);
    @memset(oversized_argument, 'b');
    try testing.expectError(error.ArgumentTooLarge, encodeRequest(alloc, .{
        .request_id = 5,
        .action = .{ .new_window = &.{oversized_argument} },
    }));

    const second_exact = try alloc.alloc(u8, 131_028);
    defer alloc.free(second_exact);
    @memset(second_exact, 'c');
    const exact_frame = try encodeRequest(alloc, .{
        .request_id = 6,
        .action = .{ .new_window = &.{ max_argument, second_exact } },
    });
    defer alloc.free(exact_frame);
    try testing.expectEqual(max_frame_size, exact_frame.len);
    var exact_request = try decodeRequest(alloc, exact_frame);
    defer exact_request.deinit();
    try testing.expectEqual(@as(usize, 2), exact_request.action.new_window.?.len);

    const second_oversized_frame = try alloc.alloc(u8, 131_029);
    defer alloc.free(second_oversized_frame);
    @memset(second_oversized_frame, 'd');
    try testing.expectError(error.FrameTooLarge, encodeRequest(alloc, .{
        .request_id = 7,
        .action = .{
            .new_window = &.{ max_argument, second_oversized_frame },
        },
    }));
}

test "Win32 IPC protocol rejects every truncated and malformed header" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const valid = try encodeRequest(alloc, .{
        .request_id = 0x1122_3344_5566_7788,
        .action = .{ .new_window = null },
    });
    defer alloc.free(valid);

    for (0..valid.len) |length|
        try expectRequestDecodeError(error.Truncated, valid[0..length]);

    const trailing = try alloc.alloc(u8, valid.len + 1);
    defer alloc.free(trailing);
    @memcpy(trailing[0..valid.len], valid);
    trailing[valid.len] = 0;
    try expectRequestDecodeError(error.TrailingData, trailing);

    var mutated = try alloc.dupe(u8, valid);
    defer alloc.free(mutated);
    mutated[0] = 'X';
    try expectRequestDecodeError(error.InvalidMagic, mutated);
    @memcpy(mutated, valid);
    setIntAt(u16, mutated, 10, 31);
    try expectRequestDecodeError(error.InvalidHeaderSize, mutated);
    @memcpy(mutated, valid);
    setIntAt(u16, mutated, 14, 1);
    try expectRequestDecodeError(error.InvalidFlags, mutated);
    @memcpy(mutated, valid);
    setIntAt(u32, mutated, 16, max_payload_size + 1);
    try expectRequestDecodeError(error.FrameTooLarge, mutated);
    @memcpy(mutated, valid);
    setIntAt(u64, mutated, 20, 0);
    try expectRequestDecodeError(error.InvalidRequestId, mutated);
    @memcpy(mutated, valid);
    setIntAt(u32, mutated, 28, 1);
    try expectRequestDecodeError(error.InvalidReserved, mutated);
    @memcpy(mutated, valid);
    setIntAt(u16, mutated, 12, 0xFFFF);
    switch (try inspectRequestHeader(mutated[0..header_size])) {
        .accepted => return error.ExpectedRejectedHeader,
        .rejected => |rejection| {
            try testing.expectEqual(
                @as(u64, 0x1122_3344_5566_7788),
                rejection.request_id,
            );
            try testing.expectEqual(Status.invalid_request, rejection.status);
            try testing.expectEqual(error.UnknownAction, rejection.reason);
        },
    }
    try expectRequestDecodeError(error.UnknownAction, mutated);
    @memcpy(mutated, valid);
    setIntAt(u16, mutated, 12, @intFromEnum(ActionTag.toggle_quick_terminal));
    try expectRequestDecodeError(error.InvalidPayloadSize, mutated);

    // Version is inspected after the stable nonzero correlation ID but before
    // any V1-only header-size, tag, flag, payload-size, or reserved rule. This
    // frame must remain incompatible rather than malformed.
    var incompatible: [header_size]u8 = undefined;
    @memcpy(&incompatible, valid[0..header_size]);
    setIntAt(u16, &incompatible, 8, version + 1);
    setIntAt(u16, &incompatible, 10, 0);
    setIntAt(u16, &incompatible, 12, 0xFFFF);
    setIntAt(u16, &incompatible, 14, 0xFFFF);
    setIntAt(u32, &incompatible, 16, std.math.maxInt(u32));
    setIntAt(u32, &incompatible, 28, std.math.maxInt(u32));
    switch (try inspectRequestHeader(&incompatible)) {
        .accepted => return error.ExpectedRejectedHeader,
        .rejected => |rejection| {
            try testing.expectEqual(
                @as(u64, 0x1122_3344_5566_7788),
                rejection.request_id,
            );
            try testing.expectEqual(Status.incompatible, rejection.status);
            try testing.expectEqual(
                error.IncompatibleVersion,
                rejection.reason,
            );
        },
    }
    try expectRequestDecodeError(error.IncompatibleVersion, &incompatible);

    const response = try encodeResponse(.{
        .status = .performed,
        .request_id = 99,
    });
    for (0..response.len) |length|
        try testing.expectError(
            error.Truncated,
            decodeResponse(response[0..length], 99),
        );
    var bad_response = response;
    bad_response[0] = 'X';
    try testing.expectError(error.InvalidMagic, decodeResponse(&bad_response, 99));
    bad_response = response;
    setIntAt(u16, &bad_response, 8, version + 1);
    try testing.expectError(
        error.IncompatibleVersion,
        decodeResponse(&bad_response, 99),
    );
    bad_response = response;
    setIntAt(u16, &bad_response, 10, 31);
    try testing.expectError(
        error.InvalidHeaderSize,
        decodeResponse(&bad_response, 99),
    );
    bad_response = response;
    setIntAt(u16, &bad_response, 12, 0xFFFF);
    try testing.expectError(error.UnknownStatus, decodeResponse(&bad_response, 99));
    bad_response = response;
    setIntAt(u16, &bad_response, 14, 1);
    try testing.expectError(error.InvalidFlags, decodeResponse(&bad_response, 99));
    bad_response = response;
    setIntAt(u32, &bad_response, 16, 1);
    try testing.expectError(
        error.InvalidPayloadSize,
        decodeResponse(&bad_response, 99),
    );
    bad_response = response;
    setIntAt(u64, &bad_response, 20, 0);
    try testing.expectError(
        error.InvalidRequestId,
        decodeResponse(&bad_response, 99),
    );
    bad_response = response;
    setIntAt(u32, &bad_response, 28, 1);
    try testing.expectError(
        error.InvalidReserved,
        decodeResponse(&bad_response, 99),
    );
    try testing.expectError(error.RequestIdMismatch, decodeResponse(&response, 100));
    try testing.expectError(
        error.InvalidRequestId,
        encodeResponse(.{ .status = .performed, .request_id = 0 }),
    );

    var trailing_response: [header_size + 1]u8 = undefined;
    @memcpy(trailing_response[0..header_size], &response);
    trailing_response[header_size] = 0;
    try testing.expectError(
        error.TrailingData,
        decodeResponse(&trailing_response, 99),
    );
}

test "Win32 IPC protocol rejects invalid text lengths trailing data and overflow" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const base = try encodeRequest(alloc, .{
        .request_id = 77,
        .action = .{ .new_window = &.{"abc"} },
    });
    defer alloc.free(base);
    try testing.expectEqual(@as(usize, header_size + 4 + 4 + 3), base.len);
    for (0..base.len) |length|
        try expectRequestDecodeError(error.Truncated, base[0..length]);

    var mutated = try alloc.dupe(u8, base);
    defer alloc.free(mutated);
    mutated[header_size + 8] = 0;
    try expectRequestDecodeError(error.EmbeddedNul, mutated);
    @memcpy(mutated, base);
    mutated[header_size + 8] = 0xFF;
    try expectRequestDecodeError(error.InvalidUtf8, mutated);
    @memcpy(mutated, base);
    setIntAt(u32, mutated, header_size, 0);
    try expectRequestDecodeError(error.EmptyArguments, mutated);
    @memcpy(mutated, base);
    setIntAt(u32, mutated, header_size, max_argument_count + 1);
    try expectRequestDecodeError(error.TooManyArguments, mutated);
    @memcpy(mutated, base);
    setIntAt(u32, mutated, header_size, std.math.maxInt(u32) - 1);
    try expectRequestDecodeError(error.TooManyArguments, mutated);
    @memcpy(mutated, base);
    setIntAt(u32, mutated, header_size + 4, max_argument_size + 1);
    try expectRequestDecodeError(error.ArgumentTooLarge, mutated);
    @memcpy(mutated, base);
    setIntAt(u32, mutated, header_size + 4, std.math.maxInt(u32));
    try expectRequestDecodeError(error.ArgumentTooLarge, mutated);
    @memcpy(mutated, base);
    setIntAt(u32, mutated, header_size + 4, 4);
    try expectRequestDecodeError(error.Truncated, mutated);
    @memcpy(mutated, base);
    setIntAt(u32, mutated, header_size + 4, 1);
    mutated[header_size + 8] = 0xC2;
    setIntAt(u32, mutated, 16, 9);
    try expectRequestDecodeError(
        error.InvalidUtf8,
        mutated[0 .. header_size + 9],
    );

    const payload_trailing = try alloc.alloc(u8, base.len + 1);
    defer alloc.free(payload_trailing);
    @memcpy(payload_trailing[0..base.len], base);
    payload_trailing[base.len] = 0xAA;
    setIntAt(u32, payload_trailing, 16, 12);
    try expectRequestDecodeError(error.TrailingData, payload_trailing);

    const null_frame = try encodeRequest(alloc, .{
        .request_id = 78,
        .action = .{ .new_window = null },
    });
    defer alloc.free(null_frame);
    const null_trailing = try alloc.alloc(u8, null_frame.len + 1);
    defer alloc.free(null_trailing);
    @memcpy(null_trailing[0..null_frame.len], null_frame);
    null_trailing[null_frame.len] = 0xAA;
    setIntAt(u32, null_trailing, 16, 5);
    try expectRequestDecodeError(error.TrailingData, null_trailing);

    const zero_argument_frame = try encodeRequest(alloc, .{
        .request_id = 79,
        .action = .{ .new_window = &.{""} },
    });
    defer alloc.free(zero_argument_frame);
    var zero_argument = try decodeRequest(alloc, zero_argument_frame);
    defer zero_argument.deinit();
    try testing.expectEqual(@as(usize, 0), zero_argument.action.new_window.?[0].len);

    var impossible_size: [header_size]u8 = undefined;
    @memcpy(&impossible_size, null_frame[0..header_size]);
    setIntAt(u32, &impossible_size, 16, std.math.maxInt(u32));
    try expectRequestDecodeError(error.FrameTooLarge, &impossible_size);
    try testing.expectError(
        error.Overflow,
        checkedAdd(std.math.maxInt(usize), 1),
    );

    try testing.expectError(error.InvalidRequestId, encodeRequest(alloc, .{
        .request_id = 0,
        .action = .{ .new_window = null },
    }));
    try testing.expectError(error.EmbeddedNul, encodeRequest(alloc, .{
        .request_id = 80,
        .action = .{ .new_window = &.{"embedded\x00nul"} },
    }));
    try testing.expectError(error.InvalidUtf8, encodeRequest(alloc, .{
        .request_id = 81,
        .action = .{ .new_window = &.{"\xFF"} },
    }));
}

test "Win32 IPC protocol allocation failures leave no partial owned request" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const arguments = [_][]const u8{
        "first",
        "",
        "C:\\Program Files\\Ghostty",
        "Unicode 日本語 🚀",
    };
    const frame = try encodeRequest(alloc, .{
        .request_id = 123,
        .action = .{ .new_window = &arguments },
    });
    defer alloc.free(frame);

    const DecodeHarness = struct {
        fn run(test_alloc: std.mem.Allocator, bytes: []const u8) !void {
            var request = try decodeRequest(test_alloc, bytes);
            defer request.deinit();
            try std.testing.expectEqual(@as(u64, 123), request.request_id);
            try std.testing.expectEqual(
                @as(usize, 4),
                request.action.new_window.?.len,
            );
        }
    };
    try testing.checkAllAllocationFailures(alloc, DecodeHarness.run, .{frame});

    const EncodeHarness = struct {
        fn run(test_alloc: std.mem.Allocator, values: []const []const u8) !void {
            const encoded = try encodeRequest(test_alloc, .{
                .request_id = 124,
                .action = .{ .new_window = values },
            });
            defer test_alloc.free(encoded);
            try std.testing.expect(encoded.len > header_size);
        }
    };
    try testing.checkAllAllocationFailures(alloc, EncodeHarness.run, .{&arguments});

    // Invalid payload validation occurs before the first decoded allocation.
    var malformed = try alloc.dupe(u8, frame);
    defer alloc.free(malformed);
    malformed[header_size + 8] = 0;
    var failing = testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try testing.expectError(
        error.EmbeddedNul,
        decodeRequest(failing.allocator(), malformed),
    );
}
