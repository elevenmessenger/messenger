// The Reminders mini-app: nudge yourself about something later. From any chat,
//   /remind Call the plumber in 2h
//   /remind Standup at 9:00
//   /remind Renew passport | 2026-08-01
// files a reminder into your own reminders thread (its own sidebar spot), where
// it lives as a normal encrypted event — the server sees ciphertext, never the
// text or the time.
//
// Firing is best-effort and client-side: while the Reminders app is open, due
// reminders raise a browser notification (if you've allowed them) and are marked
// as fired. A reminder set and never re-opened won't alert on its own — reliable
// firing when the app is closed needs a server-scheduled nudge, which is a
// deliberately separate decision (it would let the server see *when*, not what).
//
// Relative import (not "/static/apps.js") so the parser + reducer are exercisable
// in Node tests while still resolving to /static/apps.js in the browser.
import { defineApp } from "../apps.js";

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
  const dt = new Date(+m[1], +m[2] - 1, +m[3], m[4] ? +m[4] : 9, m[5] ? +m[5] : 0, 0, 0);
  const t = dt.getTime();
  return isNaN(t) ? null : t;
}

// parseReminder splits "<text> <when>" into { text, when(epoch ms) }, or null if
// no time expression is found. Three shapes, tried in order:
//   "… | 2026-08-01[ 14:00]"   explicit date/time after a bar
//   "… in 2h" / "in 45m" / …   relative from now
//   "… at 15:30"               next occurrence of that clock time
// `now` is injectable so the parser is deterministic in tests.
export function parseReminder(raw, now = Date.now()) {
  const s = (raw || "").trim();
  if (!s) return null;

  const bar = s.indexOf("|");
  if (bar >= 0) {
    const text = s.slice(0, bar).trim();
    const when = parseAbsolute(s.slice(bar + 1).trim());
    return text && when ? { text, when } : null;
  }

  let m = s.match(/^(.*?)\s+in\s+(\d+)\s*(seconds?|secs?|s|minutes?|mins?|m|hours?|hrs?|h|days?|d|weeks?|w)\s*$/i);
  if (m && m[1].trim()) {
    const ms = unitMs(m[3]);
    return ms ? { text: m[1].trim(), when: now + +m[2] * ms } : null;
  }

  m = s.match(/^(.*?)\s+at\s+(\d{1,2}):(\d{2})\s*$/i);
  if (m && m[1].trim()) {
    const when = nextClockTime(+m[2], +m[3], now);
    return when ? { text: m[1].trim(), when } : null;
  }

  return null;
}

// ---- reducer (pure, unit-tested) ----------------------------------------

