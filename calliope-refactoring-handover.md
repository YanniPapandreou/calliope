# Calliope iterative refactoring handover

Updated: 17 October 2026.

## Working agreement

The user is writing the code and wants step-by-step guidance. Give one small concrete task at a time, explain its purpose, and review their changes before proceeding. Latest preference (17 October): explain the next migration briefly with fewer hints; the user will ask for more detail when needed. Do not proactively provide implementation recipes. Provide a signature or full test only when requested. Do not make source changes on their behalf unless explicitly asked. This documentation update was explicitly requested.

When the user says a step is done, inspect the local source and run `zig build test`. Report actual results, then give the next manageable task. Explain Zig ownership/types in plain language; the user has Rust intuition. They have asked about byte columns, `goal_col`, slices versus pointers, error-union `if`, and `defer` versus `errdefer`.

## Environment and latest verification

- Workspace: `/Users/yanni/projects/calliope`.
- Supported/installed Zig: 0.16.0. Local vaxis dependency: `../libvaxis`.
- Latest `zig build test`: passed on 17 October 2026 after reviewing `changeSelection` and both `c` bindings.
- Some test runs required sandbox approval for Zig's toolchain/global cache. If that recurs, request tool escalation rather than treating permissions as a code failure.
- At handover inspection, `src/Editor.zig` had local modifications and `test_input.txt` was untracked. Earlier buffer work is present in the current source despite not appearing as a working-tree diff. Do not reset or overwrite user changes, or assume all session work is uncommitted.
- Main design and progress: [calliope-refactoring-guide.md](calliope-refactoring-guide.md).

## Completed implementation

### Buffer

- `isValidPos` checks row first, then `col <= lineLen(row)`.
- `validateRange` rejects invalid/reversed positions; equal endpoints are valid.
- `sliceRange` validates and returns allocator-owned exact `[start,end)` bytes. Same-row slicing duplicates the substring. Multiline copying appends first-line suffix, full intermediate lines, final-line prefix, and newlines only where `row < end.row`.
- `replaceRange` returns `!Pos`, validates before the empty-edit no-op, and stages all allocations before publication.
- Single-row/no-newline fast path builds a temporary `Line` from original prefix + replacement + original suffix. It uses ordinary `defer`, swaps the line into `self.lines.items[start.row]`, marks dirty, and returns `(start.row, start.col + text.len)`. Deferred cleanup frees the old line after success, or staged bytes after failure.
- Multiline fallback obtains exact prefix/suffix slices, builds a temporary Buffer using `insertText`, saves the endpoint after replacement insertion, appends suffix, then swaps only line storage. Path stays with the original buffer; temporary-buffer cleanup frees the old lines.
- No use of the illustrative half-open-to-inclusive deletion adapter in production.
- `copyRange` remains inclusive, clamps/normalizes positions, and retains synthetic EOF-newline behavior. Variable renames did not change its semantics. Reuse of `sliceRange` can be considered later after yank policy is made explicit.

Tests cover validation across rows; exact slices, empty lines and trailing newlines; no-op/invalid replacement state; insertion/deletion/replacement; newline-only deletion; multiline replacement; entire document deletion leaving one empty line; path preservation; borrowed replacement text; and allocation failure loops for representative single-line and multiline replacements. Failure loops use a fresh failing allocator/buffer per offset, set `fail_index = alloc_index + offset` after setup, verify unchanged state on OOM, and stop after verifying success. They do not cover every resize/remap failure or every input family.

### Editor

- Private `applyEdit(start, end, text) !Pos` delegates to `Buffer.replaceRange`; selection/mode/goal are caller-owned policy. No history or mapping object yet.
- `insertBytes` calls `applyEdit(start, start, text)`, then remaps anchor with `posAfterInsertion`, assigns head to inserted endpoint, and updates `goal_col`.
- Direct tests protect reversed-selection insertion, multiline insertion, collapsed selection, unchanged state on allocation failure, and `applyEdit` leaving selection/mode/goal untouched. Existing keypress integration tests are retained.
- `goal_col` remembers the desired byte column during vertical movement across short lines. Typing establishes a new goal at the resulting cursor column.

## Completed on 14 October: atomic pairing

`insertTypedText` now:

1. Calls `autoPairClosing(text)` before mutation, inspecting original neighbors.
2. If no closer, calls `insertBytes(text)` and returns; multi-byte unpaired text still follows this path.
3. For a closer, constructs `[2]u8{ text[0], byte }`. This is safe because `autoPairClosing` returns null unless `text.len == 1`.
4. Captures original head as `start`, original collapsed state, and desired cursor `(start.row, start.col + 1)`.
5. Calls `applyEdit(start, start, &to_insert)` once, inserting both bytes atomically.
6. Remaps the original anchor through the complete insertion with `posAfterInsertion`, sets head to desired cursor, sets anchor there too if originally collapsed, and updates `goal_col`.

No selection update occurs before successful mutation. Existing pairing and integration tests pass.

New tests immediately after `insertTypedText`:

- `insertTypedText preserves a reversed selection when inserting an auto-pair`: starts with `" abc"`, insert mode, anchor `(0,3)` and head `(0,0)`, clean state. Inserting `"("` yields `"() abc"`, anchor `(0,5)`, head `(0,1)`, goal 1, unchanged mode, dirty state true.
- `insertTypedText preserves editor state at every auto-pair allocation failure`: fresh failing allocator and explicit Editor setup per offset, same text/selection, goal 0. `if (editor.insertTypedText("(")) |_|` discards the successful void payload. Each OOM preserves text, selection, mode, goal, and clean state; successful attempt verifies the resulting pair state and ends the loop. Unexpected errors propagate.

