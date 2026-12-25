// The Vault mini-app: a secure store for named secrets. Everything in lchat is
// already end-to-end encrypted, so a vault is almost free — a secret is just a
// named value folded from a thread's event log, so the server only ever sees
// ciphertext, never a name or a value.
//
// It's a `personal` app with `groupCapable: true`, so it works two ways from one
// codebase (see apps/README.md "Group-scoped apps"):
//   - PERSONAL: its own full-pane thread in the sidebar, just yours, synced across
//     your devices — exactly like To-do.
//   - GROUP: added to a group chat (⋮ → Add apps), where ONE shared instance runs
//     for everyone. Its events post into the group thread's encrypted log, so every
//     member folds the same vault. Nothing about render() changes — the same
//     surface, ctx bound to whichever thread it's acting in.
//
// It is a TAKEOVER app (`groupFeedMessage`, never `chatMessage`): the vault
// IS the thread's surface — your personal Vault never grows a Chat view,
// and no secret's NAME ever spills into the conversation, a sidebar preview, or
// push. 🤖 Two places still surface UNNAMED activity, "you"-aware (same as a
// membership line — see `format.js`'s `membershipLine`):
//   - The chat list's "last message" preview (`preview` below) — "You added a
//     secret to the Vault" / "Ciara updated a secret" — for the vault's own
//     thread (personal or group), so the row doesn't sit blank.
//   - When the vault is added to a GROUP, an add/remove also posts the same
//     unnamed line into that group's chat feed (`chatMessage`'s `{ group }`
//     form), so members notice without opening it.
// The name (which — unlike the value — every member can already see inside the
// vault) never lands in either place. The full audit trail, WITH names, still
// lives only inside the vault surface.
//
// Two ideas beyond a plain list:
//   - Locked by default. A value renders masked (••••••) and only reveals when you
//     click it — so glancing at the screen can't leak a secret to whoever's looking
//     over your shoulder. A revealed value auto-re-locks after a moment.
//   - An audit trail. Every add / change / remove is recorded in an append-only
//     `log` with who did it and when, so you can see how a secret got there.
//
// 🤖 THE LOCK LAYER (docs/locked-vaults.md). A vault can be LOCKED: it gains a
// dedicated ECDH keypair whose public half sits in this state and whose private
// half exists only inside keyring `wraps`, each openable solely by a
// biometric-gated key — a passkey's WebAuthn PRF output here, or a Touch
// ID-guarded keychain key in the eleven CLI. Once locked, values ride and rest
// ECIES-SEALED to the vault public key (`sealed`, never `value`): anyone in the
// thread can still ADD a secret without an unlock (encrypting to a public key
// is free), but READING a value takes a fresh biometric. A signed-in session
// alone — thread key in hand — sees names and the audit trail, never values.
// Access follows THREAD MEMBERSHIP, not a request dance: locking HANDS the vault
// key to each current member (sealed to their roster key — a `member` handoff),
// so every member is entitled by being in the thread. Each member self-enrols
// their own passkey (vault.enroll), and their handoff drops. An already-unlocked
// insider can give a later joiner a fresh handoff (vault.give). There is no
// "request access" — you never ask for a key to a vault you're already in. All of
// it is ordinary events through the same reducer — malformed folds to a no-op, so
// hostile inputs stay safe, which `groupCapable` requires. The crypto lives in
// vaultcrypto.js; reducers here never touch it (folds stay pure and sync).
//
// Files are a deliberate TODO: a value can only be text today because the mini-app
// ctx has no file upload/download surface yet (see the "apps"-tagged issue #408).
// `kind` is stored on every item so file items fold cleanly once it lands.
//
// 🤖 This module is the registration (events, /vault, the feed and preview
// hooks) and stays cheap at boot. The surface lives in vaultui.js and
// the passkey crypto in vaultcrypto.js, both fetched on first use.
//
// Relative import (not "/static/apps.js") so the reducer is exercisable in Node
// tests while still resolving to /static/apps.js in the browser.
import { defineApp, addItem, updateItem, removeItem, currentUserId, lazyRender } from "../apps.js";
import { ICON_LOCK } from "../icons.js";
import { fetchFirst } from "../lazyparts.js";

