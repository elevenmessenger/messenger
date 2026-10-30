# 🤖 Code hygiene: budgets and organisation

Status: **proposal, phase 1 built** (2026-10-30). The numbers below are
proposals for Paul and James to rule on; the file-size ratchet is in place
so the ruling has something to tune.

## Why

The second rule (CLAUDE.md) says a small human team must be able to read,
maintain and extend this codebase without AI. Nothing enforces that today.
CI checks that the code compiles and the tests pass. The only written
guidance on organisation is qualitative ("pull pure logic into a testable
module"), and the one deliberate split we've done shows what happens without
a backstop: `docs/shell-modules.md` took `shell.js` from 12,057 lines to
about 7,650, and it's back to 9,195.

Where things stand (2026-10-30, tracked source, vendored code excluded):

| | Files | Lines | Over 1,000 | Over 2,000 | Over 4,000 |
|---|---|---|---|---|---|
| Go | 158 | 62,450 | 10 | 2 | 2 |
| JS | 111 | 56,435 | 10 | 4 | 3 |
| Swift | 202 | 61,046 | 12 | 5 | 1 |

The largest: `shell.js` 9,195 · `home.js` 5,547 · `db.go` 5,396 ·
`chat.js` 5,306 · `main.go` 4,918 · `NativeFeedView.swift` 4,288.
The longest functions: `db.go` `migrate` (679 lines), `chat.js`
`buildSkeleton` (~1,200) and `buildComposerBlock` (~900), `shell.js`
`connectWS` (~570), `NativeChatScreen.swift` `body` (~380).

A model reading a 9,000-line file with its whole context window is fine. A
person isn't, and neither is a cheaper model. Size is the cheapest proxy we
have for "can someone hold this in their head".

## The budgets (proposed)

| What | Budget | Enforced |
|---|---|---|
| Source file (`.go` `.js` `.mjs` `.swift`) | 1,000 lines | ✅ ratchet, `npm test` (runs in CI) |
| Test file | 2,000 lines | ✅ same ratchet |
| Function / method / SwiftUI `body` | 80 lines | review today; Go gate in phase 2 |
| Go cyclomatic complexity per function | 15 | phase 2 |

Excluded: `web/static/vendor/` (third-party), `node_modules`, `*.min.js`.

### How the ratchet works

`tools/size-budget.mjs`, run by `test/size-budget.test.mjs`:

- A file that is **not** in `tools/size-budget.json` may not cross its
  budget.
- A file that **is** listed (34 today — everything that was already over on
  the day the ratchet landed) may shrink but **never grow**. Touching one
  means extracting at least as much as you add.
- When a listed file comes back under budget, or is deleted, the check says
  so; `node tools/size-budget.mjs --write` re-records the list.

`--write` is also the escape hatch. If a change genuinely has to grow a
grandfathered file, re-run it in the PR: the grown number shows up in the
diff next to the file's name, and that's the conversation a reviewer should
have. It never needs a flag day or a bulk refactor.

Why a ratchet rather than a hard limit: a hard 1,000-line limit fails 34
files on day one, and the only way through is a big-bang split, which is
exactly the risky, AI-throughput-dependent change the second rule warns
against. The ratchet makes every PR leave things no worse, and lets the big
files shrink one verbatim slice at a time (the `shell-modules.md` method).

## Organisation guidelines

What a reviewer should ask of a PR, beyond the numbers:

1. **One reason to change per file.** A file should be describable in one
   line (CLAUDE.md's architecture list is that description). If adding
   something means the line needs an "and", it belongs in a new file.
2. **Pure logic out of views.** Decisions — what to fold, what to show,
   where to scroll — live in pure functions (`format.js`, `ui.js`,
   `ChatFeedModel`'s `nonisolated static` folds, `FeedGeometry`) with tests.
   Views call them. This is already the rule; the budgets make it the easy
   path.
3. **Split by moving, never by rewriting.** Extract verbatim, leaf-most first,
   one slice per PR, refactor in a later one (`docs/shell-modules.md`). A
   split that also changes behaviour can't be reviewed.
4. **Long functions are lists in disguise.** A 600-line `migrate` or a
   1,200-line `buildSkeleton` is usually a sequence of independent steps.
   Name each step as a function; the top level becomes the table of contents.
5. **Delete dead code when you find it.** `FlippedChatFeed.swift` (1,022
   lines) has no callers; the `#feed` residue in `shell.js` is documented as
   dead. Dead code costs a reader the same as live code.

## Phase 2 (not built — proposed)

- **Go function length and complexity**, as a Go test using only the standard
  library (`go/parser` + `go/ast`, accurate, no new dependencies), with the
  same grandfather-and-ratchet scheme. Today: 39 functions over 100 lines,
  7 over 200.
- **`go vet` and a `gofmt -l` check in CI**: both ship with Go, and neither
  runs today.
- **JS and Swift function length** stay a review guideline until there's a
  parser we'd accept as a dependency. A brace-counting script is easy, but it
  would be wrong often enough to teach people to ignore it.

## Open questions

- Are 1,000 / 2,000 / 80 / 15 the right numbers? They're common defaults, and
  the ratchet makes them cheap to change.
- Should the budget be per language? SwiftUI views tend to run long; Go is
  dense.
- Swift has no CI runner, so Swift files are checked by `npm test` on every
  PR, but nothing Swift-specific (SwiftLint, etc.) runs. Worth adding to the
  hand-run `./tools/dev test` on the Mac?
