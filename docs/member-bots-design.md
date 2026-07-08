# 🤖 Bots you ask for in chat — member-made bots, charters, cards, and the tool lane

Status: **design exploration** (unattended session, 2026-07-07). Nothing here is
built. This is the end-to-end answer to: *"I DM Eleven and say 'make me a bot
that sends me a news summary every morning at 9am from NYTimes, RTE and the
Guardian' — and it happens, on web and native, without weakening the E2EE
rule."* It builds on four existing designs and extends each by one deliberate
notch: `docs/bots.md` (identities, governance, the plain-English-builder
roadmap), `docs/bot-recipes.md` (behaviour as data), `docs/conversation-scripts.md`
(one schema, per-platform interpreters), and `docs/connected-services.md`
(time-boxed grants, typed request/result payloads).

## TL;DR

A member-made bot is **not a new process, not new code, and not a new server
feature class**. It is:

1. **An identity minted on demand** — one new member-token endpoint
   (`POST /api/agents`) lets the sidecar create a real E2EE bot identity
   (keypair + device token + roster row), quota'd per owner, behind an admin
   toggle. This is the *only* substantive server change in the whole design.
2. **A charter** — the bot's behaviour as data: recipe schema v2, adding a
   `schedule` trigger and a `task` action (model run + a closed set of tools +
   budgets). Charters are stored **as encrypted events in the bot's DM with its
   owner** — the transcript is the audit log, the folded state is the config,
   and "edit the bot" is just more conversation.
3. **The tool lane** — typed `tool.call` / `tool.result` payloads (the
   `connect.op`/`connect.result` pattern, generalised) let bots use host tools
   (fetch, schedule, memory) and *each other* as tools — sandboxed to the
   instance, membership-scoped, loop-guarded, and recorded in the encrypted log.
4. **Cards** — a small, bounded, declarative UI schema for bot-authored
   content (think Slack Block Kit, not React). A card rides *on* a chat
   message; web renders it in `chat.js`, native renders the same JSON in
   SwiftUI. Fail-closed: an old client shows the message's plain-text fallback.
5. **The builder** — Eleven gets real tools (`draft_bot`, `update_charter`,
   …). It drafts the charter, presents a human-readable summary with a
   **[Create 🌅] consent chip**, and only a tap creates anything.

The server stays blind throughout: it stores ciphertext, wrapped keys,
`(thread, time)` pairs for schedules, and one new plaintext fact it already
half-knows — that a bot exists and who owns it (the social graph it already
sees). All execution — model calls, fetches, tool dispatch — happens in the
existing per-instance sidecar, which already holds bot keys and the Anthropic
key by design.

---

## 1. What already exists (why this is a short bridge, not a moonshot)

The exploration found the substrate is ~80% built or committed-designed:

| Need | Exists today | Where |
|---|---|---|
| Bot = ordinary E2EE member (keypair, device token, roster row, badge) | ✅ shipped | agent invites → `lchat bot provision`; `internal/bot/session.go` |
| One process hosting many bot identities | ✅ shipped | `lchat bot run a.json b.json …` — one `Engine` per identity |
| Behaviour as data, fail-closed, bounded palette | ✅ shipped (v1) | `internal/bot/recipe.go`, `docs/bot-recipes.md` |
| Encrypted scheduled delivery (server sees thread+time only) | ✅ shipped | `POST /api/schedule`, 5s sweep → ordinary `msg` frame + push (`miniapps.go`) |
| Encrypted per-thread state with optimistic versioning | ✅ shipped | `GET/PUT /api/threads/{id}/state` |
| Bots creating threads + wrapping keys to members | ✅ proven | Eleven's Node welcomer creates DMs (`agent/eleven.mjs:157-198`); Go has `e2ee.WrapThreadKey` |
| Bots posting without a socket | ✅ shipped | `POST /api/messages` — built for "bots, cron jobs and webhooks" |
| Typed request/result RPC over encrypted messages | ✅ shipped | `connect.op` / `connect.result` with `rid` correlation (`internal/bot/connect.go`) |
| Time-boxed credential grants sealed to a bot | ✅ shipped | connected services (`SealForPub`, grant `{service, token, exp}`) |
| Model tool-use from the sidecar | ✅ shipped (chips) | `chipTools()` in `brain.go` — schema-validated `tool_use` blocks |
| One schema, two interpreters (web + Swift), fixtures as the contract | ✅ pattern proven | conversation scripts; event vectors (`test/event-vectors/`, `EventVectorTests.swift`) |
| "Users can create bots" governance sketch | ✅ designed | `docs/bots.md` § Governance (toggle, caps, consent moment, kill switch) |
| Native app-thread routing seams + decrypted native folds | ✅ shipped | `ThreadListView.chatSurface`, `NativeChatView` feed switch, `ChatFeedModel` |