// parseVaultCommand pulls "<name> = <value>" out of a /vault command's args —
// split on the FIRST "=" so a value may itself contain "=" (base64, query
// strings). Returns { name, value } or null when either side is empty. Pure and
// exported so it's unit-tested without a DOM.
export function parseVaultCommand(args) {
  const s = (args || "").trim();
  const i = s.indexOf("=");
  if (i < 0) return null;
  const name = s.slice(0, i).trim();
  const value = s.slice(i + 1).trim();
  if (!name || !value) return null;
  return { name, value };
}

// findByName does a case-insensitive lookup so "/vault WiFi = …" updates an
// existing "wifi" secret in place instead of creating a near-duplicate.
export function findByName(items, name) {
  const n = (name || "").trim().toLowerCase();
  return (items || []).find((it) => (it.name || "").toLowerCase() === n) || null;
}

// 🤖 wrapShape vets keyring objects arriving in events before the reducer stores
// them — every field a later unlock will read must be a non-empty string, and
// anything extra is dropped (never store a stranger's spare fields). Return the
// cleaned object, or null. Pure; exported for tests.
// Wrap kinds (docs/locked-vaults.md):
//   passkey / keychain — a member's DURABLE biometric wrap (WebAuthn PRF KEK /
//     CLI Touch ID keychain KEK). "Requires a passkey to open."
//   member             — a HANDOFF: the vault key sealed to a member's roster
//     public key, so that member can SELF-ENROL a passkey without anyone
//     approving. Soft (their session key opens it); dropped the moment they
//     enrol their own biometric wrap. Carries `uid` = whose handoff it is.
// Every wrap carries `uid` (the member it belongs to) so the reducer can drop a
// member's handoff when they enrol, and the UI can tell whose key is whose.
export function wrapShape(w) {
  if (!w || typeof w.id !== "string" || !w.id) return null;
  if (w.kind !== "passkey" && w.kind !== "keychain" && w.kind !== "member") return null;
  if (typeof w.wrapped !== "string" || !w.wrapped) return null;
  const out = {
    id: w.id,
    kind: w.kind,
    uid: typeof w.uid === "string" ? w.uid : "",
    wrapped: w.wrapped,
    label: typeof w.label === "string" ? w.label : "",
  };
  if (typeof w.credId === "string" && w.credId) out.credId = w.credId;
  return out;
}

