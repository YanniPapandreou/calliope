# Calliope iterative refactoring handover

Updated: 9 December 2026.

## Working agreement

The user is writing the code and wants step-by-step guidance. Give one small concrete task at a time, explain its purpose, and review their changes before proceeding. Latest preference (17 October): explain the next migration briefly with fewer hints; the user will ask for more detail when needed. Do not proactively provide implementation recipes. Provide a signature or full test only when requested. Do not make source changes on their behalf unless explicitly asked. This documentation update was explicitly requested.

When the user says a step is done, inspect the local source and run `zig build test`. Report actual results, then give the next manageable task. Explain Zig ownership/types in plain language; the user has Rust intuition. They have asked about byte columns, `goal_col`, slices versus pointers, error-union `if`, and `defer` versus `errdefer`.

## Environment and latest verification

- Workspace: `/Users/yanni/projects/calliope`.
- Supported/installed Zig: 0.16.0. Local vaxis dependency: `../libvaxis`.
- Latest `zig build test`: passed on 9 December 2026 after selection-deletion and change-snapshot History recording. Full build last verified during the AutoPair/initial Motions extractions; latest test-only migrations were checked with zig build test.
- Some test runs required sandbox approval for Zig's toolchain/global cache. If that recurs, request tool escalation rather than treating permissions as a code failure.
- At latest inspection, only `test_input.txt` was untracked before these documentation edits. Current source changes appear in the checkout without a working-tree diff; do not assume they are uncommitted or that they have been pushed. Do not reset user changes.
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

- Private `applyEdit(start, end, text) !EditResult` delegates to `Buffer.replaceRange`; EditResult now includes start/old_end/inserted_end and mapPos. Selection/mode/goal remain caller-owned policy. No live history recording yet.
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

## Completed since 17 October: remaining user edits and audit

- Paste: checked size multiplication, exact capacity reservation, repeated payload via `appendSliceAssumeCapacity`, one `applyEdit`, then mode-specific selection and goal updates. Direct paste retains its input mode; existing key handlers retain mode transitions. Added counted multiline allocation-failure test for normal/select and before/after, and overflow-state test.
- Register replacement: empty register early return intentionally changes original behavior to a complete no-op. Otherwise one `applyEdit` replaces inclusive selection converted to half-open. Anchor is reset to start, head to predecessor of inserted endpoint, direction restored with swap, mode becomes normal, goal follows head. Tests include existing both-mode/direction integration, empty-register no-op, and allocation failures with register preservation. An intermediate test accidentally called backspace and was corrected.
- Opening: count newline bytes allocated and filled before a single `applyEdit`. `openBelow` inserts at the maximum selection row's end and finishes at inserted endpoint. `openAbove` inserts at minimum row column zero and finishes at first new blank row. This intentionally makes multiline operation independent of selection direction. New tests check all lines and editor state for both directions; failure-offset test covers count 3 above/below, preserving register too.
- Replace mode: `replaceKey` returns `!void`; dispatch uses `try`. Escape exits to normal. Other inputs outside printable ASCII 0x20..0x7e return without mutation or leaving replace mode; Unicode support deferred. It copies exact `[min, posForwardOrEnd(max))` bytes, rewrites non-newlines, applies one edit if any non-newline bytes exist, then enters normal. Selection and goal remain unchanged. Tests cover multiline forward/reverse selection, newline-only/EOF-only clean behavior, Enter/Tab/left/non-ASCII ignored inputs, and multiline allocation-failure state preservation. Newline-only fix skips `applyEdit`; allocation for slicing may still fail before mode exit. Replacing a character with the same byte can still mark dirty; general equal-content no-op detection is not implemented.
- User requested some full tests/code explicitly; those were added by the assistant. Default preference remains brief migration goals and hints only on request.

### Mutation audit result

Searched all project-owned Zig source/build files and mutation references, excluding vendored dependencies and generated/cache files. All user mutations route through `Editor.applyEdit`, whose only production buffer replacement call is `Buffer.replaceRange`. No direct writes to line storage outside Buffer. `main.zig` and `build.zig` do not mutate document storage.

Remaining insertion helpers: `insertText` is used by the temporary Buffer inside multiline replacement and by tests/test helper `initTestEditor`; it calls `splitLine`/`insertSlice` internally. Direct writes/swaps are Buffer storage implementation, initialization/deinitialization, or `loadFile`. Read-only `line()` returns `[]const u8`.