What does **not** exist, and is the actual work:

1. A non-admin way to mint a bot identity (today: admin token only).
2. A `schedule` trigger and a `task` (model + tools) action in recipes.
3. Any bot-to-bot communication (hard-blocked by never-reply-to-agents).
4. Any cross-platform declarative UI (native renders app Interfaces in a WKWebView; iOS doesn't even split).
5. Eleven having tools beyond theme chips.

Each of those is one of the five pieces below.

---

## 2. Design principles (inherited, not invented)

- **The E2EE rule is load-bearing.** Everything user-authored here — prompts,
  source URLs, schedules' contents, generated summaries, tool traffic — is
  content, so it is encrypted client-side (where "client" includes the
  sidecar, an ordinary E2EE member). The server's new knowledge is limited to:
  a bot row exists, who owns it, and the already-accepted `(thread, time)`
  schedule metadata.
- **Small sibling schemas, never one grand one.** The repo already holds this
  line explicitly (conversation scripts ≠ recipes ≠ mini-apps). This design
  adds two siblings — **charters** (recipes v2, sidecar-executed) and **cards**
  (rendered documents, client-interpreted) — and deliberately does *not* unify
  them with flows or with mini-app JS.
- **The palette is the capability boundary.** A charter can only name verbs
  the schema has; an out-of-palette idea has no spelling. Loading fails
  closed. Growth = adding a verb = a code change + review. (Verbatim from
  `docs/bot-recipes.md`; it is the whole sandboxing story and it already
  works.)
- **Familiar first.** Users already know this shape: Slack workflows +
  Block Kit, Discord bots, Shortcuts automations. `/`-commands, consent
  buttons, "only visible to you" replies. Nothing novel at the surface.
- **A command invokes a response in place**; navigation is always the user's
  tap on an action chip. Creating a bot is a *conversation* that ends in a
  consent chip, not a wizard and not a silent side effect.
- **Behaviour is data; engines are code.** A member-made bot is a row of data
  executed by the one audited engine. No user code ever runs in the sidecar,
  and no user code is ever served to other members' browsers (that trust
  cliff — `custom_apps` — stays admin-only and is *not* this feature).

---

## 3. Piece one: identities on demand — `POST /api/agents`

**Decision: every member-made bot is a real, separate E2EE identity** (its own
keypair, device token, roster row) — not a persona of Eleven. The sandbox *is*
membership: a bot can decrypt exactly the threads it's been wrapped into, so
"what can Dawn read?" has the same crisp answer as for any member. Deleting
the bot is removing a member. The alternative (personas sharing Eleven's
keypair) would make every persona able to read every other persona's threads —
a sandbox in name only.

Today an agent identity requires `POST /api/admin/key-invites` (admin token).
The invite machinery exists to ship secrets to *another* party; here the
minter and the claimer are the same sidecar process, so the round-trip
collapses into one self-provisioning call:

```
POST /api/agents
{ token: <a vetted agent's device token>,
  label: "Dawn", glyph: "🌅",
  owner_user_id: "<the requesting member>",
  public_key: "<the new bot's P-256 point, generated in the sidecar>" }
→ 200 { user_id, device_token }
```

