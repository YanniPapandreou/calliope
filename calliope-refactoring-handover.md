# Calliope iterative refactoring handover

Updated: 13 October 2026.

## Working agreement

The user is writing the code and wants step-by-step guidance. Give one small concrete task at a time, explain its purpose, and review their changes before proceeding. Use hints rather than complete code; provide a signature or full test only when requested. Do not make source changes on their behalf unless explicitly asked. This documentation update was explicitly requested.

When the user says a step is done, inspect the local source and run `zig build test`. Report actual results, then give the next manageable task. Explain Zig ownership/types in plain language; the user has Rust intuition. They have asked about byte columns, `goal_col`, slices versus pointers, error-union `if`, and `defer` versus `errdefer`.

## Environment and latest verification

- Workspace: `/Users/yanni/projects/calliope`.
- Supported/installed Zig: 0.16.0. Local vaxis dependency: `../libvaxis`.
- Latest `zig build test`: passed on 13 October 2026 after checking the current `insertTypedText` source.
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

## Immediate next task: atomic pairing

The user is restructuring `insertTypedText`. Current source:

1. Calls `autoPairClosing(text)` before mutation, inspecting original neighbors.
2. If no closer, calls `insertBytes(text)` and returns.
3. Otherwise calls `insertBytes(text)` for the opener.
4. Saves cursor and whether the selection is collapsed after opener insertion.
5. Inserts closer with another `insertBytes` call.
6. Restores cursor between pair, restores anchor for a collapsed selection, and updates goal.

An intermediate change accidentally omitted step 3, causing five pairing tests to fail. The opener call is now restored and the suite passes. Do not present that fix as still outstanding.

Pairing still uses two committed edits and is not atomic as a command. Next guidance should help build opener+closer bytes before mutation, insert them in one `applyEdit`, and reproduce the current selection/cursor policy. Inspect `autoPairClosing` before choosing how to construct the payload: pairable input constraints should determine whether a stack array is sufficient. Preserve multi-byte text handling for unpaired input.

Selection reasoning for the paired branch:

- Capture original insertion position, original anchor, and whether original anchor equals head before mutation.
- Map the original anchor through the complete pair insertion using existing insertion affinity.
- Set head to immediately after the opener, not after the closer.
- For an originally collapsed selection, set anchor to that same cursor position.
- Set `goal_col` to cursor column, and retain mode.
- Publish selection changes only after the one edit succeeds.
- Keep neighbor decisions before any edit; do not recalculate pairing from modified text.

Use existing pairing/integration tests first, then add allocation-failure coverage showing that opener, closer, selection, mode, goal, and dirty state remain unchanged on failure. Full pair insertion must be one edit before migrating backspace.

## Performance decision

The user observed noticeably slower typing when editing `src/Editor.zig` after migrating `insertBytes`. Full-buffer rebuilding on each keypress was the evident source of extra work, though no profiling was performed. We inserted the single-line staged fast path before continuing migration. It avoids rebuilding unrelated lines but still allocates/copies the entire edited line. Multiline fallback remains expensive. No post-change user latency result is recorded.

Keep the atomic contract and tests while optimizing storage underneath it; future affected-line staging or a rope/piece table should not alter command semantics. Do not route typing back around `applyEdit` to address latency.

## Remaining roadmap and cautions

- Complete a documented whole-repository mutation inventory; the initial search is not final acceptance.
- Atomic pairing, then backspace including empty pairs and half-open conversion.
- Delete/yank/change-selection, paste with counts, register replacement, open above/below, and fallible replace-key handling.
- Preserve inclusive directional UI selections; edits alone use half-open ranges. EOF is valid, and an empty edit must not mark dirty.
- Add richer edit results/position mapping as needed; the current `!Pos` wrapper is intentionally an initial stage.
- Compound commands must stage register/editor/history state too; an atomic Buffer edit alone does not make multiple edits atomic.
- Legacy direct mutators and loading remain unsafe on some allocation failures. Undo/history, transaction grouping, revision-based dirty state, typed command dispatch, configurable bindings, and storage migration are not implemented.
- Do not add history until all user mutations cross the edit boundary and bypasses are audited.
- Borrowed slices point into storage; do not access them after successful replacement frees that storage. The alias test passes because replacement bytes are copied before publication.

## Suggested opening after handover

Confirm that pairing tests now pass with the restored opener insertion. Explain that the next change combines two edits into one, then give a small task for constructing the paired payload before tackling cursor/anchor updates. Continue with hints and reviews, not a full replacement implementation.
