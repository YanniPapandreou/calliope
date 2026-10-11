# Calliope Editor

A terminal editor with inclusive, Helix-style selections. Positions and motions
currently operate on bytes, with ASCII rendering assumptions.

## Word motions

| Short word | Long word | Motion |
| --- | --- | --- |
| `w` | `W` | Select toward the next word start |
| `e` | `E` | Select to the next word end |
| `b` | `B` | Select to the previous word start |

Short words distinguish ASCII letters, digits, and underscores from punctuation.
Long words group those characters and punctuation together: `foo.bar(x)` is one
long word. The current word classifier recognizes literal spaces and implicit
newlines as whitespace.

In normal mode, word motions form a new selection. In select mode (`v`), they
extend the existing selection from its anchor. Numeric prefixes repeat either
kind of motion, for example `3W`. Newline boundaries and indentation remain
separate motion steps; long words do not merge text across lines.

Press `_` to trim ASCII whitespace from both ends of a selection while preserving
its direction. A selection containing only whitespace collapses to its original
head without changing the buffer text.

## Validation

Run `zig build test` to execute the unit tests. Run `zig build docs` to generate
API documentation in `zig-out/docs`.