Server-side rules (all small, all in the existing `users`/`bot_configs`
vocabulary):

- Gated by a new admin setting `member_bots_enabled` (default **off**) — the
  `usersCanInvite()` pattern, exactly as `docs/bots.md` § Governance sketched.
- Caller must be a **vetted agent** (`is_agent=1 AND available_to_members=1`)
  — i.e. Eleven/Claude, the identities the admin already chose to expose. A
  browser could be allowed later; v1 keeps minting inside the sidecar.
- `owner_user_id` must be a real member; it lands in a new
  `users.created_for` column. Quotas hang off it: default **3 bots per
  member** (configurable), plus a per-instance cap. Owner metadata is social
  graph, which the server already sees — no new plaintext class.
- The new row gets `is_agent=1`, `available_to_members=0` (member-made bots
  are **not** in the Helpers catalog and do **not** get the vetted-agent full
  roster read — they see only their threads' members), `kind` self-declared
  as usual, and the label uniqueness-checked against the roster (Claude /
  Eleven / Announcer reserved).
- `DELETE /api/agents/{id}` — allowed to the owner (member token) and the
  admin. Revokes the device token, removes memberships, and the sidecar drops
  the engine and cancels pending schedules.

The sidecar writes the resulting `dawn.session.json` next to its existing
session files and spawns an `Engine` in-process. `lchat bot run` gains a
`-dir` mode (load every session in a directory, watch for new ones) so a
created bot survives restarts with zero operator action. **No new process, no
deploy, no DNS, no systemd** — creating a bot is a database row plus a file.

> **v1 containment rule:** a member-made bot may only be a member of threads
> that include its owner (its DM, and later, groups the owner explicitly adds
> it to — see § Consent). This one rule makes the blast radius of everything
> below "the owner's own conversations" while the machinery matures.

## 4. Piece two: charters — recipe schema v2

A **charter** is the recipe schema grown to cover self-initiated, tool-using
behaviour, keeping the fail-closed, first-match-acts engine. Illustrative —
Dawn's charter:

```json
{
  "schema": 2,
  "name": "Dawn",
  "glyph": "🌅",
  "persona": "You are Dawn, a concise morning-news assistant. Warm, brief, no fluff.",
  "rules": [
    { "on": "schedule", "at": "09:00", "tz": "Europe/Dublin", "repeat": "daily",
      "action": "task",
      "task": {
        "prompt": "Fetch today's headlines from each source. Write a 6-10 item summary grouped by theme; note which outlet each item is from. Produce a card.",
        "tools": ["fetch"],
        "post": { "to": "owner-dm", "card": true,
                  "notice": { "title": "🌅 Morning news", "body": "Your summary is ready" } }
      } },
    { "on": "message", "action": "builder" },
    { "on": "message", "action": "model" }
  ],
  "capabilities": {
    "fetch": { "allow": ["https://rss.nytimes.com/…", "https://www.rte.ie/feeds/…",
                          "https://www.theguardian.com/…/rss"] }
  },
  "budgets": { "modelTokensPerDay": 200000, "toolCallsPerTask": 12,
               "messagesPerHour": 6, "minScheduleInterval": "15m" }
}
```

New in v2, each earning its place from the walkthrough scenario:

- **`on: "schedule"`** — the trigger `docs/bots.md` left open ("in-sidecar
  timer vs platform cron"). Answer: **the server's existing scheduled-message
  queue is the alarm clock.** The sidecar schedules an encrypted
  `{type:"bot.tick", rule, next}` event into the bot's own **self-thread**
  (its private workspace — sole member, so no human is disturbed and no push
  fires, since bots hold no push subscriptions). When the sweep delivers it as
  an ordinary `msg` frame, the rule fires and the sidecar re-arms the next
  occurrence. This survives sidecar restarts for free (the queue is
  server-side, `catchUp()` already replays missed frames on reconnect), costs
  zero new server surface, and the server learns only the `(thread, time)`
  pair it already learns for every reminder. Timezone math stays in the
  sidecar; the server sees an epoch.
- **`action: "task"`** — a bounded agentic run: build the prompt (persona +
  task prompt + fetched material), call the model with the charter's tools
  exposed as Anthropic `tool_use` schemas (the `chipTools()` machinery,
  generalised), execute tool calls **only from the closed capability set**,
  and post the result where `post` says. Hard stops: `toolCallsPerTask`,
  `modelTokensPerDay`, a wall-clock cap. A task that exhausts a budget posts
  an honest "I ran out of budget" line rather than failing silently.
- **`action: "builder"`** — the self-editing floor (§ 7): the bot can propose
  charter changes in its own DM, gated on a consent chip.
- **`capabilities`** — the declared, enumerated I/O surface. v1 verbs:
  - `fetch` — HTTPS GET only, **allowlist required** (a charter with no
    allowlist has no network), SSRF-guarded like `unfurl.go` (private-IP
    block), response size/time caps, RSS/Atom preferred with a
    readability-extract fallback for plain pages.
  - `schedule` / `unschedule` — the bot's own future events (already just
    member endpoints).
  - `remember` / `recall` — a small encrypted key-value memory in the bot's
    self-thread state slot (the existing 256 KiB `thread_state` machinery;
    this is `docs/bots.md` capability-tier 3's "encrypted per-thread store").
  - `connected:<service>` — use a connected-service grant sealed to this bot
    (§ 6).
  - `bot:<name>` — call another bot as a tool (§ 6).
- **`budgets`** — sidecar-enforced, admin-cappable. Model spend rides the
  operator's `ANTHROPIC_API_KEY`, so budgets are policy, and the admin console
  states the ceiling.

**Where a charter lives: as encrypted events in the bot↔owner DM.** The
builder (Eleven, or the bot itself) emits `charter.set` events — full
revisions, folded newest-wins, snapshotted via the existing thread-state
mechanics. Consequences, all good:

- The server cannot read charters (they're user content: prompts, URLs,
  schedules — exactly the class the rule protects).
- The DM transcript **is** the audit trail: every revision, every consent
  chip, every task result is one scroll away. "What did my bot do and why" is
  answered by the product's core surface, not a new admin page.
- Editing from any device — or from native — is just conversation; there is
  no config file a user can't reach.
- The sidecar rebuilds a bot's behaviour after restart by unwrapping the DM's
  thread key and folding — the same path it already uses for everything else.
- Fail-closed carries over: a `charter.set` that doesn't validate is folded
  as "invalid revision"; the bot answers messages with "my current
  instructions don't validate — ask me to fix them" and does nothing else.

## 5. Piece three: cards — one UI schema, two renderers

The "custom view every morning" must render on web **and** native, and the
repo already rejected the two extreme answers: user-authored JS everywhere
(the `custom_apps` trust cliff — code served to every member's browser), and
webviews forever (the native direction exists precisely to leave them). The
proven middle path is the conversation-scripts move: **a small declarative
document + one interpreter per platform, fixtures as the contract.**

A **card** is a bounded JSON document that rides *on an ordinary chat
message*:

```json
{ "type": "chat", "name": "Dawn", "text": "Morning summary: RTÉ leads with the budget…",
  "card": {
    "schema": 1,
    "blocks": [
      { "b": "heading", "text": "Tuesday 7 July", "sub": "NYT · RTÉ · The Guardian" },
      { "b": "section", "title": "Ireland", "blocks": [
        { "b": "item", "text": "Budget talks resume as coalition splits on USC cut", "source": "RTÉ", "url": "https://…" },
        { "b": "item", "text": "Dublin Airport cap ruling expected Thursday", "source": "The Guardian", "url": "https://…" } ] },
      { "b": "section", "title": "World", "blocks": [ "…" ] },
      { "b": "kv", "rows": [["Reading time", "3 min"], ["Items", "9"]] },
      { "b": "chips", "chips": [ { "label": "More like this", "emit": { "type": "dawn.feedback", "v": "more" } },
                                  { "label": "Open sources", "menu": true } ] }
    ]
  },
  "notice": { "title": "🌅 Morning news", "body": "9 items · 3 min read" } }
```

- **Block palette v1** (bounded counts, bounded nesting — one `section`
  level): `heading`, `text` (rendered through the existing `richTokens`
  pipeline — XSS-safe by construction), `item` (text + source + link), `list`,
  `kv`, `image` (an encrypted blob id, the existing attachment machinery),
  `divider`, `section`, `chips`. That palette covers a news digest, a domain
  table, a weather card, a standings board — and *deliberately* cannot express
  an app. Interactivity is exactly one shape: a chip either opens a URL or
  emits a typed event the bot (or an app fold) handles. This is Block Kit's
  lesson: documents-with-buttons cover the long tail; real apps stay code.
- **Fallback is mandatory.** `text` must carry a readable plain rendering.
  Old clients, the NSE banner, sidebar previews, and quote-replies all use it;
  a client that doesn't know `card` (or meets an unknown block / schema major)
  shows the text. Fail-closed, additive evolution — the conversation-scripts
  delivery rules verbatim.
- **Web renderer:** a pure `cards.js` module (like `format.js` — Node-testable),
  called from the chat bubble renderer in `apps/chat.js` when a payload
  carries `card`. DOM built with `createElement`/`textContent`, styled with
  the theme variables.
- **Native renderer:** `CardView(card:) -> some View` in `LChatCore`, next to
  `RichText.swift` (the existing shared-spec-per-platform precedent), wired
  into `MessageBubble`. iOS first, Mac in the same change (the parity rule).
- **The contract:** `test/event-vectors/cards.json` — payloads plus the
  normalised block tree each renderer must derive (parse/validate/fallback
  decisions, not pixels). Web tests in `test/`, Swift tests in
  `LChatCoreTests`, exactly the shipped vector pattern.

Because a card is *on a message in a normal DM*, the native story needs **no
app-Interface work at all** for the headline scenario — `NativeChatScreen`
and `NativeFeedView` already render this thread; they just learn one new
bubble body. The deferred-but-natural follow-up: a generic **card-thread
companion view** — the bot's thread offers an Interface that renders the
latest card full-pane (and a back-stack of prior ones), reusing the existing
`Chat | Split | Interface` machinery. That is presentation, not new state: the
cards are already in the fold.

## 6. Piece four: the tool lane — bots using tools, and each other

Three layers, innermost first:

**Host tools** (fetch, schedule, remember, model) are sidecar functions
dispatched in-process from a `task` run, subject to the charter's
`capabilities` + budgets. No wire format needed; they're the same trust
domain.

**Connected services**: the existing machinery is already the right shape —
a grant `{service, token, exp}` sealed to the bot's public key, the bot acting
only inside the window. Two modes per `docs/connected-services.md`:
one-shot grants for interactive ops, and **standing windows** for autonomous
charters ("warn me before my domains expire" genuinely needs one). A charter
declares `capabilities: { "connected:dnsimple": {} }`; at creation/edit
time the builder makes this a *separate consent line* with its own chip
("Dawn will be able to read your DNSimple domain list until you disconnect —
Allow?"), and the owner's client seals the grant. Expiry warnings surface in
the DM before a window closes (the doc's own "warn before a window closes").

**Bot-to-bot.** The never-reply-to-agents wall stays — for *chat*. It exists
to stop two brains ping-ponging prose, and it's load-bearing. Orchestration
gets a separate, typed lane, generalising `connect.op`/`connect.result`:

```
caller bot  → { "type": "tool.call",   "rid": "…", "tool": "dnsimple.domains",
                "args": { }, "hops": 1 }                        (encrypted, shared thread)
provider bot→ { "type": "tool.result", "rid": "…", "ok": true, "data": { } }
```

- **Routing change** in `runtime.go`: typed capability payloads
  (`tool.*`, `connect.*`) are routed *before* the agent-author drop (today the
  drop comes first, which is also why even `connect.*` from an agent would be
  discarded). The chat handler never sees them, so the anti-ping-pong property
  is preserved by construction: providers answer tool calls with results,
  never with prose.
- **Scope = membership + declaration.** A caller may invoke `bot:X` only if
  (a) its charter names it, (b) both bots share a thread (the encrypted log of
  which is where calls/results land — the audit trail again), and (c) X's
  charter `provides` that tool to this caller class (owner-only / named bots /
  any instance bot). Built-ins like Eleven provide curated tools
  (e.g. `dnsimple.*` once connected) rather than every bot re-implementing
  service code.
- **Loop and load guards:** `rid` correlation with timeouts; a `hops` counter
  capped at 2 (an orchestrator may call a provider; providers don't chain);
  per-(caller, provider) rate limits; every call debits the caller's task
  budget.
- **v1 implementation is in-process.** All the instance's bots live in one
  sidecar, so dispatch is a registry lookup — but the *wire shape is still
  written to the shared thread* (as non-rendering events), so the audit
  property holds now and the same format extends to split sidecars later
  without a redesign.

One supporting server nicety: a **`silent: true`** flag on posted messages
(mirroring the existing `ephemeral` flag: stored and broadcast, but skipped by
push). Tool traffic and `charter.set` events are persistent-but-invisible;
today they'd ping the owner's phone with an undecodable banner. The server
learns one bit ("this message shouldn't buzz anyone") — the same metadata
class as `ephemeral`, which already exists.

## 7. Piece five: the builder — Eleven grows hands

Today Eleven's only tools are theme chips. The builder adds a second
tool family to `brain.go`'s tool list, active in DMs with a human:

- `draft_bot { name, glyph, charter }` — validate + hold a draft.
- `revise_draft { charter }` — iterate before creation.
- `list_bots {}` / `update_charter { bot, charter }` / `delete_bot { bot }` —
  post-creation management (also the floor for the bot's own
  `action: "builder"`, minus create/delete).

The interaction contract (the consent moment from `docs/bots.md`, made
concrete):

1. The user asks in plain English. Eleven asks the 2–3 questions that
   actually matter (sources? time? just you, or shared?), then calls
   `draft_bot`.
2. Eleven posts the draft **as a card**: name + glyph, what it will do, when
   it will run, *exactly what it can reach* ("will fetch these 3 sites from
   the bot machine — those sites see that machine's address, never your
   phone's"), what it costs ("runs once a day, small model budget"), plus
   chips **[Create Dawn 🌅] [Change something]**. The capability list on this
   card *is* the consent surface — rendered from the charter, not prose the
   model freelances.
3. The tap emits a typed `builder.approve {draft}` event (chips are
   client-whitelisted on both platforms, so approval is a user action, not
   model output). The sidecar then, in order: `POST /api/agents` → spawn the
   engine → **Dawn creates her own DM with the owner** (the Eleven-welcomer
   precedent: generate thread key, wrap to both pubkeys, `POST /api/threads`)
   → Dawn emits `charter.set` (silent) → Dawn schedules her first tick → Dawn
   says hello, stating her own charter in one line.
4. Eleven closes the loop: *"Meet Dawn 🌅 — she'll post your first summary at
   9:00 tomorrow. Ask her directly to change anything."* with an
   **[Open Dawn]** action chip (navigation stays the user's tap).

Editing is the same shape, smaller: "Add thejournal.ie" in Dawn's DM → her
`builder` action proposes the one-line diff as a card with **[Update]** →
`charter.set` v2 → tomorrow has four sources. No admin, no deploy, no Eleven
even — a bot can tend its own charter within the palette, and *only* within
it: the builder emits data that must validate, so "make yourself able to read
all my groups" has no spelling.

Anthropic-side: this is standard tool use with `input_schema`s (the
hand-rolled client already does it); drafts should use structured output the
same way. Builder conversations default to Sonnet; scheduled digest tasks
default to the charter's model (Haiku for cheap summarisation, admin-capped).

---

## 8. The walkthrough, end to end

**Create.** Paul DMs Eleven: *"Make me a bot that sends me a summary of news
every morning at 9am from NYTimes, RTE and the Guardian."* → Eleven:
one clarifying beat ("Just for you, or the whole space? I'll use each site's
public feed."), `draft_bot`, consent card, **[Create Dawn 🌅]** → tap →
identity minted, DM appears in the sidebar with Dawn's glyph, Dawn says hi.
Total server writes: one `users` row, one thread, two wrapped keys, one
schedule row, a handful of ciphertext blobs. Total new trust: Paul's sidecar
may fetch three public URLs.

**Fire.** 09:00 — the sweep delivers Dawn's encrypted tick into her
self-thread; her engine matches the schedule rule; `task` runs: three feed
fetches (allowlist), one model call under budget, compose card, post to the
DM with a `notice`. Paul's iPhone shows *"🌅 Morning news — 9 items · 3 min
read"* (NSE decrypts the ordinary chat-shaped payload); opening it renders
the card natively via `CardView`; his Mac and the web render the same JSON.

**Edit.** *"Add thejournal.ie"* → diff card → **[Update]** → done.

**Compose.** *"Eleven, make me a bot that warns me 30 days before any of my
domains expire."* → the draft declares `connected:dnsimple` + a weekly
schedule; the consent card carries the extra grant line; on approval Paul's
client seals a standing grant to the new bot; its weekly task calls the
`dnsimple.domains` tool (provided in-process by the connected-services
machinery, recorded as `tool.call`/`tool.result` events), compares expiries,
and speaks only when something's inside 30 days — with a card and a chip
linking to the renewal page. Renewal itself (spending money) stays behind its
own confirm chip, per the connected-services doc.

---

## 9. Trust model — who sees what

| Party | Sees |
|---|---|
| Messenger server | ciphertext blobs; wrapped keys; social graph incl. "bot Dawn exists, owned by Paul, in these threads"; schedule `(thread, time)` pairs; the `silent` bit; nothing of charters, prompts, sources, summaries, or tool traffic |
| The sidecar box | what it already sees for Claude/Eleven, extended to member bots: those bots' private keys, their threads' plaintext, the Anthropic key, in-window service grants — plus **outbound fetches to charter-allowlisted URLs** (new, disclosed: those sites see the box's IP) |
| Anthropic | what it already sees when a bot replies: the thread context of the specific run — plus fetched public page content during tasks |
| Other members | nothing — v1 bots live only in owner threads; a bot entering a group is a visible membership event behind explicit consent (below) |
| The owner | everything, by construction: the charter, its revisions, every task result, and (via a later "activity" toggle) the tool-call log — all in one DM |

Honest costs, stated where users can read them (the consent card, and
`docs/bots.md`'s disclosure style):

- **The sidecar is a bigger target.** It already held keys + plaintext for
  its threads; member bots multiply the threads and add egress. Mitigations
  are the existing ones (outbound-only, movable to a hardened box) plus:
  fetch allowlists with SSRF guards, per-charter budgets, and the
  owner-threads-only containment rule.
- **Prompt injection is real.** A fetched page can tell the model to do
  something else. Containment, not detection: during a task, the tool set is
  **capability-dropped** — no `builder`, no `create`, no grants; output can
  only go where the charter's `post` already points (the owner's DM); fetched
  content is fenced in tagged blocks; tool calls are capped. Worst case
  is a weird summary in your own DM — annoying, not a breach.
- **Group bots need a consent moment** (deferred past v1): adding a bot to a
  group is the loud event `docs/bots.md` already specifies for watchers —
  every member sees it, watcher charters are flagged, and the group can
  remove it. v1 ships without this entirely by keeping bots in owner threads.
- **No forward secrecy on removal** — same as existing bots; the rotate-on-
  leave idea in `docs/bots.md` remains the future hardening for both.

## 10. Manageability — why this stays easy to understand

- **One engine, N charters.** Every member bot is data run by the same
  audited runtime that runs Claude/Eleven. There is nothing to deploy,
  monitor, or patch per-bot; fixing the engine fixes every bot.
- **The DM is the admin console.** Charter, history, results, budget
  warnings, kill switch ("pause yourself") — one thread, readable by exactly
  the person who owns it, synced to every device including native.
- **Admin oversight without content access:** the admin console lists member
  bots (label, owner, created, thread count, watcher flag, budget ceiling,
  last active) with per-bot and global kill switches — all server-visible
  metadata, no plaintext. The `member_bots_enabled` toggle is the master
  valve; box operators keep the systemd-level one.
- **Three schemas, three jobs, pinned fixtures.** Flows (client
  conversations), charters (sidecar behaviour), cards (rendered documents) —
  each small, versioned, fail-closed, evolved additively, and drift-pinned
  the way the repo already pins crypto vectors, bot commands, and event
  vectors. The too-clever failure mode is unifying them; the docs already
  wrote down why not to.
- **Quotas everywhere a loop could run:** bots/owner, schedules/thread
  (exists), min schedule interval, messages/hour, tool calls/task, model
  tokens/day, tool-lane hop cap. Plus the noted server gap worth closing
  regardless: basic per-token rate limits on `POST /api/messages` and
  `/api/schedule`.

## 11. Build order — shippable slices (small PRs, per CLAUDE.md)

Each step is independently useful and nothing later reworks it:

1. **Groundwork (server + sidecar, no UX):** `silent` message flag; route
   typed capability payloads before the agent-author drop (+ hop guard);
   sidecar client for `/api/schedule`; recipe v2 `on:"schedule"` via
   self-thread ticks. *Proof: an operator-authored charter file runs a
   scheduled template post.*
2. **Tasks:** `action:"task"` with `fetch` (allowlist, SSRF-guarded) +
   budgets. *Proof: the news digest works end to end as plain text, for a bot
   the operator configures by hand. The whole loop is real before any
   creation UX exists.*
3. **Cards, web:** `cards.js` + chat-bubble integration + vectors + the
   fallback rule. The digest gets its morning view on web.
4. **Cards, native:** `CardView` in LChatCore (iOS + Mac same change),
   Swift vector tests, NSE keeps using text/notice.
5. **Creation:** `POST /api/agents` + setting + quotas + delete; Eleven's
   builder tools + consent chips; charter-as-DM-events; self-provisioning +
   `-dir` sessions; Dawn's hello. **← the headline lands here.**
6. **Tool lane + services:** in-process registry, `provides`/`capabilities`,
   standing grants with expiry warnings, `tool.call` audit events — the
   DNSimple composition scenario.
7. **Governance polish:** admin-console member-bots panel, kill switches,
   rate limits, budget surfacing; then the group-membership consent design.

## 12. What this deliberately is not

- **Not user-authored JS.** `custom_apps` stays admin-gated; member
  creativity flows through data (charters, cards) that cannot express what
  the palette doesn't name.
- **Not a general app platform.** Cards are documents with buttons. When
  someone genuinely needs an interactive surface, that's a mini-app —
  code, reviewed, admin-installed, possibly *authored with* an LLM via the
  existing `/api/app-guide` + checker path. The two roads meet (a mini-app
  can render richer views of a bot's events) but stay distinct.
- **Not federation.** Tools and bots never cross the instance boundary;
  "sandboxed within the Eleven instance" is literal — the tool lane rides
  threads, and threads don't leave the box.
- **Not autonomous consent.** Nothing is created, granted, or widened except
  by a human tapping a chip that names exactly what it approves.
