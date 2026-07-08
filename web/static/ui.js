// Small, framework-free UI helpers, kept here so they can be unit-tested in Node.

// ---- themes -------------------------------------------------------------
// Colour themes + appearance live entirely client-side (a localStorage pref,
// never the server). These pure helpers are the single source of truth for the
// valid values + defaults; shell.js applies them and the pre-paint script in the
// page <head> mirrors this list (keep them in sync).
export const THEMES = ["litroom", "lagoon", "sunny", "plum", "linen", "classic"];
export const APPEARANCES = ["light", "dark", "system"];
export const DEFAULT_THEME = "classic";
export const DEFAULT_APPEARANCE = "system";

// Coerce a stored (possibly stale/garbage) value to a valid theme/appearance.
export function normalizeTheme(v) {
  return THEMES.includes(v) ? v : DEFAULT_THEME;
}
export function normalizeAppearance(v) {
  return APPEARANCES.includes(v) ? v : DEFAULT_APPEARANCE;
}

// The CSS `color-scheme` value for an appearance choice. "system" yields
// "light dark" so light-dark() in the stylesheet follows the OS setting.
export function colorScheme(appearance) {
  if (appearance === "light") return "light";
  if (appearance === "dark") return "dark";
  return "light dark";
}

// shouldSend decides whether a keydown in the composer should send the message.
//
// Desktop (precise pointer): Enter sends, Shift+Enter inserts a newline.
// Mobile/touch (coarse pointer): Enter always inserts a newline; you send with
// the on-screen button instead. `coarse` is matchMedia('(pointer: coarse)').
export function shouldSend(e, coarse) {
  return e.key === "Enter" && !e.shiftKey && !coarse;
}

// ---- composer typeahead -------------------------------------------------
// Detect an in-progress ":emoji" or "@mention" token immediately before the
// caret, for the composer autocomplete. Returns { kind: "emoji"|"mention",
// query, start } (start = index of the trigger char, so the caller can replace
// text.slice(start, caret)), or null when the caret isn't in such a token.
//
// The trigger must sit at a boundary — start of text or just after whitespace —
// so "10:30", "http://…", and "email@host" don't pop the menu. Emoji needs at
// least one character after ":" (a lone ":" is common punctuation); "@" opens on
// its own so you can browse everyone. A leading "/" opens the command menu — a
// command is the whole first token, so "/" only triggers at the very start of
// the input (and closes once you type past the command name into its args).
// Pure, so it's unit-tested in Node.
const TOKEN_CHAR = /[a-z0-9_+-]/i;
export function composerToken(text, caret) {
  text = text == null ? "" : String(text);
  if (caret == null || caret > text.length) caret = text.length;
  if (text[0] === "/") {
    const sp = text.indexOf(" ");
    const nameEnd = sp === -1 ? text.length : sp; // caret past the name → args, no menu
    return caret <= nameEnd ? { kind: "command", query: text.slice(1, caret), start: 0 } : null;
  }
  let i = caret;
  while (i > 0 && TOKEN_CHAR.test(text[i - 1])) i--;
  const trigger = text[i - 1];
  if (trigger !== "@" && trigger !== ":") return null;
  const before = text[i - 2]; // char before the trigger (undefined at start)
  if (before !== undefined && !/\s/.test(before)) return null;
  const query = text.slice(i, caret);
  if (trigger === ":") {
    if (!query) return null; // a bare ":" is punctuation, not an emoji search
    return { kind: "emoji", query, start: i - 1 };
  }
  return { kind: "mention", query, start: i - 1 };
}

// ---- message attribution --------------------------------------------------
// Whether a decrypted message payload was sent by this user (any of their
// devices). Newer payloads carry the sender's user id (`uid` — inside the
// ciphertext, so the server never sees it); older ones only the screen name,
// so fall back to comparing that (same rule the bubble renderer has always
// used for mine-vs-theirs).
export function ownMessage(payload, myUserId, myName) {
  if (!payload) return false;
  if (payload.uid && myUserId) return payload.uid === myUserId;
  return !!myName && payload.name === myName;
}