Historical missing-opener regression was fixed before this stage; neither that fix nor combining the pair remains outstanding.

## Completed on 17 October: backspace, deletion, change command

- `backspace` uses `_ = try self.applyEdit(prev, after_deleted, "")`. The inclusive `backspaceEnd` helper is unchanged; `posForwardOrEnd(end)` converts before mutation. Existing anchor mapping, head/goal updates, and beginning-of-buffer no-op remain.
- Pair-backspace failure test now starts with `"a()b"`, collapsed at column 2, goal 2, clean insert-mode buffer. On success it checks `"ab"`, collapsed selection/goal at 1, unchanged mode, and dirty state. On OOM it checks all original state. An earlier `"()"` input caused no allocations during deletion and therefore never exercised failures; that test weakness has been corrected.
- `deleteSelection` calculates `start = sel.min()` and exclusive `end = posForwardOrEnd(sel.max())`. It creates an empty temporary register list with deferred cleanup. When `yank_first`, `copyRange` allocates the inclusive yank bytes, an inner defer frees that slice, and the bytes are appended to the temporary list before the edit. After successful `applyEdit`, it swaps the entire `std.ArrayList(u8)` with `self.register` and calls `moveTo(start, false)`.
- Swap pointer/length/capacity together: do not swap only `.items`. The latter was an intermediate mistake and is fixed. Likewise, an earlier unconditional free of an undefined slice on `yank_first == false` was fixed by scoped slice cleanup and the temporary list.
- `deleteSelection preserves editor and register state at every allocation failure` tests `"hello"` with reversed inclusive selection anchor 3/head 1, select mode, goal 1, clean buffer, and a roughly 100-byte original register constant. On success it checks `"ho"`, register `"ell"`, collapsed column 1, same mode, goal 1, dirty state. OOM preserves all original state including the long register value. Fresh allocator/editor per offset; unexpected errors propagate.
- `changeSelection` now calls `try deleteSelection(true)` then `enterInsert()`. Normal and select `c` bindings both call this method. Behavior matches the extracted code and mode changes only after success. No dedicated new change-command test was added; suite passes.

## Immediate next task: paste

The user is pausing here. On resume, inspect current source, run the tests, and briefly describe the paste migration without detailed hints unless asked.

Migrate both normal/select branches of `paste` through `applyEdit`, including counts. A counted paste must be one atomic operation with overflow checks and all preparation before publication. Preserve repeated-insertion order, inserted-text selection in normal mode, original-text selection remapping in select mode, existing mode transitions, and unchanged register contents. The paste migration has been proposed but not started.

Existing paste/count/directional selection integration tests should remain. Add focused command/failure coverage appropriate to the implementation. `replaceSelectionWithRegister` still uses a composite operation and is a later migration, even though its deletion component now crosses `applyEdit`.

## Performance decision

The user observed noticeably slower typing when editing `src/Editor.zig` after migrating `insertBytes`. Full-buffer rebuilding on each keypress was the evident source of extra work, though no profiling was performed. We inserted the single-line staged fast path before continuing migration. It avoids rebuilding unrelated lines but still allocates/copies the entire edited line. Multiline fallback remains expensive. No post-change user latency result is recorded.

Keep the atomic contract and tests while optimizing storage underneath it; future affected-line staging or a rope/piece table should not alter command semantics. Do not route typing back around `applyEdit` to address latency.

## Remaining roadmap and cautions

- Complete a documented whole-repository mutation inventory; the initial search is not final acceptance.
- Atomic pairing, backspace, deleteSelection, and changeSelection extraction are complete. Next is counted paste in both modes.
- Delete/yank/change-selection, paste with counts, register replacement, open above/below, and fallible replace-key handling.
- Preserve inclusive directional UI selections; edits alone use half-open ranges. EOF is valid, and an empty edit must not mark dirty.
- Add richer edit results/position mapping as needed; the current `!Pos` wrapper is intentionally an initial stage.
- Compound commands must stage register/editor/history state too; an atomic Buffer edit alone does not make multiple edits atomic.
- Legacy direct mutators and loading remain unsafe on some allocation failures. Undo/history, transaction grouping, revision-based dirty state, typed command dispatch, configurable bindings, and storage migration are not implemented.
- Do not add history until all user mutations cross the edit boundary and bypasses are audited.
- Borrowed slices point into storage; do not access them after successful replacement frees that storage. The alias test passes because replacement bytes are copied before publication.

## Continuing on another computer

Carry the current source changes and both Markdown files to the other computer through the user's normal Git workflow. This session did not commit or push changes. The handover is documentation, not a substitute for the actual source changes. Use relative repository paths on the new machine; the workspace path above is specific to this computer.

Install/use Zig 0.16.0 and ensure the sibling `../libvaxis` dependency exists at a compatible revision (see `build.zig.zon`). Do not assume local caches or generated files transfer. Run `zig build test` on arrival before continuing; inspect current source in case additional work has happened since this snapshot.

## Suggested opening after handover

The user paused after completing change-command extraction. Latest reviewed tests passed on 17 October 2026. Next is paste through `applyEdit`, with counted paste atomic and current selection/mode/register behavior preserved. Give the migration goal briefly and let the user attempt it; offer more hints only if requested.