Unused `replaceText` and legacy `deleteRange` (previously called only by four Buffer tests) were removed by the user. Current source confirms neither function remains. Tests pass after removal. Earlier handover references to retaining these methods are historical.

This audit confirms the edit boundary, not all error-safety properties. Loading is now staged as described below. Standalone `yankQuiet` still clears then appends the register (not text editing; separate register error-safety work).

## Completed on 19 October: failure-atomic Buffer loading

`loadFile` keeps file reading and parsing behavior but builds `temp_lines` instead of mutating `self.lines`. A defer deinitializes every contained Line, then the outer ArrayList. Each line under construction has its own loop-scoped errdefer until appended. It prepares `var temp_path: ?[]const u8 = try alloc.dupe(u8, path)` and optional deferred cleanup before publication. It swaps whole line lists and whole optional paths, then sets `modified = false`. No explicit pre-swap freeing/clearing remains and no allocation follows the first swap. This preserves old state on failure and frees old storage on success.

The user wrote the implementation. Explained implicit `[]u8` to `[]const u8` and optional coercions, whole optional-path swapping, and nested line-list cleanup. Earlier path-after-line-swap bug was corrected; it is not outstanding.

Assistant added, at explicit request, `loadFile preserves text path and dirty state at every allocation failure`. A temporary real file contains `a\tb\r\n\tsecond\n\n`; expected stored lines are `"a   b"`, `"    second"`, `""`, `""`. Each failure offset gets a fresh failing allocator and Buffer initialized with `"original\ndocument"`, owned path `"old-file.txt"`, dirty state true. Failure preserves all original state; success installs the new path and clean state. Temporary-file/path setup is outside injected allocations. Existing load/save trailing-newline tests remain. Full suite passed after adding this test; no implementation changes were made while adding it.

## Completed on 22 October: loading boundaries, Editor.open, EditResult

- Missing-file test uses a nonexistent file inside a temporary directory and `expectError(FileNotFound, ...)`, then checks unchanged text, owned path, and clean state. The previous use of a checkout-relative filename/unreachable was corrected.
- Borrowed-path reload test creates a real temporary file, loads it, modifies buffer text, then calls `loadFile(io, buf.path.?)`. It verifies restoration of on-disk text, path, and clean state. Filename mismatch in initial setup was fixed.
- `Editor.open` now stages a fresh temporary Buffer and temporary status ArrayList. It attempts load on temporary storage; FileNotFound sets its path and an is_new_file flag. After catch, each branch prepares the appropriate existing message (`lines` or `[new file]`). Both branches reach shared swaps of whole Buffer and whole status list. Defers clean staged state on failure or old state on success. No fallible operation follows publication. It currently allocPrints then appends/copies; formatting directly into temporary status was suggested as optional simplification, not required.
- Assistant added two tests at explicit request: `open existing file preserves buffer path and status at every allocation failure` and the analogous new-file test, sharing `expectOpenAllocationFailureAtomicity`. Setup matches startup: empty clean unnamed buffer and old status. Status is initialized from an exact three-byte allocation (`old`), and FailingAllocator uses resize_fail_index = 0. This is necessary because capacity growth/resizing initially let the test miss post-load status failure. Failure offsets verify original buffer/path/status; success checks expected file contents/path/message. Both tests failed against the old implementation and now pass. An intermediate early return in FileNotFound prevented swaps; fixed by the shared branch structure.
- Opening is currently called only from startup in main. These tests do not define nonempty-document switching, selection reset, or register/history behavior. Separate setStatus callers still clear before fallible formatting; this change only stages open's status.
- `EditResult` is now a private struct beside applyEdit with one field, inserted_end: Pos. applyEdit returns !EditResult and wraps buffer.replaceRange. Every endpoint-using caller and the direct test were updated; commands discarding results still do so. Reviewed diff and full suite pass.
- User asked to avoid intermediate edit_result variables when only endpoint is needed: `(try self.applyEdit(start, start, text)).inserted_end` is valid. Inspect current code to see whether they adopted this simplification; it does not change semantics.

## Completed since 22 October: mapping and history building blocks