// State is { items, log, keyring }.
//   item: { id, name, value?, sealed?, kind, by, byName, at, updatedBy, updatedByName, updatedAt }
//     — exactly one of value (plain vault) / sealed (locked vault: ECIES to the
//       vault public key, b64url ephPub||iv||ct; see vaultcrypto.js).
//   log:  { id (audit id), ref (item id), action, name, by, byName, at }
//     — action: add | change | remove | lock | enroll | give | revoke
//   keyring (locked vaults only): { v: 1, pub, wraps: [wrapShape] } — see the
//     lock-layer note at the top of this file and docs/locked-vaults.md.
//
// The secret's name rides in the event as `label`, NOT `name` — the emit
// transport OVERWRITES `event.name` with the sender's screen name (that's how the
// audit trail learns who acted), so a secret called `name` would be clobbered. So
// the reducer reads `e.label` for the secret's name and `e.name`/`e.uid`/`e.ts`
// for the actor + time (all injected by the transport). Every event also carries
// its own `aid` (audit id) minted fresh at emit, so the append-only log dedupes by
// aid (addItem) — the item id can't, since a change or remove reuses it. The
// reducer is the deterministic arbiter: a malformed event folds to a no-op, so
// anything a member (or bot) can post is a safe input — which is exactly what
// `groupCapable` requires (strangers' events are now first-class inputs).
export const app = defineApp({
  name: "vault",
  title: "Vault",
  blurb: "Keep secrets safe", // sidebar subtitle before first use (sync w/ native)
  glyph: "🔒",
  symbol: "lock", // native chrome: the SF Symbols name iOS/Mac render (docs/icons.md)
  logo: ICON_LOCK,
  // The SPACE place (a space vault as the team credential shelf — one shared
  // set of secrets for everyone the space already trusts) was a deliberate
  // choice and the reducer still supports it: every member can read it,
  // additions are attributed, every member's events are first-class inputs
  // exactly as groupCapable already required. It's parked while the places
  // UI is hidden (docs/space-apps.md § The pullback) — restore by adding
  // "space" back to this line.
  places: ["you", "chat"],
  initialState: () => ({ items: [], log: [], keyring: null }),
  events: {
    "vault.add": (s, e) => {
      const label = typeof e.label === "string" ? e.label.trim() : "";
      // Exactly one of value/sealed (sealed must be non-empty; an empty VALUE is
      // rejected by the emitters, but an empty string here would still fold —
      // matching the old validation, which only type-checked).
      const hasValue = typeof e.value === "string";
      const hasSealed = typeof e.sealed === "string" && e.sealed !== "";
      if (!e.id || !e.aid || !label || hasValue === hasSealed) return s;
      const items = addItem(s.items, {
        id: e.id,
        name: label,
        ...(hasSealed ? { sealed: e.sealed } : { value: e.value }),
        kind: e.kind === "file" ? "file" : "text",
        by: e.uid || "",
        byName: e.name || "",
        at: e.ts || 0,
        updatedBy: "",
        updatedByName: "",
        updatedAt: 0,
      });
      return { ...s, items, log: logEntry(s.log, e, "add", label) };
    },
    "vault.change": (s, e) => {
      const item = (s.items || []).find((it) => it.id === e.id);
      if (!e.id || !e.aid || !item) return s;
      const patch = { updatedBy: e.uid || "", updatedByName: e.name || "", updatedAt: e.ts || 0 };
      if (typeof e.label === "string" && e.label.trim()) patch.name = e.label.trim();
      // A change may carry a new value (plain vault) or a new sealed blob
      // (locked) — whichever arrives replaces the other form, so re-sealing a
      // stale plaintext item is just a change carrying `sealed`.
      if (typeof e.sealed === "string" && e.sealed !== "") {
        patch.sealed = e.sealed;
        patch.value = undefined;
      } else if (typeof e.value === "string") {
        patch.value = e.value;
        patch.sealed = undefined;
      }
      return { ...s, items: updateItem(s.items, e.id, patch), log: logEntry(s.log, e, "change", patch.name || item.name) };
    },
    "vault.remove": (s, e) => {
      const item = (s.items || []).find((it) => it.id === e.id);
      if (!e.id || !e.aid) return s;
      // Carry the name into the log entry (the item is about to be gone) so the
      // audit trail still reads "… removed GITHUB_TOKEN".
      return { ...s, items: removeItem(s.items, e.id), log: logEntry(s.log, e, "remove", (item && item.name) || "") };
    },

    // ---- 🤖 the lock layer (docs/locked-vaults.md) --------------------------

    // vault.lock turns a shared vault passkey-locked: installs the vault public
    // key, seals every value to it, adds the LOCKER's own biometric wrap, and —
    // so nobody has to "request" anything — HANDS the vault key to each other
    // current member by sealing it to their roster key (`handoffs`, each a
    // `member` wrap). Every member is entitled by membership; each self-enrols
    // their own passkey next (vault.enroll), and their handoff drops then.
    // One-way: a keyring is never replaced.
    "vault.lock": (s, e) => {
      if (s.keyring) return s;
      const wrap = wrapShape(e.wrap);
      if (!e.aid || typeof e.pub !== "string" || !e.pub || !wrap) return s;
      const sealed = e.sealed && typeof e.sealed === "object" ? e.sealed : {};
      const items = (s.items || []).map((it) => {
        const blob = sealed[it.id];
        if (typeof blob !== "string" || !blob) return it; // uncovered items keep value; render flags them
        const { value, ...rest } = it;
        return { ...rest, sealed: blob };
      });
      let wraps = [wrap];
      for (const h of Array.isArray(e.handoffs) ? e.handoffs : []) {
        const hw = wrapShape(h);
        if (hw && hw.kind === "member") wraps = addItem(wraps, hw);
      }
      return { items, log: logEntry(s.log, e, "lock", ""), keyring: { v: 1, pub: e.pub, wraps } };
    },

    // vault.enroll installs a member's DURABLE biometric wrap (passkey/keychain)
    // and DROPS that member's soft `member` handoff — from here on they need
    // their passkey. `uid` says whose it is; a member self-enrols with no
    // approval (they already hold the key by membership).
    "vault.enroll": (s, e) => {
      const wrap = wrapShape(e.wrap);
      if (!s.keyring || !e.aid || !wrap || wrap.kind === "member") return s;
      const uid = wrap.uid || e.uid || "";
      const wraps = (s.keyring.wraps || []).filter((w) => !(w.kind === "member" && uid && w.uid === uid));
      return {
        ...s,
        log: logEntry(s.log, e, "enroll", wrap.label),
        keyring: { ...s.keyring, wraps: addItem(wraps, wrap) },
      };
    },

    // vault.give: an already-unlocked member admits someone who wasn't present at
    // lock time (or lost every device) — seals the vault key to that member's
    // roster key as a `member` handoff, which they self-enrol from. The ONLY
    // deliberate hand-off, and it's an insider GIVING access, never an outsider
    // "requesting" it. `uid` is the recipient.
    "vault.give": (s, e) => {
      const wrap = wrapShape(e.wrap);
      if (!s.keyring || !e.aid || !wrap || wrap.kind !== "member" || !wrap.uid) return s;
      return {
        ...s,
        log: logEntry(s.log, e, "give", wrap.label),
        keyring: { ...s.keyring, wraps: addItem(s.keyring.wraps, wrap) },
      };
    },

    // vault.revoke drops a wrap — housekeeping, NOT crypto revocation (an
    // ex-holder saw the values; rotating the real secrets is the honest move,
    // docs/locked-vaults.md "What this does not do"). The LAST wrap can never be
    // dropped — it would strand the vault keyless.
    "vault.revoke": (s, e) => {
      if (!s.keyring || !e.aid || typeof e.wrapId !== "string" || !e.wrapId) return s;
      const gone = (s.keyring.wraps || []).find((w) => w.id === e.wrapId);
      if (!gone || s.keyring.wraps.length <= 1) return s;
      return {
        ...s,
        log: logEntry(s.log, e, "revoke", gone.label),
        keyring: { ...s.keyring, wraps: removeItem(s.keyring.wraps, e.wrapId) },
      };
    },
  },
  commands: {
    // /vault <name> = <value> — familiar first: a Slack/Discord-style command,
    // with the "= value" shape advertised in the "/" typeahead. Because the app is
    // groupCapable, the framework routes this to the RIGHT instance: your personal
    // vault from anywhere, or the GROUP's shared vault when typed in a chat that has
    // Vault added (and "/vault @here …" adds it to a group in one gesture).
    "/vault": {
      desc: "Store a secret",
      args: "<name> = <value>",
      run: async (args, ctx) => {
        const parsed = parseVaultCommand(args);
        if (!parsed) {
          // Bad/blank input still gets a hint (private, where you typed) — but not
          // the secret typed back at them.
          return ctx.reply && ctx.reply({ text: "Usage: /vault <name> = <value> — e.g. /vault WiFi = hunter2", short: "vault usage" });
        }
        await addOrUpdate(ctx, parsed.name, parsed.value);
        ctx.reply && ctx.reply({ text: `Stored “${parsed.name}” in the vault.`, short: `stored “${parsed.name}”`, actions: [{ label: "Open Vault", run: ctx.open }] });
      },
    },
  },

  // 🤖 groupFeedMessage is the FEED-ONLY projection hook: the host calls it
  // when it folds a GROUP/DM chat's own feed (foldGroupAppEventBubble in
  // shell.js) and for nothing else — implementing it (and NOT chatMessage)
  // is exactly how the personal Vault stays a takeover with no Chat view
  // (appWantsChatView; apps/README.md "Companion projection"). Deliberately
  // unnamed and deliberately narrow: an ADD or REMOVE is worth a group
  // noticing ("someone touched the vault"), but the secret's name stays out
  // of the conversation, its previews, and push — and a value CHANGE (no
  // new/gone item, same name) stays silent, since there's nothing new for a
  // passerby to learn from it. Locking is group-visible too: reads now cost
  // a biometric, worth noticing.
  groupFeedMessage(e) {
    if (e.type === "vault.add") return { text: "added a secret to the Vault", action: true };
    if (e.type === "vault.remove") return { text: "removed a secret from the Vault", action: true };
    if (e.type === "vault.lock") return { text: "locked the Vault with a passkey", action: true };
    return null;
  },

  // 🤖 The sidebar's "last message" line, for both a personal Vault thread and
  // a group's — same unnamed shape as groupFeedMessage above (never the
  // secret's name), and on for BOTH places: a preview line doesn't grow a
  // Chat view, it's just text on a row you already see. "You" for your own
  // action, same idea as the group action line's actor substitution.
  preview(e) {
    const who = e.uid && e.uid === currentUserId() ? "You" : e.name || "Someone";
    if (e.type === "vault.add") return `🔒 ${who} added a secret to the Vault`;
    if (e.type === "vault.remove") return `🔒 ${who} removed a secret from the Vault`;
    if (e.type === "vault.change") return `🔒 ${who} updated a secret in the Vault`;
    if (e.type === "vault.lock") return `🔒 ${who} locked the Vault`;
    return null;
  },

  // Full-pane surface, drawn by vaultui.js (fetched on first open).
  render: lazyRender("vault", () => import("../vaultui.js")),
});