// Fold reminder events into { items: [{ id, text, when, ts, fired }] }, soonest
// first. Adds dedupe by id; `remind.fire` flags a reminder as already alerted (so
// it's not re-notified and shows as done); `remind.done` removes it. The sort
// keeps the fold order-independent.
export function reduce(state, e) {
  const items = state ? state.items.map((i) => ({ ...i })) : [];
  switch (e.type) {
    case "remind.add":
      if (e.id && e.text && e.when && !items.some((i) => i.id === e.id)) {
        items.push({ id: e.id, text: e.text, when: e.when, ts: e.ts || 0, fired: false });
        items.sort((a, b) => a.when - b.when);
      }
      return { items };
    case "remind.fire":
      return { items: items.map((i) => (i.id === e.id ? { ...i, fired: true } : i)) };
    case "remind.done":
      return { items: items.filter((i) => i.id !== e.id) };
    default:
      return state || { items };
  }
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

defineApp({
  name: "remind",
  title: "Reminders",
  glyph: "⏰",
  scope: "personal",
  types: ["remind.add", "remind.fire", "remind.done"],
  commands: {
    "/remind": (args, ctx) => {
      const p = parseReminder(args);
      if (p) ctx.emit({ type: "remind.add", id: ctx.id(), text: p.text, when: p.when, ts: Date.now() });
    },
  },
  reduce,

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
.remind-enable {
  display: block; width: 100%; margin-bottom: 14px; padding: 8px; font: inherit; font-size: 13px;
  color: var(--ink); background: var(--bubble-them); border: 1px solid var(--border);
  border-radius: 8px; cursor: var(--ui-cursor, pointer);
}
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
`,

  // Personal scope: el is the full thread pane. Add form (mirrors the command),
  // then reminders soonest-first. A 1s ticker keeps the relative labels live and
  // fires anything now due — best-effort, while this pane is on screen.
  render(state, el, ctx) {
    const items = (state && state.items) || [];

    const pane = document.createElement("div");
    pane.className = "remind-pane";

    const form = document.createElement("form");
    form.className = "remind-form";
    const input = document.createElement("input");
    input.className = "remind-input";
    input.type = "text";
    input.placeholder = "Call the plumber in 2h";
    input.setAttribute("aria-label", "Reminder");
    const add = document.createElement("button");
    add.type = "submit";
    add.className = "remind-add";
    add.textContent = "Add";
    form.onsubmit = (ev) => {
      ev.preventDefault();
      const p = parseReminder(input.value);
      if (!p) return;
      ctx.emit({ type: "remind.add", id: ctx.id(), text: p.text, when: p.when, ts: Date.now() });
      input.value = "";
    };
    form.append(input, add);
    pane.appendChild(form);

    const hint = document.createElement("p");
    hint.className = "remind-hint";
    hint.textContent = "e.g. “… in 30m”, “… at 9:00”, or “… | 2026-08-01 14:00”";
    pane.appendChild(hint);

    // Offer to turn on browser notifications if they're allowable but not yet
    // granted — without them a due reminder can only mark itself done, silently.
    if (typeof Notification !== "undefined" && Notification.permission === "default") {
      const enable = document.createElement("button");
      enable.type = "button";
      enable.className = "remind-enable";
      enable.textContent = "🔔 Enable reminder alerts";
      enable.onclick = () => Notification.requestPermission().then(() => enable.remove());
      pane.appendChild(enable);
    }

    if (!items.length) {
      const empty = document.createElement("div");
      empty.className = "remind-empty";
      empty.textContent = "No reminders yet. Add one above, or type /remind in any chat.";
      pane.appendChild(empty);
    } else {
      const list = document.createElement("ul");
      list.className = "remind-list";
      for (const item of items) {
        const li = document.createElement("li");
        li.className = "remind-item" + (item.fired ? " fired" : "");
        li.dataset.id = item.id;
        li.dataset.when = item.when;

        const main = document.createElement("div");
        main.className = "remind-main";

        const text = document.createElement("div");
        text.className = "remind-text";
        text.textContent = item.text; // user content — textContent, never innerHTML
        main.appendChild(text);

        const when = document.createElement("div");
        when.className = "remind-when";
        main.appendChild(when);

        // Absolute time for anything more than a day out (relative alone is vague).
        if (item.when - Date.now() > 86400000) {
          const abs = document.createElement("div");
          abs.className = "remind-abs";
          abs.textContent = absTime(item.when);
          main.appendChild(abs);
        }

        const rm = document.createElement("button");
        rm.type = "button";
        rm.className = "remind-remove";
        rm.setAttribute("aria-label", "Remove reminder");
        rm.textContent = "×";
        rm.onclick = () => ctx.emit({ type: "remind.done", id: item.id });

        li.append(main, rm);
        list.appendChild(li);
      }
      pane.appendChild(list);
    }

    el.appendChild(pane);

    // Live ticker: refresh the relative labels and fire anything now due. Cleared
    // on the next render (el is rebuilt each time), so at most one interval runs.
    if (el._remindTimer) clearInterval(el._remindTimer);
    const fired = new Set(); // guard against re-firing within this render's lifetime
    const tick = () => {
      const now = Date.now();
      for (const li of pane.querySelectorAll(".remind-item")) {
        const id = li.dataset.id;
        const when = +li.dataset.when;
        const whenEl = li.querySelector(".remind-when");
        const isFired = li.classList.contains("fired");
        const due = now >= when;
        if (whenEl) {
          whenEl.textContent = isFired ? "Reminded" : relTime(when, now);
          whenEl.classList.toggle("due", due && !isFired);
        }
        if (due && !isFired && !fired.has(id)) {
          fired.add(id);
          const it = items.find((x) => x.id === id);
          if (it) fire(it, ctx);
        }
      }
    };
    tick();
    el._remindTimer = setInterval(tick, 1000);
  },
});

// fire raises a best-effort notification for a due reminder and records that it
// fired (idempotent — reduce flags it, so reopening won't alert again).
function fire(item, ctx) {
  try {
    if (typeof Notification !== "undefined" && Notification.permission === "granted") {
      new Notification("⏰ Reminder", { body: item.text, tag: "lchat-remind-" + item.id });
    }
  } catch {}
  ctx.emit({ type: "remind.fire", id: item.id });
}
