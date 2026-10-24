//! Value-only editor state intended for the before/after boundaries of a history
//! transaction. Owns no memory and requires no cleanup. Text, register contents,
//! dirty/revision state, status, and scroll position are deliberately not captured.

// ---------------------------------------------------------------------------
// Imports and module aliases
// ---------------------------------------------------------------------------

const Mode = @import("Mode.zig").Mode;
const Selection = @import("Selection.zig");

/// Inclusive selection with its original anchor/head direction intact.
sel: Selection,
/// Preferred byte column for subsequent vertical movement.
goal_col: usize,
/// Captured mode; transaction policy determines which mode to capture/restore.
mode: Mode,