- EditResult mapPos composes deletion then insertion with the existing following-text boundary affinity. Direct tests cover before/inside/start/end/after, insertion/deletion, multiline edits, no-ops, EOF and whole deletion; Editor has one metadata integration test. Typing/pairing/backspace/select-paste now call mapPos. Explicit cursor policies remain in commands.
- EditRecord.init takes allocator, *const Buffer, start/end and []const u8 replacement; sliceRange captures exact removed bytes, dupe owns inserted bytes, errdefer cleans partial preparation. No mutation; inserted_end starts at start and must be finalized after successful editing. Tests check ownership independent of input/buffer, range/EOF behavior and preparation allocation failures.
- EditorSnapshot is data only. Editor.captureSnapshot/restoreSnapshot handle editor fields. Snapshot test stays in Editor.
- Transaction owns ordered ArrayList(EditRecord), before/after snapshots and nested deinit. Test moved to Transaction.zig, uses Buffer and explicit snapshots, reserves capacity before record transfers and checks two sequential records. Imported in Editor's test block so its tests are included. No recording/replay/history stacks exist yet.

## Current focus: incremental history recording

The user resumed history work after the focused module/test extractions. Continue in small verified steps: one mutation family at a time, preserving command-specific selection/mode policy and failure atomicity. They prefer short specific next tasks, exact test names when migrating tests, and extra hints only when asked. They sometimes explicitly ask the assistant to move tests or add documentation; those requests authorize those edits, not unrelated source changes.

Current module layout:

- Pos.zig: file-as-struct row/byte-column and comparisons, with line-end/EOF docs.
- Mode.zig: pub const Mode enum and label. File itself is not an enum.
- Selection.zig: inclusive selection helpers, including trim reading Buffer. Imports Pos/Buffer; Buffer imports Pos only. Earlier editor_types proposal was dropped to avoid dependency cycles.
- EditResult.zig: metadata, mapping helpers and pure mapping tests. Editor metadata integration test remains.
- EditRecord.zig: owned record/constructor/cleanup and focused tests.
- EditorSnapshot.zig: value fields only, importing Mode/Selection; capture/restore test remains in Editor.
- Transaction.zig: ownership container and Buffer-based test. No Editor dependency.
- EditorView.zig: rendering, ASCII/grapheme helpers and scrolling. Imports Editor; Editor.draw delegates. Zig mutual imports compile here. Scrolling takes *Editor; read-only draw helpers take *const Editor. Circular import is intentional for this initial extraction, not an accidental dependency between stored structs. Full build/test passed when reviewed.
- AutoPair.zig: pair table and read-only autoPairClosing/backspaceEnd taking explicit Buffer/positions. Inclusive backspace endpoint contract retained. Editor performs atomic edits and state updates. Module/helper docs added; build/test passed.
- Motions.zig: horizontal helpers; posVertical row clamping (column intentionally unclamped, caller moveTo handles it); word classification and selWordForward/selWordEnd/selWordBackward; firstNonBlank; selLineOnce; selExtendToLineBounds; selShrinkToLineBounds. These read Buffer and return positions/selections. Editor wrappers clear status, apply results, preserve/update goal as before, and repeat counts. All three word families extracted; no known incomplete references remain.
- CommandParser.zig: pure, allocation-free parsing of command-line bytes into a typed `Command` union. Write and write-quit variants borrow an optional path slice from their input, so execution must remain synchronous. It recognizes `q`, `q!`, `w`, `wq`, and numeric line targets. Unsupported forms, including `w!` and commands with arguments other than `w`/`wq`, intentionally parse as unknown for now.
- History.zig: owns ordered undo/redo `ArrayList(Transaction)` stacks. `clear` retains outer capacity while freeing transactions; `deinit` releases everything. `prepareCommit` reserves one undo slot before mutation without changing history; `commitPrepared` performs the infallible redo-clear/undo-append ownership transfer. `commit` is the fallible convenience wrapper. Tests cover cleanup, reuse, successful branching, OOM preservation, and the no-allocation prepared-commit path.

Line-selection extraction preserves original behavior: selLineOnce returns forward selection; extend/shrink preserve direction. Extend/shrink Editor wrappers do not change goal_col. Shrink uses original boundary logic, including collapsed column-zero outcome for two partial lines; this was an extraction, not a redesign. Existing unsigned `hi.row - 1 >= 0` guard remains as original code; broader arithmetic cleanup was not part of migration.

### Focused tests moved so far

In Motions.zig:

- `shrinking to line bounds only removes partially selected edge lines`: direct case table, both directions, no redundant mode loop, returned selection and copied selected text assertions.
- `shrinking to line bounds leaves single-line selections unchanged`.
- `shrinking to line bounds behaves correctly when partially selected only two lines`.
- `selExtendToLineBounds preserves direction and is idempotent`: both directions, exact endpoints/text and repeated calculation. Replaced the two reversed normal/select extension tests.
- `w separates punctuation and indentation at newline boundaries`.
- `W separates punctuation and indentation at newline boundaries`.

