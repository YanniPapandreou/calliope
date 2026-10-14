# Calliope iterative refactoring handover

Updated: 14 October 2026.

## Working agreement

The user is writing the code and wants step-by-step guidance. Give one small concrete task at a time, explain its purpose, and review their changes before proceeding. Use hints rather than complete code; provide a signature or full test only when requested. Do not make source changes on their behalf unless explicitly asked. This documentation update was explicitly requested.

When the user says a step is done, inspect the local source and run `zig build test`. Report actual results, then give the next manageable task. Explain Zig ownership/types in plain language; the user has Rust intuition. They have asked about byte columns, `goal_col`, slices versus pointers, error-union `if`, and `defer` versus `errdefer`.

## Environment and latest verification

- Workspace: `/Users/yanni/projects/calliope`.
- Supported/installed Zig: 0.16.0. Local vaxis dependency: `../libvaxis`.
- Latest `zig build test`: passed on 14 October 2026 after checking the current `insertTypedText` source.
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

## Immediate next task: migrate backspace

This task has been described to the user, but current source still calls `buffer.deleteRange` in `backspace`; no backspace migration has been made yet.

Give hints for this small change:

- `prev` is the deletion start.
- `backspaceEnd(prev, head)` currently returns an inclusive endpoint: `prev` for ordinary deletion, `head` for an empty matching pair.
- `after_deleted = buffer.posForwardOrEnd(end)` already converts it to an exclusive endpoint before mutation.
- Replace only the direct deletion call with `applyEdit(prev, after_deleted, "")`; discard its returned `Pos` with `_ = try ...`.
- Keep `backspaceEnd` unchanged initially, plus the beginning-of-buffer early return and existing anchor/head/goal updates after success.
- Run existing tests, then add a direct pair-backspace allocation-failure loop to check text and complete editor-state preservation.

Ordinary backspace uses `[prev, head)`; empty matching pairs use `[prev, forward(head))`. Compute boundaries against original storage. Once this migration and tests pass, reassess whether to change the helper to return a half-open endpoint directly, without conflating that cleanup with the first migration.

## Performance decision

The user observed noticeably slower typing when editing `src/Editor.zig` after migrating `insertBytes`. Full-buffer rebuilding on each keypress was the evident source of extra work, though no profiling was performed. We inserted the single-line staged fast path before continuing migration. It avoids rebuilding unrelated lines but still allocates/copies the entire edited line. Multiline fallback remains expensive. No post-change user latency result is recorded.

Keep the atomic contract and tests while optimizing storage underneath it; future affected-line staging or a rope/piece table should not alter command semantics. Do not route typing back around `applyEdit` to address latency.

## Remaining roadmap and cautions

- Complete a documented whole-repository mutation inventory; the initial search is not final acceptance.
- Atomic pairing is complete. Next is backspace including empty pairs and half-open conversion.
- Delete/yank/change-selection, paste with counts, register replacement, open above/below, and fallible replace-key handling.
- Preserve inclusive directional UI selections; edits alone use half-open ranges. EOF is valid, and an empty edit must not mark dirty.
- Add richer edit results/position mapping as needed; the current `!Pos` wrapper is intentionally an initial stage.
- Compound commands must stage register/editor/history state too; an atomic Buffer edit alone does not make multiple edits atomic.
- Legacy direct mutators and loading remain unsafe on some allocation failures. Undo/history, transaction grouping, revision-based dirty state, typed command dispatch, configurable bindings, and storage migration are not implemented.
- Do not add history until all user mutations cross the edit boundary and bypasses are audited.
- Borrowed slices point into storage; do not access them after successful replacement frees that storage. The alias test passes because replacement bytes are copied before publication.

## Continuing on another computer

Carry the current source changes and both Markdown files to the other computer through the user's normal Git workflow. This session did not commit or push changes. The handover is documentation, not a substitute for the actual source changes. Use relative repository paths on the new machine; the workspace path above is specific to this computer.

Install/use Zig 0.16.0 and ensure the sibling `../libvaxis` dependency exists at a compatible revision (see `build.zig.zon`). Do not assume local caches or generated files transfer. Run `zig build test` on arrival before continuing; inspect the current `backspace` implementation in case additional work has happened since this snapshot.

## Suggested opening after handover

Atomic pairing and its failure test are complete and the suite passed on 14 October 2026. The next task is migrating `backspace` through `applyEdit` using the already computed `after_deleted` boundary. Offer that small change with hints, review it, then guide the pair-deletion failure test. Continue with one task at a time and no full implementation unless requested.
