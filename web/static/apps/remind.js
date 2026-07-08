// The Reminders mini-app: nudge yourself about something later. From any chat,
//   /remind Call the plumber in 2h
//   /remind Standup at 9:00
//   /remind Renew passport | 2026-08-01
// files a reminder into your own reminders thread (its own sidebar spot), where
// it lives as a normal encrypted event — the server sees ciphertext, never the
// text or the time.
//
// Firing is server-scheduled (ctx.schedule): the due `remind.fire` event is
// encrypted NOW and held by the server, which delivers it into the thread at
// the right moment — so it alerts reliably on every device, closed or open (the
// service worker shows the event's encrypted `notice` when closed; a live client
// surfaces it as a message in the Reminders thread, floated up the chat list with
// an unread dot). The server learns only (thread, time), never the text — the accepted timing
// trade-off of real alerts. Dismissing an unfired reminder cancels its schedule
// via the sid recorded on remind.add, from any device. If scheduling failed
// (offline), the reminder has no sid and the render ticker fires it best-effort
// client-side, like the earliest version of this app.
//
// Relative import (not "/static/apps.js") so the parser + reducer are exercisable
// in Node tests while still resolving to /static/apps.js in the browser.
import { defineApp, namespace, addItem, updateItem, removeItem, partitionByGrace, DONE_GRACE_MS } from "../apps.js";

// One declaration of the app's prefix, reused everywhere: N.ev("add") → the
// "remind.add" wire type (used as the `events` keys and in every emit/compare),
// N.cls("item") → the "remind-item" CSS class. Change "remind" here and every
// string below follows — the prefix can't drift. (Inside render/commands the same
// helper is on ctx as ctx.ev / ctx.cls.)
const N = namespace("remind");

// ---- time parsing (pure, unit-tested) -----------------------------------

// Milliseconds for a relative unit word ("m"/"min"/"minutes" → 60000, etc).
function unitMs(u) {
  u = u.toLowerCase();
  if (/^(seconds?|secs?|s)$/.test(u)) return 1000;
  if (/^(minutes?|mins?|m)$/.test(u)) return 60000;
  if (/^(hours?|hrs?|h)$/.test(u)) return 3600000;
  if (/^(days?|d)$/.test(u)) return 86400000;
  if (/^(weeks?|w)$/.test(u)) return 604800000;
  return 0;
}

// The next wall-clock occurrence of h:m — today if it's still ahead, else
// tomorrow. Built in local time so "at 9:00" means the user's 9am.
function nextClockTime(h, m, now) {
  if (h > 23 || m > 59) return null;
  const d = new Date(now);
  d.setHours(h, m, 0, 0);
  let t = d.getTime();
  if (t <= now) t += 86400000;
  return t;
}

// An explicit "YYYY-MM-DD" or "YYYY-MM-DD HH:MM" (T or space), in local time. A
// bare date defaults to 09:00 so a day-only reminder lands in the morning.
function parseAbsolute(str) {
  const m = str.match(/^(\d{4})-(\d{2})-(\d{2})(?:[ T](\d{1,2}):(\d{2}))?$/);
  if (!m) return null;
  const y = +m[1], mo = +m[2], d = +m[3];
  const h = m[4] ? +m[4] : 9, min = m[5] ? +m[5] : 0;
  // Reject out-of-range parts rather than letting Date silently roll them over
  // (month 13 → next year, 24:00 → next day) — the same rigor nextClockTime uses.
  if (mo < 1 || mo > 12 || d < 1 || d > 31 || h > 23 || min > 59) return null;
  const dt = new Date(y, mo - 1, d, h, min, 0, 0);
  // A day past its month's end still slides forward (2026-06-31 → Jul 1,
  // 2026-02-29 off-leap → Mar 1), so confirm Date kept every field we asked for.
  if (dt.getFullYear() !== y || dt.getMonth() !== mo - 1 || dt.getDate() !== d) return null;
  const t = dt.getTime();
  return isNaN(t) ? null : t;
}

