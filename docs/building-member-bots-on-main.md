# 🤖 Building member bots on top of main — a handoff

**Purpose.** A prototype branch (`member-bots`, + `integrations` on top) built
"members create their own autonomous bots" against an *older* main. Main has
since shipped **member apps** (#397) — a different, more mature feature. This
document is the bridge: what to build on top of *current* main to get the
autonomous-bot capability, which prototype pieces to lift, which to re-derive,
and the one architectural decision to make first.

Read this, then `docs/member-bots-design.md` (the full end-to-end design) for
depth. All prototype code referenced by SHA lives on the `member-bots` /
`integrations` branches (keep them until this lands).

---

## 1. The organizing principle: apps vs bots are two axes

Main's member apps and this prototype's member bots sound like the same thing
("members make stuff by asking a bot"). They are **complementary, not
competing** — and stating the split crisply is the most important thing here,
because every design question downstream resolves against it:

| | **Member apps** (main, shipped) | **Member bots** (this work) |
|---|---|---|
| What it is | an interactive **surface** you open | an autonomous **agent** that messages you |
| Runs | only while a member has it open (foreground) | on a schedule / on events, unattended |
| Network | **none** (sandbox CSP `connect-src 'none'`) | fetches feeds/APIs (via the sidecar) |
| Execution | in an opaque-origin sandboxed iframe, on-device | in the bot sidecar (holds keys + the model) |
| Example | a habit tracker, a poll, a whiteboard | "news digest every morning", "warn me before a domain expires" |

The original ask that started this — *"a bot that sends me a news summary every
morning from NYTimes, RTE and the Guardian"* — is **fundamentally a bot**:
network + schedule + unattended. Main's member apps **cannot** do it (no
network, no autonomous execution, `ctx.schedule` only re-delivers a
client-encrypted blob into a thread — it never runs app logic server-side).
That's not a gap to close in the app model; it's the other axis. Build it as
bots.

Product rule of thumb to carry into the code: **apps are surfaces you open;
bots are agents that message you.** A habit tracker is an app. A morning digest
is a bot. When something could be either, ask "does it need to act when nobody's
looking?" — yes → bot.

---

## 2. The key discovery: main's app-builder IS the template

The prototype built its bot-builder as a *parallel* stack. But `origin/main`'s
member-app builder (`internal/bot/appbuild.go`) is **structurally the same
machine** you need for bots, and it's the more evolved version. Mirror it rather
than porting the prototype's `factory.go` wholesale. The shared pattern:

- **Brain hook.** `modelReply` scans the model response for a `tool_use` block
  (main: `create_app`; you add: `create_bot`), parses+validates it, and launches
  a goroutine. The prototype's `create_bot` did exactly this — same seam.
- **Live status.** `actionLine` (runtime.go) — one `/me`-style line updated in
  place ("🔨 Building…" → "✅ …"). Reuse for bot creation.
- **Storage = an instance-key-encrypted blob the member owns.** `appbuild.go`
  fetches+unwraps the instance key, encrypts `{source, manifest}`, and
  `PUT /api/member-apps/{id}` with `owner_id = requesterUID`. The server stores
  an opaque blob and learns only `(id, author, owner, size, times)`.