The w/W tests use Buffer and current Selection, repeatedly call selWordForward with extend=false and short/long kind, assert non-null, pass result into next step, copy/free selected bytes, and keep the original expected sequences. Latest suite passes after this migration. No implementation changed while moving those tests.

In Editor, retain two forward X keybinding tests with explicit normal/select mode-preservation assertions, four Alt-x mode/direction integration tests and helper, word count/select-mode/goal/status integration tests, and representative full workflows.

### Completed on 23 November: e/E and b/B direct tests

User migrated these tests to Motions and the assistant reviewed them:

- `selWordEnd includes the starting byte and skips initial blank lines`: uses `alpha\n\n    beta `, collapsed selection at column 2; expected successive short selections `pha`, then `    beta`.
- `selWordEnd long words preserve punctuation and newline boundaries`: preserves the previous E newline-boundary sequence. A spelling error in the name and silent-null handling were flagged; user reported correcting them.
- `selWordBackward short words separate indentation and punctuation`: starts collapsed at row 4/column 8, uses original short-word expected sequence.
- `selWordBackward long words group punctuation and preserve newline boundaries`: same start and original long-word expected sequence.

Backward tests explicitly assert non-null at each expected step and null after reaching buffer start. Selected slices are freed each iteration. Current suite passes. No motion implementation changed during these test migrations.

The user asked about standardizing sel* return types. Keep the intentional distinction for now: word functions return ?Selection (null means no traversal result), line calculators return Selection (unchanged can be a valid outcome). Null preserves selection AND goal_col in editor wrappers; returning the original selection and assigning its head column could change goal_col. Do not infer traversal success by comparing selections. A shared richer result was discussed but not adopted.

## Completed on 25 November: final obvious pure Motion-test migrations

- `repeated w does not select the previous trailing space` moved to Motions as `selWordForward short words include trailing whitespace`. It directly invokes `selWordForward` with short-word behavior, asserts a result at every step, and compares copied Buffer text. Select-mode `w/W` and representative uppercase binding tests remain in Editor.
- `right motion reaches trailing empty line and stops at EOF` moved to Motions as `posRight reaches trailing empty line and stops at EOF`. It directly tests `posRight` for `"}"`, `"}\n"`, and the empty buffer, carrying each returned position into the next step and confirming repeated movement stops at EOF.
- `e selects successive word ends` was split. Its direct sequence is now `selWordEnd short words select successive word ends` in Motions. Editor retains `wordEndOnce updates goal column`, which starts with a deliberately different goal and confirms the wrapper changes it to the calculated head column.

`zig build test` passed with Zig 0.16.0 after these migrations.

## Command-parser extraction completed on 25 November

`Editor.runCommand` now switches over `CommandParser.parse(self.cmd.items)` instead of tokenizing and comparing command strings itself. `saveCommand` centralizes optional path setup, saving, and success status. It returns false after a missing-filename status, so `wq` sets `should_quit` only after a successful save. Direct `CommandParser` tests cover supported command forms, optional paths, numeric targets, and unknown `w!`; `zig build test` passes after integration.

## Completed on 29 November: History ownership and first live recording

- `Transaction.deinit` is public so History can own and release transactions.
- Editor now owns a default-empty History and releases it during `Editor.deinit`.
- `History.prepareCommit` separates fallible undo-capacity reservation from `commitPrepared`, which performs no allocations. This lets callers reserve all required storage before changing document text, then clear redo and transfer transaction ownership after successful command policy.
- Non-empty `insertBytes` now records one transaction. It captures `before`, reserves History and record capacity, owns exact removed/inserted bytes in an EditRecord before mutation, applies the edit, performs the pre-existing selection/goal policy, captures `after`, and commits prepared History. Empty insertions remain no-ops and do not record history.
- Direct insertion tests now cover transaction metadata/snapshots, no-op history, and every tested allocation-failure offset. On failure, text, editor state, dirty state, and both history stacks remain unchanged. History tests cover nested cleanup, clear/reuse, branching commit, OOM during reservation, and allocation-free prepared commit.

There is no undo/redo replay yet. `applyEdit` remains a text replacement boundary; `insertBytes`, paired `insertTypedText`, and `backspace` currently perform live recording.