// parseReminder splits "<text> <when>" into { text, when(epoch ms) }, or null if
// no time expression is found. Three shapes, tried in order:
//   "… | 2026-08-01[ 14:00]"   explicit date/time after a bar
//   "… in 2h" / "in 45m" / …   relative from now
//   "… at 15:30"               next occurrence of that clock time
// `now` is injectable so the parser is deterministic in tests.
const REMIND_UNIT = "seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|days?|d|weeks?|w";

export function parseReminder(raw, now = Date.now()) {
  let s = (raw || "").trim();
  if (!s) return null;
  // Slack phrasing is "/remind me …" — drop a leading standalone "me" (but not
  // "meeting"; \b keeps it a whole word).
  s = s.replace(/^me\b\s*/i, "").trim();
  if (!s) return null;

  // Explicit "<text> | <absolute>" form.
  const bar = s.indexOf("|");
  if (bar >= 0) {
    const text = s.slice(0, bar).trim();
    const when = parseAbsolute(s.slice(bar + 1).trim());
    return text && when ? { text, when } : null;
  }

  // The "when" can lead ("in 10s to do X" — Slack) or trail ("do X in 10s"); the
  // rest is the reminder text, with a leading "to " dropped either way.
  let when = null;
  let rest = null;
  let m = s.match(new RegExp(`^in\\s+(\\d+)\\s*(${REMIND_UNIT})\\b\\s*(.*)$`, "i"));
  if (m) {
    const ms = unitMs(m[2]);
    if (!ms) return null;
    when = now + +m[1] * ms;
    rest = m[3];
  } else if ((m = s.match(new RegExp(`^(.*?)\\s+in\\s+(\\d+)\\s*(${REMIND_UNIT})\\s*$`, "i")))) {
    const ms = unitMs(m[3]);
    if (!ms) return null;
    when = now + +m[2] * ms;
    rest = m[1];
  } else if ((m = s.match(/^at\s+(\d{1,2}):(\d{2})\b\s*(.*)$/i))) {
    when = nextClockTime(+m[1], +m[2], now);
    rest = m[3];
  } else if ((m = s.match(/^(.*?)\s+at\s+(\d{1,2}):(\d{2})\s*$/i))) {
    when = nextClockTime(+m[2], +m[3], now);
    rest = m[1];
  }

  if (when == null) return null;
  const text = rest.replace(/^to\s+/i, "").trim();
  return text ? { text, when } : null;
}

// ---- view helpers -------------------------------------------------------

// A short human gap like "in 2h", "in 3d", "5m ago", or "now" for a target time
// relative to `now`. Past-due (but not yet fired) reminders read "… ago".
function relTime(when, now) {
  let diff = when - now;
  const past = diff < 0;
  diff = Math.abs(diff);
  const mins = Math.round(diff / 60000);
  let s;
  if (mins < 1) return "now";
  if (mins < 60) s = mins + "m";
  else if (mins < 1440) s = Math.round(mins / 60) + "h";
  else s = Math.round(mins / 1440) + "d";
  return past ? s + " ago" : "in " + s;
}

// The absolute time, shown under the relative one for reminders more than a day
// out (where "in 3d" alone is vague). Locale short date + time.
function absTime(when) {
  try {
    return new Date(when).toLocaleString([], { weekday: "short", month: "short", day: "numeric", hour: "2-digit", minute: "2-digit" });
  } catch {
    return "";
  }
}

// addReminder is the one write path (command + form): schedule the future
// remind.fire FIRST — its encrypted notice is what alerts every device, even
// with the app closed — then record the reminder (with the schedule id, so any
// device can cancel it). A failed schedule (offline) still records the
// reminder, sid-less; the render ticker fires those best-effort.
async function addReminder(ctx, text, when) {
  const id = ctx.id();
  const sid = await ctx.schedule(
    { type: N.ev("fire"), id, notice: { title: "⏰ Reminder", body: text } },
    when,
  );
  ctx.emit({ type: N.ev("add"), id, text, when, sid: sid || "" });
}

// dismiss removes a reminder; an unfired one also cancels its server schedule
// (sid) so the alert never arrives. Cancel-then-emit: if the cancel races the
// delivery, the late remind.fire folds onto a removed id — a no-op.
function dismiss(ctx, item) {
  if (!item.fired && item.sid) ctx.unschedule(item.sid);
  ctx.emit({ type: N.ev("done"), id: item.id });
}

