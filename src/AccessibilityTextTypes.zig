//! Pointer-free terminal text types shared by core and platform providers.
//!
//! This module intentionally has no terminal-page or platform dependencies.

pub const Point = struct {
    row: u32,
    column: u32,
};

pub const ActiveEnd = enum {
    start,
    end,
};

pub const Selection = struct {
    /// Inclusive terminal-cell endpoints in original gesture order.
    start: Point,
    end: Point,
    active_end: ActiveEnd = .end,
    rectangle: bool = false,
};

pub const PointRange = struct {
    start: Point,
    end: Point,
};

pub const Affinity = enum {
    leading,
    trailing,
};

pub const Caret = struct {
    row: u32,
    column: u32,
    affinity: Affinity = .leading,
};

pub const RowRange = struct {
    first: u32,
    last: u32,
};

pub const Row = struct {
    columns: u32,
    wrap: bool = false,
};

pub const Cell = struct {
    text_start: u32,
    text_len: u32,
    row: u32,
    column: u32,
    width: u16 = 1,
    word_boundary: bool = false,

    pub fn text(self: Cell, utf8: []const u8) []const u8 {
        return utf8[self.text_start..][0..self.text_len];
    }
};