// ---- write paths ----------------------------------------------------------------

// addOrUpdate is the one write path the command and the in-form Add share:
// overwrite the secret if its name already exists (case-insensitive), else add a
// new one. Each event carries a fresh audit id (aid) so the log records it. On a
// locked vault the value seals to the vault public key first — no unlock needed.
export async function addOrUpdate(ctx, name, value) {
  const state = ctx.getState() || {};
  const existing = findByName(state.items, name);
  // vaultcrypto.js loads on demand: only a locked vault needs it here.
  const body = state.keyring
    ? { sealed: await (await fetchFirst("vault", () => import("../vaultcrypto.js"))).sealValue(state.keyring.pub, value) }
    : { value };
  // The secret's name travels as `label` (see the reducer note on why not `name`).
  if (existing) ctx.emit({ type: "vault.change", id: existing.id, aid: ctx.id(), label: name, ...body });
  else ctx.emit({ type: "vault.add", id: ctx.id(), aid: ctx.id(), label: name, ...body });
}

// logEntry appends one audit record, deduped by its audit id (addItem) so a
// re-fold of the window never double-logs. The actor is the transport-injected
// `e.uid` / `e.name`; `at` is their send time (e.ts).
export function logEntry(log, e, action, name) {
  return addItem(log || [], { id: e.aid, ref: e.id || "", action, name, by: e.uid || "", byName: e.name || "", at: e.ts || 0 });
}