## Completed on 9 December: paired insertion and backspace recording

- The auto-pair branch of `insertTypedText` now stages History and one EditRecord before mutation, records the complete two-byte pair, applies the original cursor-between-pair policy, then captures the final snapshot and commits. Unpaired input continues through recorded `insertBytes`.
- `insertTypedText records an auto-pair as one undo transaction` verifies complete-pair bytes/range and the final collapsed cursor snapshot. The existing allocation-failure loop now checks both History stacks remain empty on failure.
- `backspace` now stages History and an exact half-open deletion record before editing. The record is transferred to its transaction after the edit, then selection policy runs before the after snapshot/commit. `backspace records a pair deletion undo transaction` checks that `"()"` is one deletion record. Its existing allocation-failure loop now checks empty History on failure.

## Completed on 9 December: selection deletion and change snapshots

- `deleteSelection` now stages History and one exact half-open deletion record after staging optional yank/register bytes and before text mutation. It swaps the prepared register after a successful edit, applies the existing selection-collapse policy, then captures/commits the final snapshot. Direct coverage verifies the reversed `"ell"` deletion record, snapshots, register, and History stacks; its allocation-failure loop verifies empty History as well as previous state.
- `changeSelection` still composes `deleteSelection(true)` and `enterInsert()`. Because the mode transition occurs after deletion commits, it amends the newest transaction's after snapshot afterward. `changeSelection records insert-mode after snapshot` verifies the final snapshot is insert mode with the collapsed selection.

## Immediate next task

Migrate `paste` to one recorded insertion transaction. Empty register remains a no-op with no history entry. Stage History/record ownership after building the complete payload and before `applyEdit`; preserve the existing normal/select selection policies, then capture their final after snapshot and commit. Start with `paste records an insertion undo transaction`; add select-mode coverage if its after snapshot differs. Do not implement undo/redo replay yet.

## Performance decision

The user observed noticeably slower typing when editing `src/Editor.zig` after migrating `insertBytes`. Full-buffer rebuilding on each keypress was the evident source of extra work, though no profiling was performed. We inserted the single-line staged fast path before continuing migration. It avoids rebuilding unrelated lines but still allocates/copies the entire edited line. Multiline fallback remains expensive. No post-change user latency result is recorded.

Keep the atomic contract and tests while optimizing storage underneath it; future affected-line staging or a rope/piece table should not alter command semantics. Do not route typing back around `applyEdit` to address latency.

## Remaining roadmap and cautions

- All user edit families now cross `applyEdit`; whole-project audit is complete for this snapshot. Repeat after future changes/history integration.
- Buffer loading and startup Editor.open staging, EditResult mapping and history record/snapshot/transaction ownership are complete. Current priority is incremental history recording. Command dispatch/configurable bindings remain incomplete.
- applyEdit returns metadata with mapPos. History owns transactions and `insertBytes`, paired `insertTypedText`, `backspace`, and `deleteSelection` record them, but most mutation families, undo/redo replay, and revision tracking remain absent.
- Inclusive directional UI selections remain; edits use half-open ranges. Register replacement empty input is explicitly a complete no-op. Opening uses selection max/min rows. Replace mode preserves line breaks and ignores unsupported input.
- Buffer replacement stages all fallible work before swapping. Future history/register/compound state must also publish atomically; Buffer atomicity alone is insufficient.
- Borrowed input slices must not be used after replacement frees original storage.
- Single-line optimization remains; multiline replacements still rebuild the full document. No post-optimization user latency measurement is recorded.

## Continuing on another computer

Carry the current source changes and both Markdown files to the other computer through the user's normal Git workflow. The assistant did not commit or push changes; verify local branch/commit and remote synchronization yourself. The handover is documentation, not a substitute for the actual source changes. Use relative repository paths on the new machine; the workspace path above is specific to this computer.

Install/use Zig 0.16.0 and ensure the sibling `../libvaxis` dependency exists at a compatible revision (see `build.zig.zon`). Do not assume local caches or generated files transfer. Run `zig build test` on arrival before continuing; inspect current source in case additional work has happened since this snapshot.

## Suggested opening after handover

Current priority is incremental history recording. Latest suite passed on 9 December 2026 after selection-deletion and change-snapshot recording work. Next: migrate `paste` as one insertion transaction while preserving normal/select after-snapshot policy. Do not begin replay yet. This documentation update changes no source and does not commit or push anything.