// A reminder is { id, text, when, ts, sid, fired, firedAt }, folded soonest-first.
// addItem dedupes by id and returns a fresh array (so the sort is always safe);
// remind.fire flags one as alerted and records WHEN it fired (firedAt = the
// event's send time) — that drives the linger-then-tuck into "Previous reminders",
// derived in the render (partitionByGrace), never by a timer mutating state.
// remind.done removes it. `sid` is the server schedule id ("" when scheduling
// failed and the client owns best-effort firing).
export const app = defineApp({
  name: "remind",
  title: "Reminders",
  blurb: "Set a reminder", // sidebar subtitle before first use (sync w/ native)
  glyph: "⏰",
  scope: "personal",
  // Also addable to a group chat (⋮ → Add apps): shared reminders for the whole
  // group — the server delivers remind.fire into the GROUP thread, so every
  // member folds it, sees the bubble, and gets the push. Same events, same
  // reducer, a different thread; /remind there scopes to the group instance.
  groupCapable: true,
  initialState: () => ({ items: [] }),
  events: {
    [N.ev("add")]: (s, e) => {
      if (!e.id || !e.text || !e.when) return s;
      const items = addItem(s.items, { id: e.id, text: e.text, when: e.when, ts: e.ts || 0, sid: e.sid || "", fired: false, firedAt: 0 });
      items.sort((a, b) => a.when - b.when);
      return { items };
    },
    [N.ev("fire")]: (s, e) => ({ items: updateItem(s.items, e.id, { fired: true, firedAt: e.ts || 0 }) }),
    [N.ev("done")]: (s, e) => ({ items: removeItem(s.items, e.id) }),
  },
  commands: {
    "/remind": {
      desc: "Set a reminder",
      args: "<what> <when>",
      run: (args, ctx) => {
        const p = parseReminder(args);
        // No parseable time → ask for one. Worded for BOTH entry paths — typed
        // as /remind anywhere, or plain text in the Reminders thread (this is
        // the app's defaultCommand) — and carrying no `short`, so it renders
        // even in-thread (an error is the command's only feedback there).
        if (!p) return ctx.reply({ text: "When should I remind you? Try “call mum in 10 minutes”, “standup at 9:00”, or “renew passport | 2026-08-01”." });
        addReminder(ctx, p.text, p.when);
        // `short` is what the reply collapses to once it calms down (~30s): a terse
        // "Reminders added “…”" one-liner, vs. the loud "I'll remind you: …" card.
        ctx.reply({ text: `I'll remind you: “${p.text}”.`, short: `added “${p.text}”`, actions: [{ label: "View reminders", run: ctx.open }] });
      },
    },
  },
  // Plain text typed into the Reminders chat IS a /remind — "what + when" is
  // this app's whole grammar, so the global verb doubles as the default (no
  // separate local /add needed). Missing time → the usage reply above asks.
  defaultCommand: "/remind",
  composerPlaceholder: "Remind me… e.g. call mum in 2h",

  // The bot's chat-view line for one event: an app-thread opens as a conversation
  // with its bot (Change 3), so its events read as messages. null = no line.
  // No `notify` hook: a fired reminder isn't a floating toast — it arrives here as
  // a message in the Reminders thread (with a sidebar unread + push when you're
  // elsewhere), which is the whole point of the DM model.
  chatIntro:
    "This is the start of your chat history with Reminders. Just type what and when — e.g. call mum in 10 minutes, or standup at 9:00. You can see and manage your reminders in the Interface view.",

  chatMessage(e, opts) {
    // Firing is the bot messaging YOU (a bubble); setting one is an action you
    // took. In a GROUP the bubble speaks to everyone — the reminder may have
    // been set by another member, so "you asked me" would be wrong there.
    if (e.type === N.ev("fire")) {
      const body = (e.notice && e.notice.body) || "";
      return opts && opts.group ? `Reminder: “${body}”` : `You asked me to remind you: “${body}”`;
    }
    if (e.type === N.ev("add")) {
      const at = absTime(e.when);
      return { text: `set a reminder: “${e.text}”${at ? " — " + at : ""}`, action: true };
    }
    return null;
  },

  preview(e) {
    // The reminder text rides in the scheduled event's encrypted notice.
    if (e.type === N.ev("fire")) return "⏰ " + ((e.notice && e.notice.body) || "Reminder fired");
    return null;
  },

  unread(e) {
    return e.type === N.ev("fire");
  },

  styles: `
.remind-pane { max-width: 560px; margin: 0 auto; padding: 16px; width: 100%; box-sizing: border-box; }
.remind-form { display: flex; gap: 6px; margin-bottom: 6px; }
.remind-input {
  flex: 1 1 auto; min-width: 0; padding: 7px 10px; font: inherit; font-size: 14px;
  color: var(--ink); background: var(--panel);
  border: 1px solid var(--border); border-radius: 8px;
}
.remind-input::placeholder { color: var(--muted); }
.remind-input:focus { outline: none; border-color: var(--accent); }
.remind-add {
  flex: 0 0 auto; padding: 7px 14px; font: inherit; font-size: 14px; font-weight: 600;
  color: var(--accent-ink); background: var(--accent);
  border: none; border-radius: 8px; cursor: var(--ui-cursor, pointer);
}
.remind-hint { font-size: 12px; color: var(--muted); margin: 0 2px 14px; }
.remind-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; }
.remind-item {
  display: flex; align-items: flex-start; gap: 10px;
  padding: 10px 2px; border-bottom: 1px solid var(--border);
}
.remind-item:last-child { border-bottom: none; }
.remind-main { flex: 1 1 auto; min-width: 0; }
.remind-text { font-size: 14px; color: var(--ink); overflow-wrap: anywhere; }
.remind-item.fired .remind-text { color: var(--muted); text-decoration: line-through; }
.remind-when { margin-top: 2px; font-size: 12.5px; color: var(--muted); }
.remind-when.due { color: var(--accent); font-weight: 600; }
.remind-abs { margin-top: 1px; font-size: 12px; color: var(--muted); }
.remind-remove {
  flex: 0 0 auto; border: none; background: transparent; color: var(--muted);
  font-size: 18px; line-height: 1; cursor: var(--ui-cursor, pointer); padding: 0 2px;
  opacity: 0; transition: opacity 0.12s;
}
.remind-item:hover .remind-remove, .remind-remove:focus-visible { opacity: 1; }
@media (pointer: coarse) { .remind-remove { opacity: 1; } }
.remind-empty { color: var(--muted); font-size: 13px; text-align: center; padding: 18px 0; line-height: 1.5; }
/* A just-fired reminder carries a depleting ring for the grace window before it
   tucks into "Previous reminders" — a visible "moving to history" countdown. */
.remind-ring { flex: 0 0 auto; width: 18px; height: 18px; margin-top: 1px; }
.remind-ring-track { fill: none; stroke: var(--border); stroke-width: 2.5; }
.remind-ring-fill {
  fill: none; stroke: var(--accent); stroke-width: 2.5; stroke-linecap: round;
  stroke-dasharray: 62.83; stroke-dashoffset: 0;
  transform: rotate(-90deg); transform-origin: 50% 50%;
}
@keyframes remind-ring-deplete { to { stroke-dashoffset: 62.83; } }
.remind-previous { margin-top: 8px; }
.remind-previous-toggle {
  background: none; border: none; padding: 8px 2px; font: inherit; font-size: 13px; font-weight: 600;
  color: var(--muted); cursor: var(--ui-cursor, pointer);
}
.remind-previous-toggle:hover { color: var(--ink); }
`,

  // Personal scope: el is the full thread pane. Add form (mirrors the command),
  // then upcoming reminders soonest-first, then a collapsible "Previous reminders".
  // A 1s ticker keeps the relative labels live, fires anything now due (best-effort,
  // sid-less only), and repaints when a just-fired reminder tucks into Previous.
  render(state, el, ctx) {
    const items = (state && state.items) || [];
    const tid = ctx.threadId;
    // A fired reminder's completion time (firedAt); a legacy one (fired, no firedAt)
    // reads as long-fired (1) so it sits in Previous, not the upcoming list.
    const firedAt = (i) => (i.fired ? i.firedAt || 1 : 0);

    const pane = document.createElement("div");
    pane.className = N.cls("pane");

    const form = document.createElement("form");
    form.className = N.cls("form");
    const input = document.createElement("input");
    input.className = N.cls("input");
    input.type = "text";
    input.placeholder = "Call the plumber in 2h";
    input.setAttribute("aria-label", "Reminder");
    const add = document.createElement("button");
    add.type = "submit";
    add.className = N.cls("add");
    add.textContent = "Add";
    form.onsubmit = (ev) => {
      ev.preventDefault();
      const p = parseReminder(input.value);
      if (!p) return;
      addReminder(ctx, p.text, p.when);
      input.value = "";
    };
    form.append(input, add);
    pane.appendChild(form);

    const hint = document.createElement("p");
    hint.className = N.cls("hint");
    hint.textContent = "e.g. “… in 30m”, “… at 9:00”, or “… | 2026-08-01 14:00”";
    pane.appendChild(hint);

    const listEl = document.createElement("div"); // upcoming + just-fired (grace)
    pane.appendChild(listEl);
    const previousEl = document.createElement("div");
    previousEl.className = N.cls("previous");
    pane.appendChild(previousEl);
    el.appendChild(pane);

    // paint() rebuilds ONLY the list + previous containers (never the form), so the
    // ticker can repaint on a grace→Previous transition without clobbering typing.
    let archivedKey = null;
    const paint = () => {
      const now = Date.now();
      const { active, grace, archived } = partitionByGrace(items, firedAt, now);
      const pending = [...active].sort((a, b) => a.when - b.when); // soonest first
      const settling = [...grace].sort((a, b) => (a.firedAt || 0) - (b.firedAt || 0));
      const visible = [...pending, ...settling]; // upcoming, then just-fired (ringing)

      listEl.replaceChildren();
      if (!visible.length) {
        const empty = document.createElement("div");
        empty.className = N.cls("empty");
        empty.textContent = archived.length
          ? "No upcoming reminders."
          : "No reminders yet. Add one above, or type /remind in any chat.";
        listEl.appendChild(empty);
      } else {
        const ul = document.createElement("ul");
        ul.className = N.cls("list");
        for (const item of visible) ul.appendChild(buildRow(item, now, ctx));
        listEl.appendChild(ul);
      }

      previousEl.replaceChildren();
      if (archived.length) {
        const open = !!previousOpen[tid];
        const toggle = document.createElement("button");
        toggle.type = "button";
        toggle.className = N.cls("previous-toggle");
        toggle.textContent = `${open ? "▾" : "▸"} Previous reminders (${archived.length})`;
        toggle.onclick = () => {
          previousOpen[tid] = !previousOpen[tid];
          paint();
        };
        previousEl.appendChild(toggle);
        if (open) {
          const ul = document.createElement("ul");
          ul.className = N.cls("list");
          for (const item of [...archived].sort((a, b) => (b.firedAt || 0) - (a.firedAt || 0))) {
            ul.appendChild(buildRow(item, now, ctx));
          }
          previousEl.appendChild(ul);
        }
      }
      archivedKey = archived.map((i) => i.id).sort().join(",");
    };

    paint();

    // Live ticker: refresh the upcoming relative labels, client-fire the sid-less
    // stragglers whose scheduling failed, and repaint when the archived set changes
    // (a just-fired reminder's grace expired) so it tucks into Previous. Started via
    // ctx.interval, so the framework stops it on redraw / thread reset.
    const firedLocally = new Set(); // guard against re-firing within this render
    ctx.interval(() => {
      const now = Date.now();
      for (const li of listEl.querySelectorAll("." + N.cls("item"))) {
        if (li.classList.contains("fired")) continue; // settling/fired rows don't tick
        const id = li.dataset.id;
        const when = +li.dataset.when;
        const whenEl = li.querySelector("." + N.cls("when"));
        const due = now >= when;
        if (whenEl) {
          whenEl.textContent = relTime(when, now);
          whenEl.classList.toggle("due", due);
        }
        if (due && !firedLocally.has(id)) {
          firedLocally.add(id);
          const it = items.find((x) => x.id === id);
          if (it && !it.sid) fire(it, ctx); // no server schedule — client fallback
        }
      }
      const key = partitionByGrace(items, firedAt, now).archived.map((i) => i.id).sort().join(",");
      if (key !== archivedKey) paint();
    }, 1000);
  },
});

