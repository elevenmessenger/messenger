// The /countdown mini-app: personal countdowns to dates that matter. A command
// (or the in-pane form) emits typed events, a pure reducer folds them into a
// soonest-first list, and the full-pane render shows each countdown as a card
// with a live Nd HH:MM:SS readout. Every event is a normal encrypted message on
// the user's app thread, so countdowns are end-to-end encrypted and sync across
// devices for free; the server sees only ciphertext.
//
// Relative import (not "/static/apps.js") so the reducer is exercisable in Node
// tests while still resolving to /static/apps.js in the browser.
import { defineApp } from "../apps.js";

// Fold countdown events into { items: [{ id, name, when }] }, sorted soonest-
// first. Adds are last-writer-wins by id, so a re-folded add never duplicates.
export function reduce(state, e) {
  const items = state ? state.items.map((i) => ({ ...i })) : [];
  switch (e.type) {
    case "countdown.add": {
      if (!e.id || !e.name || typeof e.when !== "number") return { items };
      const next = items.filter((i) => i.id !== e.id);
      next.push({ id: e.id, name: e.name, when: e.when });
      next.sort((a, b) => a.when - b.when);
      return { items: next };
    }
    case "countdown.remove":
      return { items: items.filter((i) => i.id !== e.id) };
    default:
      return state || { items };
  }
}

// "1d 03:07:42" for the time left; days unpadded, H/M/S always two digits.
function fmtRemaining(ms) {
  const s = Math.max(0, Math.floor(ms / 1000));
  const pad = (n) => String(n).padStart(2, "0");
  const d = Math.floor(s / 86400);
  return `${d}d ${pad(Math.floor(s / 3600) % 24)}:${pad(Math.floor(s / 60) % 60)}:${pad(s % 60)}`;
}

// Parse "Name | 2027-01-01" / "Name | 2027-01-01 18:30" into an add event's
// fields, or null if either part is missing/unparseable (then emit nothing).
function parseAdd(args) {
  const parts = args.split("|");
  const name = (parts[0] || "").trim();
  const dateStr = (parts[1] || "").trim();
  if (!name || !dateStr) return null;
  const d = new Date(dateStr);
  if (isNaN(d.getTime())) return null;
  return { name, when: d.getTime() };
}