- **Ownership enforced in the sidecar**, not the server (the server can't read
  plaintext): `putMemberAppHandler` allows an **agent** to set `owner_id` to the
  member it's building for (`memberapps.go`: `if s.db.isAgent(uid) &&
  s.db.userExists(body.OwnerID)`), and overwrite is author-or-owner.

This last point is the crux of the architecture decision below.

---

## 3. The one decision to make first: identity model

A member's bot can be built two ways. **Decide this before writing code.**

### Option A — a member bot is a new E2EE identity (what the prototype built)

Each bot is a real member: its own keypair, device token, roster row, minted via
a new `POST /api/agents`, hosted in the sidecar by a `Supervisor` watching a
session directory; its charter lives as encrypted events in its DM with the
owner.

- **Pros:** membership *is* the capability boundary (a bot decrypts exactly the
  threads it's wrapped into); the bot "is someone" with a real DM; per-bot key
  isolation is crisp.
- **Cons:** heavy surface — member-minting endpoint, per-owner quotas, a kill
  switch (soft-disable), a supervisor process, and the "one Eleven" mute dance
  so the builder bot and the scripted flow don't collide. New `users` columns
  (`created_for`, `disabled`).

### Option B — a member bot is a charter blob the member owns, run by the existing sidecar (recommended v1)

A member's "bot" is a **charter** (persona + schedule + task + grants) stored
exactly like a member app: an instance-key-encrypted blob in a new
`member_bots`/`member_charters` table, `owner_id = the member`, written by the
existing Eleven sidecar. No new identity. The existing bot runtime gains a
**scheduler** that loads due charters and runs their task, posting the result
into a dedicated thread (as Eleven, or as a lightweight named persona).

- **Pros:** mirrors `member_apps` almost exactly (reuse the whole storage +
  ownership + versioning pattern); **no** minting endpoint, quotas, supervisor,
  or mute dance; dramatically less new surface; in main's grain.
- **Cons:** the bot isn't a distinct roster member (it posts under a persona,
  not its own keypair); weaker per-bot key isolation (Eleven can read every
  charter's thread — but Eleven is already in those threads, so this is not a
  new disclosure). Autonomous execution still means the sidecar holds plaintext
  during a run — same trust note as any AI bot today.

**Recommendation: ship Option B first.** It's the smaller, main-grained build,
and it delivers everything the original ask needs (owned, editable, autonomous,
posts to you, previewable). Keep Option A's identity model as a *later* step if
"a bot is a distinct member you can @mention and add to groups" becomes a real
requirement. Crucially, **almost every valuable mechanism below is
identity-model-agnostic** — the task loop, fetch, cards, discovery, the
drafting-table preview, scoped grants — so you lift those either way, and only
the *creation/hosting* differs between A and B.

---

## 4. What main already gives you (the substrate — don't rebuild)

- **The schedule store + sweep.** `POST/GET/DELETE /api/schedule` +
  `go s.runScheduler()` (5s `time.Tick` → `sweepDueScheduled`, `miniapps.go`).
  It moves a client-encrypted "future message" into the thread log at `deliver_at`
  and pushes it. **This is your alarm clock.** The prototype's schedule trigger
  fires by scheduling an encrypted `bot.tick` into the bot's own thread and
  reacting when the sweep delivers it — works on main unchanged, *no server
  change needed for the trigger itself.*
- **Instance-key wrap/unwrap** (`/api/instance-key`, `e2ee.UnwrapThreadKey`) so a
  bot can encrypt member-visible content — `appbuild.go` already does this;
  copy its `instanceKey` helper.
- **`actionLine`** for live build/run status.
- **`postText` / `POST /api/messages`** for a bot to post without a socket.
- **The typed-payload chokepoint** — `runtime.go` `processMsg`, the line
  `if p.Type != "" { return }` (≈ runtime.go:349). Today only `connect.op` /
  `connect.oauth` are handled just above it; **everything else typed is dropped
  here.** This single line is where a generalized `handleTyped` switch hooks in
  (for `bot.tick`, `builder.approve`, `charter.set`, `tool.call`, etc.).
- **`connect.go`'s service-agnostic wire shape** (`connectPayload`, `grant`
  sealed to the bot) — the handlers are DNSimple-hardcoded, but the wire is
  ready to generalize (see the integrations work, §7).
- **The member-app ownership model** (agent sets `owner_id`) — the exact pattern
  for Option B's charter storage.

## 5. What's genuinely missing (you will add)

Confirmed absent on current main: a `silent` message flag; a generalized typed
dispatch; a schedule **trigger** / task **action** in the recipe palette; a
tool_result loop in the conversational brain (and the anthBlock thinking fields
that a loop requires); cards; feed discovery; the drafting-table preview; the
integrations registry/executor/scoped-grants. And — **only if Option A** —
`POST /api/agents`, `users.created_for`, `users.disabled`, quotas, a kill
switch, a supervisor.

---

## 6. Fix these two regardless of anything else (they bite main too)

1. **anthBlock must carry thinking blocks — the moment you add any tool loop.**
   Main's `anthBlock` (internal/bot/anthropic.go) has no `thinking` / `signature`
   / `data` fields. Main's conversational brain is single-shot so it doesn't hit
   this *yet* — but the instant you add a `tool_use`/`tool_result` round-trip
   (the task action, feed discovery), echoing the model's assistant turn back
   without the thinking payload is a hard `400: messages.N.content.0.thinking.thinking:
   Field required`. Prototype fix: **`37fb7fb`** (adds `Thinking`, `Signature`,
   `Data` to `anthBlock`; regression test scripts a thinking block). Apply it
   *with* the first tool loop, not after.
2. **join.js trusts a stored session the server may have forgotten.** After an
   instance reset (or this device's removal), main's `join.js` (`loadSession()`
   at ≈116/150/176) routes a valid invite down the "you're already in" adopt
   path, which then dies with a misleading "invite has been used or is no longer
   valid." Prototype fix: **`7730b56`** (a `liveSession()` that verifies the token
   against `/api/me` and drops it only on a definitive 403). Standalone, applies
   cleanly, worth cherry-picking on its own merits.

---

## 7. The port table (prototype SHA → what → conflict → verdict)

Identity-model-**agnostic** (lift for either A or B):

| SHA | What | Conflicts with main? | Verdict |
|---|---|---|---|
| `37fb7fb` | anthBlock thinking fields (400 fix) | clean add | **port first**, with any tool loop |
| `7730b56` | join session liveness | clean add | **port standalone** |
| `9c60a07` (+ schedule parts of `f766b37`) | recipe v2: `on:"schedule"` trigger + `action:"task"` (fetch tool, budgets) | extends recipe.go `On`/`Action`/`validate()` — main's recipe.go is close to the version this was written against; re-apply, don't blind-cherry-pick | **port, re-derive against main's recipe.go** |
| `f766b37` (silent flag + typed routing) | `silent` on POST/WS messages; generalize the typed dispatch at the `p.Type != ""` chokepoint | touches main.go/hub.go/runtime.go which have moved | **re-apply by hand** at the documented hooks |
| `8319e11` + `dbeedbc` | **Cards**: web `cards.js`, Go `card.go` validator, Swift `CardView`, `test/event-vectors/cards.json` | pure additions, cross-platform, no conflict | **port near-verbatim** (high value, low risk) |
| `0415f07` | feed discovery (`discover_feeds`) + the brain's bounded tool_result loop | needs the loop + `37fb7fb` | **port together** |
| `ae2143b` + `37dbce0` | drafting-table preview: dry-run a draft, `builder.draft` panel (`web/static/apps/builder.js`), the "no Create button on a failed run" gate | new app + a `previewDrafts` hook in the create path | **port**, adapt the create-path hook to whichever identity model |
| `f21d799` + `dbe9eb8` + `0f4f512` | **Integrations**: manifest registry (`integrations/`), pinned executor, `connect.op` v2 with read/write **scoped per-bot grants**, brain `service_op` → confirm chips, `GET /api/integrations` + broker `GET /registry`, web catalog | main's connect.go is still DNSimple-hardcoded with the same service-agnostic wire — generalizes cleanly | **port** (this is "bots use connections as tools") |

Identity-model-**specific** (only if you choose Option A):

| SHA | What | Verdict |
|---|---|---|
| `3bd58e8` | `POST /api/agents` (member-minted identity), `factory.go`, `supervisor.go`, `session.Owner`, charter-as-DM-events, web consent chips | **reference only** — re-derive against main; for Option B this is replaced by a `member_bots` blob table mirroring `member_apps` |
| `f8bbb35` | governance: admin panel, per-bot kill switch (`users.disabled`), write rate limits (`ratelimit.go`) | **port the rate limits** regardless; the kill switch/panel only if Option A |
| `bd6261f` + `e74cc37` | **one-Eleven** (scripted welcome runs inside the live agent's DM; `flow.state` mutes the brain) + **`/skip`** (bail out of onboarding) | onboarding-quality; port if you adopt the welcome-in-Eleven's-DM pattern. `/skip` (`e74cc37`) is a clean, useful standalone. |

---

## 8. A concrete build sequence (each phase shippable)

1. **Bug fixes, standalone.** `7730b56` (join) now; `37fb7fb` (thinking fields)
   staged for phase 3.
2. **Cards.** Port `8319e11` + `dbeedbc`. Pure addition; gives bots a rich
   message format on web + native immediately. Ship.
3. **Recipe v2 + the task action + the tool loop.** Re-derive `9c60a07` against
   main's recipe.go: add `on:"schedule"` (fires via a `bot.tick` scheduled into
   the bot's thread — reuse main's `/api/schedule`) and `action:"task"` (the
   fetch tool, budgets, the card tool). Apply `37fb7fb` here. Add feed discovery
   (`0415f07`). Now an *operator-authored* charter can run a news digest — prove
   the whole autonomous loop before any member-facing creation exists.
4. **Member creation (Option B).** New `member_bots` table + endpoints mirroring
   `member_apps` (instance-key blob, agent-sets-owner). A `create_bot` brain tool
   mirroring `create_app`. The scheduler loads due charters and runs their task.
   The member's bot posts into a dedicated thread. This is the headline.
5. **The drafting-table preview.** Port `ae2143b`/`37dbce0`: dry-run the draft,
   show design + sample output in the `builder.js` panel, gate the Create button
   on a successful run.
6. **Integrations.** Port `f21d799`/`dbe9eb8`/`0f4f512`: the registry + executor +
   read/write scoped grants + `service_op` chips + the catalog. Bots-use-
   connections-as-tools; "@eleven register blip.com" with a confirm chip.
7. **Governance + polish.** Rate limits (`ratelimit.go` from `f8bbb35`) always;
   quotas + kill switch + admin panel as the feature grows.

---

## 9. Open product questions for Paul (decide before/early in the build)

- **Option A vs B** (§3) — the load-bearing call.
- **Cards vs an app-view for bot output.** A bot's digest could render as a card
  (a rich *message*) or as a member-app *view* it writes into. Cards are simpler
  and the right default for "a message that renders richly"; revisit if bots want
  interactive surfaces (then they'd *build an app* and post a link to it — the two
  axes meeting).
- **Standing (autonomous) integration grants.** The prototype did one-shot
  interactive grants (a tap per write). Unattended writes (auto-renew a domain at
  midnight) need a standing grant — deliberately deferred, needs a reviewed
  answer for unattended spending. Keep writes interactive-only in v1.
- **Where a bot's charter is editable** — in its thread by conversation (mirrors
  member-apps' "ask the bot to change it") is the natural fit for Option B.

---

## 10. Reference material

- **Full design** (why each piece is shaped as it is, the E2EE reasoning, the
  trust model): `docs/member-bots-design.md` (this branch).
- **Integrations design**: `docs/integrations.md` (`integrations` branch).
- **Prototype code**: branches `member-bots` and `integrations` — all SHAs above
  resolve there. All three test suites (Go, `npm test`, `swift test`) are green on
  both branch tips.
- **What main has** (the baseline this plan targets): member apps —
  `docs/member-apps.md`, `docs/building-member-apps.md`, `internal/bot/appbuild.go`,
  `memberapps.go`, `web/static/sandbox*.js` on `origin/main`.
