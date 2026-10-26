# 🤖 Contributing to Eleven Messenger

Welcome. This document explains what it means to contribute here — the ideas
the project is built on, what you agree to when your work lands, and the
practical habits that keep a small, fast-moving project pleasant to work in.

## Why this project exists

Eleven Messenger exists because it ought to: a messenger you can host
yourself, where the server holds only ciphertext, where joining is a link
rather than an account, and where the people using it — not a platform — hold
the keys. Nobody was going to build that for us on terms we'd accept, so we're
building it ourselves, in the open, largely with generative AI doing the
typing and humans doing the directing, selecting, and judging.

That second part shapes everything about contributing here, so it's worth
being explicit about it.

## The licence, and what you agree to

The project is licensed under the **GAI Licence** (see [LICENSE](LICENSE)) —
the MIT Licence plus a share-alike condition, in the spirit of
[Factor VI of the Eleven Factors](https://11factor.org): *built by humanity,
owned by humanity*. Generative AI writes code distilled from the accumulated
public work of billions of people. What derives from that inheritance goes
back to the commons: anyone who distributes a derivative of this software must
publish its source and license it the same way. If "copyleft" is a familiar
word, that's the right neighbourhood — the openness follows the work, and
nobody downstream may fence it off.

As a contributor, the same bargain applies to you, whichever tool wrote your
lines:

- **You keep your copyright, and you license your contribution under the GAI
  Licence** — the same inbound-equals-outbound arrangement most open-source
  projects use, with no separate CLA to sign. Opening a pull request is the
  agreement. What you give up is the same thing every user of the software
  gives up: the ability to take this work proprietary later. Your contribution
  stays part of the commons, permanently, even from you.
- **You must have the right to contribute what you contribute.** Don't paste
  in code from incompatibly-licensed projects, and if an employment agreement
  clouds who owns your work, sort that out first.
- **You honour the disclosure convention** (Condition 3 of the licence): AI
  authorship is marked, never disguised. The mechanics are next.

## Who wrote it: the 🤖 / 👨 markers

Prose and documents in this repo carry authorship markers so any reader —
human or agent — can tell who wrote what:

- **🤖** — written by an LLM. Placed visibly before the heading or paragraph
  it applies to; on a heading it cascades to everything beneath it.
- **No marker** — ambiguous. Never assume either way.
- **A person emoji (👨 / 👤 / 🧑 …)** — certified human, and **off-limits to
  LLMs**: an agent must not rewrite, rephrase, condense, or delete that text.

The baseline: everything here was AI-written unless a block carries a person
marker. The full rules (including transitions — what happens when a human
rewrites 🤖 text and vice versa) are in [CLAUDE.md](CLAUDE.md).

### Contributing with an LLM

Most contributions arrive this way, and the repo is set up for it:

- **Point your agent at [CLAUDE.md](CLAUDE.md)** — it's the working manual:
  architecture, conventions, the test contract, and the encryption rule below.
  Claude Code and similar tools pick it up automatically.
- New prose your agent writes gets a **🤖 marker**, including changelog
  entries. New code doesn't need per-line markers — the repo-level baseline
  covers it — but never present AI-written work as human-written.
- Agents **hand off at person-marked blocks**: leave them exactly as they are.
- Review what your agent produced before opening the PR. The licence calls the
  software "a work of all of human authorship combined: humans directed,
  selected, arranged, and edited it" — *you* are the directing, selecting,
  editing human for your contribution, and you're accountable for it.
- End commit messages and PR bodies with a `Co-Authored-By:` trailer for the
  assisting model.

### Contributing by hand

Human-written contributions are just as welcome and need nothing special:
leave your prose unmarked, or add a person marker if you want it certified and
fenced off from future AI rewriting. If you substantially rewrite 🤖-marked
prose yourself, remove the 🤖.

## The one rule: end-to-end encryption is load-bearing

The whole point of the product is **"if the server is compromised, the
attacker gets nothing."** Every change must preserve that: the server only
ever stores or relays opaque ciphertext plus key material it cannot open, and
all encryption and decryption happens on members' devices. If your feature
handles user content, encrypt it client-side and store a blob. The full
invariant — including the small set of deliberate, documented exceptions — is
at the top of [CLAUDE.md](CLAUDE.md). When in doubt whether a change bends the
rule, ask before building; this is the one place "easier to ask forgiveness"
doesn't apply.

**Security issues:** if you find a vulnerability, contact the stewards
privately rather than opening a public issue.

## How work is organised

- **Nobody owns any part of the system.** There are no module maintainers and
  no territory; work on whatever needs doing or interests you.
- **Coordinate through GitHub issues.** File bugs and ideas as issues; when
  you start on one, assign yourself so two people don't build the same thing.
- **For anything big, open an issue first** and sketch the approach before
  writing much code. The stewards can tell you early whether it fits the
  product's direction — the bar is *familiar first, delightful on top* (see
  CLAUDE.md) — which beats discovering that on a finished PR.
- **Small, focused PRs that ship incrementally.** Slice work into the smallest
  change that stands on its own and land it. Small PRs review faster, merge in
  parallel with less conflict, and are safer to deploy and revert.

## The mechanics of a change

- **Never work on `main`.** Branch per feature (e.g. `reply-to-messages`),
  open a PR against `main`.
- **Squash-merge** (`gh pr merge --squash --delete-branch`) — multiple commits
  on your branch are fine and encouraged; they become one clean commit on
  `main`. Prefix commits by area: `web:`, `server:`, `ios:`, `admin:`,
  `docs:`, …
- **Tests go with the change.** `go test ./...` and `npm test` must pass; pure
  logic gets pulled into testable modules rather than buried in DOM code. Any
  change to chat events must keep the **event vectors**
  (`test/event-vectors/`) passing on both web and native — they are the spec,
  not snapshots, and drift between platforms is a hard error.
- **User-visible changes add a changelog entry** — a short, member-facing note
  in `changelog/<date>-<slug>.md` (one file per change, so parallel PRs never
  conflict). Native-only changes hold their entry until a release is minted.
- **Accessibility is a shipping requirement** (WCAG 2.2 AA — see
  `docs/accessibility.md`), not a follow-up task.

Build and test commands, and the rest of the day-to-day detail, live in
[CLAUDE.md](CLAUDE.md) — it's written for agents but it's the contributor
manual for humans too.

## Web and native move together

The web client and the native iOS/macOS apps are one product. A feature that
lands on one should land on the other **in the same change** wherever you can
manage it — shared logic in `ios/LChatCore`, thin per-platform UI, and the
event vectors keeping the two sides honest. When effort must be sequenced,
iOS comes first and the Mac follows. If you genuinely can't do both sides,
say so in the PR so the gap is a known, tracked thing rather than silent
drift.

## Governance, plainly

Right now the project's stewards are **Paul Campbell and James Adam**. They
review and merge PRs, set product direction, and steward the licence. There is
no formal governance beyond that yet — no committee, no voting, no ladder. As
the contributor base grows we expect to work out how decisions get made, how
new contributors gain merge rights, and what more formal stewardship looks
like; when that exists it will be written down here.

There are also early ideas about hosted/cloud offerings, which may eventually
involve money changing hands. None of that exists yet, and nothing about it
changes the licence bargain above: the software stays open, whoever hosts it.

Be kind, assume good faith, and argue about the work rather than the person.
That's the whole code of conduct for now; if the project grows to need a
formal one, it'll get one.