defineApp({
  name: "countdown",
  title: "Countdown",
  glyph: "⏳",
  scope: "personal",
  types: ["countdown.add", "countdown.remove"],
  commands: {
    "/countdown": (args, ctx) => {
      const parsed = parseAdd(args);
      if (parsed) ctx.emit({ type: "countdown.add", id: ctx.id(), ...parsed });
    },
  },
  reduce,

  // This app's CSS travels with it — the framework injects it once. It reads the
  // theme's CSS variables (var(--accent) etc.) so it follows the chosen theme.
  styles: `
.countdown-pane { display: flex; flex-direction: column; gap: 12px; padding: 12px; max-width: 560px; margin: 0 auto; width: 100%; box-sizing: border-box; }
.countdown-form { display: flex; gap: 6px; align-items: center; flex-wrap: wrap; }
.countdown-form input {
  border: 1px solid var(--border); border-radius: 8px; padding: 7px 10px;
  background: var(--panel); color: var(--ink); font: inherit; font-size: 14px;
}
.countdown-name-input { flex: 1 1 140px; min-width: 0; }
.countdown-date-input { flex: 0 1 auto; }
.countdown-add-btn {
  border: none; border-radius: 8px; padding: 7px 14px;
  background: var(--accent); color: var(--accent-ink); font: inherit; font-size: 14px;
  font-weight: 600; cursor: var(--ui-cursor, pointer);
}
.countdown-empty { color: var(--muted); font-size: 14px; text-align: center; padding: 24px 0; }
.countdown-card {
  border: 1px solid var(--border); border-radius: 12px; background: var(--panel);
  padding: 12px 14px; display: flex; align-items: center; gap: 12px;
}
.countdown-card-main { flex: 1 1 auto; min-width: 0; }
.countdown-card-name {
  font-size: 13px; font-weight: 600; color: var(--muted);
  letter-spacing: 0.02em; overflow-wrap: anywhere;
}
.countdown-card-time {
  font-size: 28px; font-weight: 700; color: var(--ink);
  font-variant-numeric: tabular-nums; line-height: 1.2;
}
.countdown-card.arrived .countdown-card-time { color: var(--accent); }
.countdown-remove {
  flex: 0 0 auto; border: none; background: transparent; color: var(--muted);
  font-size: 20px; line-height: 1; cursor: var(--ui-cursor, pointer); padding: 0 2px;
  opacity: 0; transition: opacity 0.12s;
}
.countdown-card:hover .countdown-remove, .countdown-remove:focus-visible { opacity: 1; }
@media (pointer: coarse) { .countdown-remove { opacity: 1; } }
`,

  // Personal scope: el is the full thread pane. One shared interval drives every
  // card's readout; render clears the previous one first so re-renders (each
  // folded event re-runs render) never leak timers.
  render(state, el, ctx) {
    if (el._timer) {
      clearInterval(el._timer);
      el._timer = null;
    }
    const items = (state && state.items) || [];

    const pane = document.createElement("div");
    pane.className = "countdown-pane";

    // Compact add form, so countdowns can be added without the slash command.
    const form = document.createElement("form");
    form.className = "countdown-form";
    const nameIn = document.createElement("input");
    nameIn.type = "text";
    nameIn.className = "countdown-name-input";
    nameIn.placeholder = "Name";
    nameIn.setAttribute("aria-label", "Countdown name");
    const dateIn = document.createElement("input");
    dateIn.type = "date";
    dateIn.className = "countdown-date-input";
    dateIn.setAttribute("aria-label", "Countdown date");
    const addBtn = document.createElement("button");
    addBtn.type = "submit";
    addBtn.className = "countdown-add-btn";
    addBtn.textContent = "Add";
    form.onsubmit = (ev) => {
      ev.preventDefault();
      const name = nameIn.value.trim();
      const d = new Date(dateIn.value.trim());
      if (!name || !dateIn.value.trim() || isNaN(d.getTime())) return;
      ctx.emit({ type: "countdown.add", id: ctx.id(), name, when: d.getTime() });
      nameIn.value = "";
      dateIn.value = "";
    };
    form.append(nameIn, dateIn, addBtn);
    pane.appendChild(form);

    if (!items.length) {
      const empty = document.createElement("div");
      empty.className = "countdown-empty";
      empty.textContent = "No countdowns yet — add one above, or /countdown Name | 2027-01-01";
      pane.appendChild(empty);
    }

    // Build the cards, keeping (timeEl, when) pairs for the shared ticker. Each
    // tick rewrites only the readout text in place; an arrived card is written
    // once and then dropped from the tick list.
    const live = [];
    const tickOne = (entry) => {
      const left = entry.when - Date.now();
      if (left <= 0) {
        entry.timeEl.textContent = "arrived 🎉";
        entry.card.classList.add("arrived");
        return false;
      }
      entry.timeEl.textContent = fmtRemaining(left);
      return true;
    };
    for (const item of items) {
      const card = document.createElement("div");
      card.className = "countdown-card";

      const main = document.createElement("div");
      main.className = "countdown-card-main";
      const name = document.createElement("div");
      name.className = "countdown-card-name";
      name.textContent = item.name; // textContent — never innerHTML for user content
      const time = document.createElement("div");
      time.className = "countdown-card-time";
      main.append(name, time);

      const rm = document.createElement("button");
      rm.type = "button";
      rm.className = "countdown-remove";
      rm.setAttribute("aria-label", "Remove");
      rm.textContent = "×";
      rm.onclick = () => ctx.emit({ type: "countdown.remove", id: item.id });

      card.append(main, rm);
      pane.appendChild(card);

      const entry = { timeEl: time, when: item.when, card };
      if (tickOne(entry)) live.push(entry);
    }

    el.appendChild(pane);

    if (live.length) {
      el._timer = setInterval(() => {
        for (let i = live.length - 1; i >= 0; i--) {
          if (!tickOne(live[i])) live.splice(i, 1);
        }
        if (!live.length) {
          clearInterval(el._timer);
          el._timer = null;
        }
      }, 1000);
    }
  },
});
