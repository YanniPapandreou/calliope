/// Primary editing modes and temporary goto, command or replace modes.
pub const Mode = enum {
    /// Plain motions collapse the selection; changes act on selected text.
    normal,
    /// Typed text is inserted at the selection head.
    insert,
    /// Motions extend the selection from its anchor.
    select,
    /// Temporary goto mode entered from normal mode.
    goto, // minor mode entered by pressing `g` in normal mode
    /// Temporary goto mode that extends a select-mode range.
    goto_extend, // minor mode entered by pressing `g` in select mode
    /// Command-line mode entered from normal mode.
    command, // entered with `:` in normal mode
    /// Command-line mode entered from select mode.
    command_extend, // entered with `:` in select mode
    replace, // temporary replace-mode entered from normal mode when pressing `r`

    /// Return the short mode label displayed in the status bar.
    pub fn label(self: Mode) []const u8 {
        return switch (self) {
            .normal => "NOR",
            .insert => "INS",
            .select => "SEL",
            // TODO: should goto and goto_extend be both displayed as NOR?
            .goto => "GOTO",
            .goto_extend => "GOTO_EXT",
            .command => "CMD",
            .command_extend => "CMD",
            .replace => "REPLACE",
        };
    }
};
