//! A zero-based row and byte-column position, not a display or grapheme position.
//! A column equal to the line length addresses an implicit newline on nonfinal
//! lines, or EOF on the final line. Both are valid edit boundaries.

const Pos = @This();

/// Zero-based line index.
row: usize = 0,
/// Zero-based byte offset within the row, including its line-end boundary.
col: usize = 0,

/// Compare positions in buffer order, first by row and then by column.
pub fn lessThan(a: Pos, b: Pos) bool {
    if (a.row != b.row) return a.row < b.row;
    return a.col < b.col;
}

/// Report whether both row and column are equal.
pub fn eql(a: Pos, b: Pos) bool {
    return a.row == b.row and a.col == b.col;
}