// The Previous-reminders section's expand state, per app-thread (module scope so
// it survives repaints / re-renders — transient UI, not fold state).
const previousOpen = {};

// buildRow renders one reminder row. Upcoming rows show a live countdown and a ×
// (cancel); a just-fired row shows a depleting ring (its grace window before it
// tucks into Previous) plus the ×; a Previous row shows when it fired and the ×
// (delete from history). Reminders aren't tap-to-toggle — there's nothing to undo
// about a reminder that already fired — so only the × acts.
function buildRow(item, now, ctx) {
  const grace = !!(item.fired && item.firedAt && now - item.firedAt < DONE_GRACE_MS);
  const li = document.createElement("li");
  li.className = N.cls("item") + (item.fired ? " fired" : "") + (grace ? " grace" : "");
  li.dataset.id = item.id;
  li.dataset.when = item.when;

  const main = document.createElement("div");
  main.className = N.cls("main");
  const text = document.createElement("div");
  text.className = N.cls("text");
  text.textContent = item.text; // user content — textContent, never innerHTML
  main.appendChild(text);

  const when = document.createElement("div");
  when.className = N.cls("when");
  if (item.fired) {
    when.textContent = item.firedAt ? "Reminded · " + relTime(item.firedAt, now) : "Reminded";
  } else {
    when.textContent = relTime(item.when, now);
    if (now >= item.when) when.classList.add("due");
  }
  main.appendChild(when);

  // Absolute time for an upcoming reminder more than a day out (relative alone is vague).
  if (!item.fired && item.when - now > 86400000) {
    const abs = document.createElement("div");
    abs.className = N.cls("abs");
    abs.textContent = absTime(item.when);
    main.appendChild(abs);
  }

  li.append(main);
  if (grace) li.append(graceRing(now - item.firedAt)); // depleting ring on its way to Previous
  li.append(removeButton(ctx, item));
  return li;
}