// ---- group header ---------------------------------------------------------
// The member-count subtitle for a group header, counting people and bots
// separately ("2 members, 3 bots") so a room's bot presence is visible at a
// glance. Bots are omitted when there are none; an all-bot group (people = 0,
// bots > 0) shows just the bot count. Pure, so it's unit-tested in Node.
// Subtitle count, split by helper kind so it mirrors the badges: people are
// "member(s)", deterministic helpers "bot(s)" (BOT badge), LLM-backed ones
// "AI agent(s)" (AI badge). Zero categories are dropped; "0 members" shows only
// when a group has no helpers at all.
export function memberCountLabel(people, bots, agents = 0) {
  const parts = [];
  if (people || (!bots && !agents)) parts.push(`${people} member${people === 1 ? "" : "s"}`);
  if (bots) parts.push(`${bots} bot${bots === 1 ? "" : "s"}`);
  if (agents) parts.push(`${agents} AI agent${agents === 1 ? "" : "s"}`);
  return parts.join(", ");
}

// ---- chat list ordering --------------------------------------------------
// Pinned-first ordering of the thread list: pinned chats float to the top, and
// WITHIN each band chats are ordered most-recent-first by `lastOf(t)` (a
// timestamp). This is the single source of truth for list order — every chat
// with newer activity rises, mirroring the server's ORDER BY, so the list stays
// correct without any imperative bump. `lastOf` defaults to a no-op (sort by 0),
// which — because the sort is stable — leaves the input order untouched. Pure,
// so the ordering rule is unit-tested in Node.
export function pinnedFirst(list, isPinned, lastOf = () => 0) {
  const byRecent = (a, b) => (lastOf(b) || 0) - (lastOf(a) || 0);
  return [...list.filter((t) => isPinned(t)).sort(byRecent), ...list.filter((t) => !isPinned(t)).sort(byRecent)];
}

