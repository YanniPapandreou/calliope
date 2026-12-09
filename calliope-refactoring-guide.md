# Calliope: commands, edits, and undo refactoring guide

## Scope and goals

Preserve today's editing behavior while making changes independent of physical keys, recordable for undo, and independent of text storage. Migrate incrementally; keep the line-array buffer until the edit contract and tests are stable.

Original design based on inspection of the default branch on 12 October 2026: [Editor.zig](https://github.com/YanniPapandreou/calliope/blob/main/src/Editor.zig) (blob `13be181cad9504404f8f41aee81aa310fbd39947`), [Buffer.zig](https://github.com/YanniPapandreou/calliope/blob/main/src/Buffer.zig) (blob `cabc1279fc0e4fbd10615b301711056d80db5349`), and [build.zig](https://github.com/YanniPapandreou/calliope/blob/main/build.zig). Implementation is now underway; the progress section below describes the local state. Architectural snippets remain illustrative unless explicitly identified as implemented.

## Implementation progress — 9 December 2026

See [the iterative handover](calliope-refactoring-handover.md) for working preferences and the next task. `zig build test` passes on the current local source with Zig 0.16.0, checked on 9 December 2026.

Implemented:

- `Buffer.isValidPos` accepts valid byte boundaries, including line ends and EOF. `validateRange` rejects invalid and reversed endpoints with `error.InvalidRange`; equal endpoints are valid.
- `Buffer.sliceRange` returns caller-owned exact half-open bytes, including actual newlines but no synthetic newline at EOF. Tests cover same-row/multiline ranges, empty lines, repeated trailing newlines, and empty EOF ranges. Inclusive `copyRange` retains its existing behavior; its variables were renamed only.
- `Buffer.replaceRange` validates first and returns the inserted endpoint. Empty range plus empty replacement is a no-op. Successful non-no-op edits mark the buffer dirty and preserve the path.
- Same-row replacements without newlines stage one new `Line`, then swap it into the existing row. A deferred cleanup frees staged storage on failure or the old line on success. Other replacements copy prefix/suffix, build a temporary buffer, then swap only `lines`. All fallible work precedes publication. Borrowed replacement bytes are consumed before original storage is freed.
- Replacement tests cover insertion, deletion, replacement, newline joining, multiline replacement, whole-document deletion, path preservation, and aliased input. Failure-offset loops check text and clean-state preservation at every allocation failure for representative single-line and multiline replacements; these are not exhaustive coverage of every operation or resize/remap failure.
- `Editor.applyEdit` returns `!EditResult` containing start, old_end, inserted_end and a pure mapPos method, and delegates to buffer.replaceRange. It does not yet record history or capture removed bytes during live editing. It leaves selection, mode, and `goal_col` unchanged.
- `insertBytes` now uses `applyEdit(start, start, text)`, retaining existing anchor remapping and head/goal updates. It is the first live history-recording path: non-empty insertion prepares all History/Transaction/EditRecord allocations before mutation, records one exact insertion edit, captures before/after snapshots around the command policy, then commits without allocating. Empty insertion preserves its existing no-op selection/goal behavior and creates no history entry. Direct tests cover reversed selections, multiline insertion, transaction metadata, empty no-op history, and allocation-failure preservation through every tested allocation offset. Existing integration tests remain.

- `insertTypedText` now inserts auto-pairs atomically. It inspects original neighbors, handles unpaired text through recorded `insertBytes`, and constructs a stack `[2]u8` for a pair (the resolver only pairs single-byte input). For a pair, it stages History/Transaction/EditRecord ownership before `applyEdit`, records both bytes as one insertion, applies its existing cursor-between-pair policy, then captures the final snapshot and commits without allocating.
- Direct pairing tests cover reversed-selection anchor/head/goal/mode/dirty behavior, one complete-pair transaction with the cursor-between-pair after snapshot, and an allocation-failure loop verifying original text/editor state and empty History on failure. Existing pair, quote, neighbor-policy, and integration tests pass.

- `backspace` now calls `applyEdit(prev, after_deleted, "")`. `backspaceEnd` deliberately retains its inclusive contract; conversion happens before mutation. It stages a transaction and exact half-open deletion record before mutation, then commits after anchor/head/goal updates. A pair-deletion transaction test records `"()"` as removed bytes with an empty replacement. Its failure-offset test deletes the pair from `"a()b"`, preserving surrounding text so staging actually allocates; it checks editor state and empty History on failure and `"ab"` on success.
- `deleteSelection` now converts the inclusive selection to a half-open range and uses `applyEdit`. Optional yank bytes are prepared with existing `copyRange` behavior in a temporary `ArrayList` before deletion. It stages one exact deletion record and History capacity before mutation, swaps the completed register after success, then collapses selection before capturing/committing the after snapshot. This preserves register/text/editor/History state on failure without fallible rollback. Direct and failure-offset tests use a reversed selection in `"hello"` and check the `"ell"` record plus empty History on OOM.
- `changeSelection` extracts `deleteSelection(true)` followed by `enterInsert`; both normal/select `c` bindings call it. Its final insert-mode state amends the newest committed deletion transaction's after snapshot, so the transaction describes the complete `c` command. The direct snapshot regression test passes.

- Counted paste now checks `register.len * count` with `std.math.mul`, reserves the complete payload, and performs one insertion through `applyEdit`. Normal/select policies and goal updates are preserved. Tests cover counted multiline paste allocation failures in both modes/directions and overflow preserving state.
- `replaceSelectionWithRegister` performs one replacement, selects the replacement in the original direction, and enters normal mode after success. Empty register is intentionally now a complete no-op (changed from the original delete-then-paste behavior). Integration, empty-register, and allocation-failure tests are present.
- `openBelow` and `openAbove` prepare `count` newline bytes and insert them in one edit. Intentional multiline-selection policy: below the maximum selected row / above the minimum selected row, independent of direction. Below finishes on the last inserted blank line; above on the first. Tests cover both directions, counts, and counted-opening allocation failures.
- `replaceKey` is fallible and `handleKey` propagates errors. It accepts printable ASCII only; Escape exits, unsupported input is ignored while remaining in replace mode. It copies the exact selected bytes, replaces non-newline bytes, and applies one edit, preserving newline positions and selection direction. Newline-only/EOF-only selections skip mutation and remain clean while exiting replace mode. Tests cover multiline direction, unsupported inputs, boundary selections, and allocation failures.
- Whole-project mutation audit completed: no user-edit bypasses of `applyEdit`, no direct line-storage writes outside Buffer, and no storage mutation in main/build. Remaining low-level insertion calls are Buffer implementation or test setup. Loading and lifecycle storage changes are explicit exceptions. Unused `replaceText` and legacy test-only `deleteRange` have now been removed from current source.

- `Buffer.loadFile` now stages a complete line list and an owned optional path before swapping either into the buffer. Deferred cleanup frees each staged line and its outer list on failure, or old storage after success; optional-path cleanup handles previously unnamed buffers. No fallible work follows publication. Existing parsing and clean-on-success behavior remain.
- Loading failure-offset coverage starts from a dirty two-line document with an owned old path. A new file includes tabs, CRLF, and repeated trailing newlines. OOM preserves original text/path/dirty state; success checks expanded/trimmed lines, trailing empty lines, new path, and clean state. Existing load/save tests remain and the suite passes.

- Loading edge tests now cover a missing file in an isolated temporary directory preserving old state, and reloading via `buf.path.?` after modifying the buffer. Both pass.
- `Editor.open` now stages a temporary Buffer and status list. Existing-file and FileNotFound branches prepare their messages before shared whole-buffer/status swaps; failure cleans temporary state and leaves the editor unchanged. Startup-context failure-offset regression tests cover both branches. They use exactly three bytes of original status capacity and disable allocator resizing so status growth cannot evade allocation-failure injection. Broader opening into a nonempty editor is not specified/tested.
- `EditResult.zig` now owns edit metadata and position mapping, composing deletion then insertion. Positions inside removed text and exactly at insertion start follow the inserted bytes. Boundary/multiline/no-op/EOF tests and an applyEdit integration test pass. Typing, pairing, backspace and select-mode paste use mapPos while keeping command-specific cursor policy.
- History foundations now include `History.zig`, which owns undo/redo transaction stacks. `clear`/`deinit` release nested transaction ownership; `prepareCommit` reserves an undo slot before document mutation; `commitPrepared` is allocation-free, clears redo, and transfers the completed transaction; `commit` remains the fallible convenience wrapper. Ownership, reuse, commit, no-allocation-after-preparation, and allocation-failure tests pass. Editor owns History; `insertBytes`, paired `insertTypedText`, and `backspace` now record live transactions. There is still no undo/redo replay or revision tracking.

### Current focus: incremental history recording

Extracted modules: Pos, Mode, Selection, EditResult, EditRecord, EditorSnapshot, Transaction, History, EditorView, AutoPair, Motions, and CommandParser. No editor_types wrapper remains. Mode is a named enum exported from Mode.zig; the others use file-as-struct/module patterns as appropriate. Selection may depend on Buffer, while Buffer depends only on Pos, avoiding the earlier shared-types cycle.

EditorView contains rendering and scrolling helpers with a small Editor.draw wrapper. It imports Editor and updates scroll offsets; draw-only helpers accept a const editor. AutoPair contains read-only insertion/backspace pair rules taking Buffer and explicit positions. Motions contains horizontal/vertical calculations, word classification and w/W/e/E/b/B selection calculations, firstNonBlank, whole-line selection, extending and shrinking to line bounds. Editor retains command/count wrappers, status changes, applying results, and goal/mode policy. posVertical clamps rows only; Editor.moveTo clamps its returned column while preserving the original goal.

Focused tests now in Motions: the shrink partial-edge table, single-line unchanged case, two-partial-lines collapse case, direction/idempotence extension coverage, and both w/W punctuation/indentation newline-boundary sequences. Editor retains normal/select X and Alt-x integration tests (including shrink direction coverage), word count/select-mode and representative binding tests. The extension helper preserves direction; selLineOnce intentionally produces a forward selection. All tests passed on the latest run.

Additional focused tests migrated on 23 November:

- `selWordEnd includes the starting byte and skips initial blank lines` (short words, starting at column 2).
- `selWordEnd long words preserve punctuation and newline boundaries`.
- `selWordBackward short words separate indentation and punctuation`.
- `selWordBackward long words group punctuation and preserve newline boundaries`.

These use Buffer/Selection directly, require non-null results during expected traversal, and copy/free selected text for comparison. Both backward sequences additionally assert null at buffer start. Editor retains successive-e goal-column coverage, select-mode/count tests, representative uppercase binding tests, and backward within-word/blank-line cases. Implementations are unchanged and the suite passes.

Return contracts remain intentionally different: word traversals return ?Selection because they may produce no result; line-selection calculators always return Selection (possibly unchanged). Do not replace null with the original selection during this extraction: editor wrappers only update goal_col when a result exists. A successful identical selection must not be conflated with no traversal.

Additional focused test migrations on 25 November:

- `repeated w does not select the previous trailing space` is now the direct `selWordForward short words include trailing whitespace` test in Motions. Select-mode `w/W` and uppercase binding tests remain in Editor.
- `right motion reaches trailing empty line and stops at EOF` is now the direct `posRight reaches trailing empty line and stops at EOF` test in Motions.
- `e selects successive word ends` was split: `selWordEnd short words select successive word ends` owns the direct traversal sequence in Motions, while `wordEndOnce updates goal column` remains in Editor for the `goal_col` wrapper policy.

`zig build test` passes after these migrations. Current priority is incremental history recording; do not implement undo/redo replay yet.

Command parsing is now separated into `CommandParser.zig`. Its typed `Command` union represents `q`, `q!`, `w`/`wq` with an optional borrowed path, numeric line targets, and unknown input. `runCommand` parses `self.cmd.items` once and switches over that result. Unsupported forms such as `w!`, and commands with arguments other than `w`/`wq`, intentionally parse as unknown for now. `saveCommand` centralizes the shared path/save/status flow and returns whether saving occurred, so `wq` does not quit after a missing-filename status. Direct parser tests cover supported forms, a numeric target, and `w!`; no dedicated command-execution regression tests have been added yet.

Next: migrate `paste` to one recorded insertion transaction. Empty register remains a no-op with no history entry. After its existing normal/select selection policy, capture the after snapshot and commit. Start with `paste records an insertion undo transaction`; add select-mode coverage if its after snapshot differs. Do not implement undo/redo replay yet.

Remaining: recording the other mutation families; undo/redo replay; command dispatch/configurable bindings; transaction/revision-based dirty tracking; broader failure tests. The audit establishes routing, not universal command error safety.

Current foundations:

- `Selection` is inclusive and directional; equal endpoints select one character, with EOF requiring special treatment.
- `Pos` uses rows and **byte** columns. Newlines are implicit between stored lines; the last line-end is EOF, not a newline.
- `insertText` returns the position after insertion and remains a storage/test helper. `copyRange` takes inclusive endpoints; legacy `deleteRange` was removed.
- `posAfterInsertion` and `posAfterDeletion` already remap positions. Editing is spread across typing, backspace, paste, replacement, and line opening.
- History ownership and recording for insertion, paired insertion, backspace, and selection deletion exist, but there is no undo/redo replay yet. The unused direct-byte `replaceText` method has been removed.

## Architecture and responsibilities

```text
terminal key/text → mode-aware keybinding resolver → typed editor command
                                                    ↓
                                       command behavior + transaction
                                                    ↓
                                      applyEdit(start, end, replacement)
                                                    ↓
                                         buffer range replacement
```

**Keybindings** resolve keys, modifiers, prefixes, and counts. They contain no text mutation or selection policy. Keep insert-mode text events separate from shortcuts: `key.text` can contain more than one byte.

**Commands** implement behavior: delete and yank, paste direction/count, entering modes, auto-pair decisions, and final selection. Start by extracting the behavior currently embedded in key handlers into methods; a typed dispatcher can follow without blocking the edit refactor.

**`applyEdit`**, in the target design, validates one range, captures the removed bytes, performs replacement, records the edit when enabled, and returns its inserted endpoint plus a position mapping. The implemented first version delegates validation/replacement to Buffer and returns EditResult with boundaries, inserted endpoint and position mapping; history capture remains future work. It should not unconditionally collapse the selection or choose a mode. Commands apply their selection policy using the mapping when introduced.

**Buffer** owns storage, traversal, slicing, and atomic replacement. It knows nothing about terminal keys, yank registers, modes, or undo grouping. Its low-level mutators become implementation details after migration.

## One range contract: `[start, end)`

```zig
// Proposed contract, not a drop-in implementation.
fn applyEdit(self: *Editor, start: Pos, end: Pos,
             replacement: []const u8) !EditResult;
// EditResult includes inserted_end and the edit's position mapping.
```

`start` is included; `end` is excluded. Require valid positions with `start <= end`; reject invalid/reversed internal edit ranges instead of silently clamping. Commands normalize an inclusive selection using `min()`/`max()` before conversion. EOF is `(last_row, lineLen(last_row))` and is a valid boundary.

- Equal endpoints insert without removing anything.
- Empty replacement deletes the range.
- Nonempty range and replacement replace text.
- Empty range plus empty replacement is a no-op: no history entry and no dirty-state change.

For an inclusive selection, use `start = sel.min()` and `end = buffer.posForwardOrEnd(sel.max())`. At EOF the endpoint remains EOF; never invent an extra character.

### Adapter for existing inclusive deletion

For a validated, nonempty half-open range, compute the inclusive last byte **before changing the buffer**:

```zig
if (!Pos.eql(start, end)) {
    const last = buffer.posBackward(end) orelse return error.InvalidRange;
    try buffer.deleteRange(start, last);
}
const inserted_end = try buffer.insertText(start, replacement);
```

This illustrates endpoint conversion only. Delete-then-insert is **not failure-atomic** and must not be the final production implementation. Skip insertion when replacement is empty, and implement atomic replacement before claiming error safety.

Do not calculate `end.col - 1`: at `(next_row, 0)`, the predecessor is the previous row's implicit newline. For `"one\ntwo"`, deleting `[(0,3), (1,0))` maps to inclusive `[(0,3), (0,3)]` and produces `"onetwo"`.

The exact half-open `sliceRange` is implemented for future history. Existing `copyRange` appends `\n` when its inclusive endpoint reaches a line end, even on the final line where `byteAt` returns null. Keep any established yank behavior as an explicit command policy; history must store only actual bytes, never that synthetic EOF newline.

### Examples

Each example starts independently with `"hello"`; row defaults to zero.

```zig
// Insert: hello → hello!, inserted_end = (0,6)
try editor.applyEdit(.{ .col = 5 }, .{ .col = 5 }, "!");

// Delete: hello → ho, inserted_end = (0,1)
try editor.applyEdit(.{ .col = 1 }, .{ .col = 4 }, "");

// Replace: hello → hio, inserted_end = (0,2)
try editor.applyEdit(.{ .col = 1 }, .{ .col = 4 }, "i");

// Multiline insertion at (0,2): heA\nBllo, inserted_end = (1,1)
try editor.applyEdit(.{ .col = 2 }, .{ .col = 2 }, "A\nB");
```

## Preserve selections and auto-pairs

Keep inclusive UI selections; only mutation ranges need to become half-open. For replacement, map positions through deletion `[start,end)` and then insertion `[start,inserted_end)`. The existing helpers provide the starting implementation. Define boundary affinity explicitly: the current insertion helper moves a position exactly at `start` after inserted text.

Command-specific policies must remain visible:

- `insertBytes`: remap anchor, move head to inserted end, update `goal_col`. Preserve original selected text while typing before a selection, including reverse selections and multiline inserts. Insert-mode Escape currently changes mode without collapsing it.
- Backspace: ordinary deletion is `[prev,head)`; empty matching pairs delete `[prev,forward(head))`. Remap anchor and move head to `prev`; beginning-of-buffer is a no-op.
- Normal paste selects inserted text; select-mode paste remaps both endpoints to preserve the original selected text. Preserve the current repeated-insertion order and mode transitions.
- Register replacement preserves original selection direction; an empty register is now explicitly a complete no-op.
- Auto-pair decisions inspect original neighbors. Brackets and symmetric quotes have different alphanumeric rules. Insert the opener and closer atomically, leave the cursor between them, and remap the anchor exactly as current behavior requires. One returned insertion endpoint is not automatically the desired cursor.

Capture these behaviors in tests before replacing helpers. Avoid a generic “every edit collapses the selection” rule.

## Incremental migration checklist

- [x] Establish a passing baseline and add direct insertion behavior tests; retain keypress integration tests.
- [x] Complete whole-project mutation audit: all user edits cross `applyEdit`; remaining storage/loading/lifecycle/test exceptions are documented above. Repeat when adding history.
- [x] Add range validation, exact slicing, and staged atomic buffer replacement with newline/EOF contract tests and representative allocation-failure loops. Keep existing buffer methods during transition. The illustrative delete-then-insert adapter was not used in production.
- [x] Introduce `applyEdit` without history first. Migrate `insertBytes`; Enter and Tab already feed it through `insertKey`. Current return type is !EditResult with boundaries, inserted_end and tested position mapping; relevant commands use mapPos.
- [x] Migrate `insertTypedText` to one atomic pair insertion; test reversed selection and representative pairing allocation failures.
- [x] Migrate `backspace` through half-open `applyEdit` ranges and test representative pair-deletion allocation failures. Retain inclusive `backspaceEnd` and convert its result before mutation.
- [x] Migrate `deleteSelection`, preserving optional yank and selection collapse with staged register publication and allocation-failure coverage; extract change-selection behavior (`c`) into `changeSelection` and route both bindings through it.
- [x] Migrate both branches of `paste`, including counts. Make a counted paste one atomic edit (history transactions remain future work); guard count/size overflow.
- [x] Migrate `replaceSelectionWithRegister` to one replacement, with directional selection preserved.
- [x] Migrate `openBelow`/`openAbove` from `splitLine` to newline insertion at line end/start, preserving counts and the different final cursor positions; multiline selection uses max/min row explicitly.
- [x] Migrate `replaceKey` into a fallible command and propagate errors through `handleKey`. Preserve line breaks, handle EOF safely, accept printable ASCII, and use one atomic edit for the whole selection; boundary/ignored-input/failure tests are present.
- [x] Make Buffer loading failure-atomic with staged lines/path and representative allocation-failure coverage. Loading is separate from user edits.
- [x] Finish loading missing-file/borrowed-path edge tests and stage `Editor.open` buffer/status changes with startup-context allocation-failure tests.
- [ ] Add EditResult mapping and history lifecycle: successful loading clears history/establishes a baseline; saving establishes the clean revision.
- [ ] Extract remaining key-handler behavior into commands, then route default bindings through dispatch. Test setup may still initialize buffers directly; loading and storage internals are explicit exceptions.
- [ ] Add history once every user text mutation crosses the edit boundary. Repeat the mutation audit to catch bypasses and centralize dirty-state updates.

## Tests and configurable keybindings

Move most behavioral tests to command calls. Existing methods are private; same-file Zig tests can call them without making everything public. Construct text, mode, selection, and register explicitly; assert full text, anchor/head direction, mode, `goal_col`, register effects, and dirty state.

Keep separate layers:

| Tests | Verify |
| --- | --- |
| Buffer/edit contract | Range replacement, newline/EOF boundaries, exact removed bytes, allocation failure |
| Direct command | Delete/yank, paste counts, replacement, pairing, selection/mode policies |
| Binding resolver | Mode, modifiers, counts, prefixes, default/custom mapping |
| Keypress integration | Representative complete workflows through `handleKey` |

Retain `simulateKeySequence` coverage for count parsing, `g` prefixes, temporary replace mode, select/insert/Escape workflows, and default bindings. Its byte-only helper cannot fully represent modifier or `key.text` events; use explicit `vaxis.Key` events for those cases. Avoid converting every test mechanically or deleting all end-to-end coverage.

Use a payload-bearing union rather than a parameterless enum for dispatch:

```zig
const Command = union(enum) {
    delete_selection: struct { yank_first: bool },
    paste: struct { where: Where, count: usize },
    insert_text: []const u8,
    backspace,
    open_below: usize,
    undo,
    redo,
    // Include motions, selection operations, and mode transitions too.
};
fn execute(self: *Editor, command: Command) !void;
```

Default bindings resolve to these commands first; configuration later supplies mode-specific mappings to the same command identifiers. Validate names, arguments, conflicts, and prefix ambiguity when loading configuration. Consume counts once before execution; preserve current zero/absent-count behavior. Borrow text only for synchronous dispatch; queued commands must own their payload.

## Undo/redo transactions and rope migration

Record each successful edit as owned `removed`/`inserted` bytes plus its start and old/new endpoints. A transaction owns ordered edits and before/after selection snapshots, including direction and `goal_col`; define mode restoration explicitly. Keep register restoration as a deliberate policy rather than an accidental consequence of replaying commands.

Begin with one transaction per command: pairing, pair backspace, counted paste/open, and register replacement each undo in one step. Then optionally coalesce contiguous insert-mode typing. Break grouping on motion, mode exit, paste, or an unrelated command; choose whether `c` deletion and following typing share an insert-session transaction and test that choice.

- Undo replays inverse edits in **reverse** order, replacing each inserted span with removed bytes, then restores the before snapshot.
- Redo replays forward edits in original order, then restores the after snapshot.
- Replay uses atomic edits with history recording disabled; it never re-executes key handlers, auto-pair logic, or yank behavior.
- Move history entries between stacks only after successful replay. A failed multi-edit replay must leave the document and stacks unchanged.
- A committed new edit after undo clears redo; no-op commands do not. Track document revision identity and a saved revision so undoing back to the saved document clears `modified`. Saving must close any coalescing group.

Keep this interface storage-independent. A later rope can implement validation, exact slicing, replacement, and position/offset conversion behind Buffer. Remove command dependence on line-array internals first. Preserve byte-position semantics during that migration; Unicode/grapheme movement is a separate change. Reuse the same contract and command tests against both storage backends before switching.

## Edge cases and allocation/error safety

Cover empty buffers (always at least one line), EOF-only selection, missing/final/repeated trailing newlines, empty middle lines, reversed and multiline selections, deleting only a newline or the entire document, insertion at EOF, empty replacement/register, large counts, and non-ASCII input. Byte columns are not display columns or grapheme indices; avoid unchecked `u8` casts of arbitrary key codepoints.

Internal multiline `insertText` can commit earlier chunks before a later allocation fails; production replacement uses it only on staged storage. Legacy `deleteRange` has been removed. `loadFile` now stages lines and path before publication, with allocation-failure coverage. Startup `Editor.open` now stages buffer/status and has allocation-failure regression tests; broader document-switching policies remain unspecified. `replaceRange` stages changes and does not expose partial mutations; separate successful edits in a compound command still require command-level atomicity.

For a practical first implementation, stage replacement lines and required history/register storage before publishing changes; swapping staged storage is easier to reason about than fallible rollback. A full temporary buffer is acceptable initially, with its memory cost documented; optimize to affected-line staging later. Do not retain line pointers across list reallocations. Copy replacement text if it aliases mutable buffer storage. Use `errdefer` for staged allocations and owned history bytes.

Reserve history capacity and capture exact old bytes **before** mutation. Publish buffer, history, selection, register, and dirty-state changes only when all required work succeeds. Best-effort rollback that itself allocates is insufficient. Distinguish a post-commit status-message failure from an edit failure, so callers cannot retry an already committed edit unknowingly. Test allocation failures at every allocation point, including compound commands and history replay, and check for leaks.

## Acceptance criteria

- Every user text mutation goes through `applyEdit`; remaining direct buffer mutations are documented storage/loading/test setup exceptions.
- Half-open endpoints work across newlines and EOF; exact history slices round-trip without adding a final newline.
- Existing selection direction, insert Escape, paste, counts, auto-pair, and cursor behavior are preserved or changed explicitly with tests.
- Failed edits/transactions preserve text, editor state, history, and dirty state; no-op edits create no history. Replacement correctly marks the document dirty.
- Undo/redo round-trip each mutation family and grouped commands; branching clears redo, replay records nothing, and saved-revision dirty tracking works.
- Commands work directly and through both default and alternate bindings; representative keypress workflows remain covered.
- Run the repository's `zig build test` with its supported Zig toolchain after each migration stage. Latest local check: passed with Zig 0.16.0 on 9 December 2026. This does not mean the remaining acceptance criteria are complete.