function removeButton(ctx, item) {
  const rm = document.createElement("button");
  rm.type = "button";
  rm.className = N.cls("remove");
  rm.setAttribute("aria-label", item.fired ? "Delete from history" : "Cancel reminder");
  rm.textContent = "×";
  rm.onclick = () => dismiss(ctx, item);
  return rm;
}

// An SVG ring that depletes over the grace window (duration DONE_GRACE_MS so the
// visual matches partitionByGrace). animation-delay is the negative elapsed time,
// so it picks up mid-countdown on a repaint rather than restarting.
function graceRing(elapsed) {
  const NS = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(NS, "svg");
  svg.setAttribute("class", N.cls("ring"));
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("aria-hidden", "true");
  const track = document.createElementNS(NS, "circle");
  track.setAttribute("class", N.cls("ring-track"));
  track.setAttribute("cx", "12");
  track.setAttribute("cy", "12");
  track.setAttribute("r", "10");
  const fill = document.createElementNS(NS, "circle");
  fill.setAttribute("class", N.cls("ring-fill"));
  fill.setAttribute("cx", "12");
  fill.setAttribute("cy", "12");
  fill.setAttribute("r", "10");
  fill.style.animation = `remind-ring-deplete ${DONE_GRACE_MS}ms linear forwards`;
  fill.style.animationDelay = `-${Math.max(0, Math.round(elapsed))}ms`;
  svg.append(track, fill);
  return svg;
}

// fire is the offline fallback: when a reminder's server schedule failed (no
// sid), the render ticker fires it best-effort while this pane is on screen. It
// emits remind.fire WITH the notice, so an offline reminder reads exactly like a
// server-delivered one — the bot's line in the Reminders chat, the sidebar
// preview — just surfaced later, by whichever of your devices had the pane open.
// Idempotent: the fold flags it, so reopening won't re-fire.
function fire(item, ctx) {
  ctx.emit({ type: N.ev("fire"), id: item.id, notice: { title: "⏰ Reminder", body: item.text } });
}