// ---- attachment policy --------------------------------------------------
// Which non-image file types may be shared, keyed by extension. It's extension-
// driven (not MIME) because browsers report inconsistent — often empty — types
// for documents like .md and .csv. This allowlist IS the safety guard: there's
// no entry for executables or scripts, so they're rejected. Images take a
// separate path (downscaled + re-encoded to JPEG before upload).
const FILE_TYPES = {
  pdf: { mime: "application/pdf", icon: "📕" },
  txt: { mime: "text/plain", icon: "📄" },
  md: { mime: "text/markdown", icon: "📄" },
  markdown: { mime: "text/markdown", icon: "📄" },
  csv: { mime: "text/csv", icon: "📊" },
  json: { mime: "application/json", icon: "📄" },
  doc: { mime: "application/msword", icon: "📘" },
  docx: { mime: "application/vnd.openxmlformats-officedocument.wordprocessingml.document", icon: "📘" },
  xls: { mime: "application/vnd.ms-excel", icon: "📊" },
  xlsx: { mime: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet", icon: "📊" },
  ppt: { mime: "application/vnd.ms-powerpoint", icon: "📙" },
  pptx: { mime: "application/vnd.openxmlformats-officedocument.presentationml.presentation", icon: "📙" },
};

// The lowercased extension of a filename (without the dot), or "".
export function fileExt(name) {
  const m = /\.([a-z0-9]+)$/i.exec(name || "");
  return m ? m[1].toLowerCase() : "";
}

// True if a (non-image) file is allowed to be attached, decided by extension.
export function fileAllowed(name) {
  return Object.prototype.hasOwnProperty.call(FILE_TYPES, fileExt(name));
}

// Best-effort MIME for an attachment: the browser's reported type if it gave
// one, else mapped from the extension so .md/.csv still download/open sensibly.
export function fileMime(name, type) {
  if (type) return type;
  const t = FILE_TYPES[fileExt(name)];
  return t ? t.mime : "application/octet-stream";
}

// A document emoji for an attachment, by extension. 📎 for anything unmapped.
export function fileIcon(name) {
  const t = FILE_TYPES[fileExt(name)];
  return t ? t.icon : "📎";
}

// ---- action chips ---------------------------------------------------------
// Helpers (bots) may attach proposed actions to a message payload — the client
// renders them as one-tap chips under the bubble. Chips are CONSENT-BASED: a
// chip only runs when the member taps it, and this whitelist is the only thing
// the client will render — unknown types and invalid params are dropped.
// Payloads aren't sender-signed (yet), so any member could craft one: every
// action here must therefore be harmless and reversible (switch a theme, open
// a panel) — never destructive, never data-revealing.
// botSpecOK is the client-side sanity bound on a builder chip's charter spec:
// the bot validates authoritatively on approval; this only keeps the chip's
// payload a small, plain object (nothing runs from it until a tap anyway).
function botSpecOK(spec) {
  if (!spec || typeof spec !== "object" || Array.isArray(spec)) return false;
  try {
    return JSON.stringify(spec).length <= 4096;
  } catch {
    return false;
  }
}

export const CHIP_TYPES = {
  set_theme: { param: "theme", valid: (v) => THEMES.includes(v) },
  set_appearance: { param: "appearance", valid: (v) => APPEARANCES.includes(v) },
  open_theme_picker: {},
  open_profile: {},
  open_tutorial: {}, // starts Eleven's guided tour (e.g. the welcome DM's "Take the tour")
  // Member-made bots: the two consent chips. A tap posts the (bot-proposed)
  // draft back into the thread as a typed event — consent is the tap, and the
  // receiving bot re-validates everything before acting.
  create_bot: {
    sanitize: (a, chip) => {
      if (typeof a.bot !== "string" || !a.bot.trim() || a.bot.length > 60 || !botSpecOK(a.spec)) return false;
      chip.bot = a.bot.trim();
      chip.glyph = typeof a.glyph === "string" ? a.glyph.slice(0, 8) : "";
      chip.spec = a.spec;
      return true;
    },
  },
  update_bot: {
    sanitize: (a, chip) => {
      if (!botSpecOK(a.spec)) return false;
      chip.spec = a.spec;
      return true;
    },
  },
  // Connected-service op (the integrations registry): a bot proposes running
  // one manifest operation and the tap is the member's consent — for writes,
  // the chip's label carries the manifest's confirm line ("Register blip.com —
  // this costs real money"). This sanitize only bounds the shape; the bot and
  // the pinned executor re-validate everything against the manifest, and the
  // grant minted on tap is scoped to `access`, so a tampered chip can't
  // escalate a read into a write.
  service_op: {
    sanitize: (a, chip) => {
      if (typeof a.service !== "string" || a.service.length > 64 || !/^[a-z0-9-]+$/.test(a.service)) return false;
      if (typeof a.op !== "string" || a.op.length > 64 || !/^[a-z0-9]+(\.[a-z0-9]+)*$/.test(a.op)) return false;
      if (a.access !== "read" && a.access !== "write") return false;
      const args = a.args === undefined || a.args === null ? {} : a.args;
      if (typeof args !== "object" || Array.isArray(args)) return false;
      const keys = Object.keys(args);
      if (keys.length > 16 || keys.some((k) => typeof args[k] !== "string")) return false;
      try {
        if (JSON.stringify(args).length > 4096) return false;
      } catch {
        return false;
      }
      chip.service = a.service;
      chip.op = a.op;
      chip.access = a.access;
      chip.args = args;
      return true;
    },
  },
};

// sanitizeActions coerces an untrusted payload `actions` array to renderable
// chips: whitelist the type, validate the param, cap the count and label size.
export function sanitizeActions(actions) {
  if (!Array.isArray(actions)) return [];
  const out = [];
  for (const a of actions) {
    if (out.length === 4) break; // a message is not a menu
    if (!a || typeof a !== "object") continue;
    const spec = CHIP_TYPES[a.type];
    if (!spec) continue;
    const chip = { type: a.type };
    if (spec.param) {
      const v = a[spec.param];
      if (typeof v !== "string" || !spec.valid(v)) continue;
      chip[spec.param] = v;
    }
    if (spec.sanitize && !spec.sanitize(a, chip)) continue;
    if (typeof a.label === "string" && a.label.trim()) chip.label = a.label.trim().slice(0, 40);
    out.push(chip);
  }
  return out;
}
