// The to-do mini-app: your own personal checklist. It's a `personal` app, so it
// lives as its own thread in the sidebar and renders full-pane; `/todo buy milk`
// typed in ANY chat files into it. Every action is a normal encrypted message on
// the app's thread, so the list syncs across your devices for free and the server
// only ever sees ciphertext — never a to-do.
//
// Relative import (not "/static/apps.js") so the reducer is exercisable in Node
// tests while still resolving to /static/apps.js in the browser.
import { defineApp, addItem, updateItem, removeItem, partitionByGrace, DONE_GRACE_MS } from "../apps.js";

// A to-do is { id, text, done, doneAt, by }. The events map below IS the model:
// its keys are the event types this app owns, its values fold each event into new
// state. The collection helpers keep the fold idempotent (addItem dedupes by id)
// and snapshot-safe (every op returns a new array). `doneAt` is the send time of
// the check-off (e.ts) — it drives the "linger then tuck away" behaviour, but note
// the REDUCER only records it: the grace-period / archive split is derived in the
// render from the clock (see partitionByGrace), never by a timer mutating state.
export const app = defineApp({
  name: "todo",
  title: "To-do",
  glyph: "✓",
  scope: "personal",
  initialState: () => ({ items: [] }),
  events: {
    "todo.add": (s, e) => (e.text ? { items: addItem(s.items, { id: e.id, text: e.text, done: false, doneAt: 0, by: e.name || "" }) } : s),
    // Record WHEN it was checked off (the sender's send time) so every device folds
    // the same doneAt and the grace→archive transition converges.
    "todo.done": (s, e) => ({ items: updateItem(s.items, e.id, { done: true, doneAt: e.ts || 0 }) }),
    "todo.reopen": (s, e) => ({ items: updateItem(s.items, e.id, { done: false, doneAt: 0 }) }),
    "todo.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },
  commands: {
    "/todo": {
      desc: "Add a to-do",
      args: "<task>",
      run: (args, ctx) => {
        const text = args.trim();
        if (!text) return ctx.reply({ text: "Usage: /todo <task> — e.g. /todo buy milk" });
        ctx.emit({ type: "todo.add", id: ctx.id(), text });
        // `short` is the terse one-liner the reply calms down to (~30s): "To-do
        // added “…”", vs. the loud "Added “…” to your to-do list." card.
        ctx.reply({ text: `Added “${text}” to your to-do list.`, short: `added “${text}”`, actions: [{ label: "View to-do", run: ctx.open }] });
      },
    },
  },

  // Adding a to-do reads as an action in the chat history (a /me-style line);
  // done/reopen/remove happen in the Interface view and carry no text, so they
  // don't clutter the chat.
  chatMessage(e) {
    if (e.type === "todo.add") return { text: `added “${e.text}”`, action: true };
    return null;
  },

  // The empty-state intro shown the first time you open this bot's chat.
  chatIntro:
    "This is the start of your chat history with To-do. Type /todo Something to add a to-do — e.g. /todo buy milk. You can see, add, and check off to-dos in the Interface view.",

  // This app's CSS travels with it — the framework injects it once. It reads the
  // theme's CSS variables (var(--accent) etc.) so it follows the chosen theme.
  styles: `
.todo-add { display: flex; gap: 8px; }
.todo-input {
  flex: 1 1 auto; width: auto; padding: 10px 12px; border-radius: 12px;
  border: 1px solid var(--border); background: var(--panel); color: var(--ink);
}
.todo-add-btn { flex: 0 0 auto; }
.todo-count { font-size: 12px; font-weight: 600; color: var(--muted); letter-spacing: 0.02em; margin-top: 8px; }
.todo-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 4px; }
.todo-item { display: flex; align-items: center; gap: 10px; padding: 6px 8px; margin: 0 -8px; border-radius: 8px; cursor: var(--ui-cursor, pointer); }
.todo-item:hover { background: var(--bubble-them); }
.todo-check {
  position: relative; flex: 0 0 auto; width: 20px; height: 20px; border-radius: 50%;
  border: 1.5px solid var(--border); background: transparent; color: var(--accent-ink);
  font-size: 13px; line-height: 1; display: flex; align-items: center; justify-content: center;
  cursor: var(--ui-cursor, pointer); padding: 0;
}
.todo-item.done .todo-check { background: var(--accent); border-color: var(--accent); color: var(--accent-ink); }
/* During the grace period the circle carries a depleting ring; drop the solid fill
   and border so the ring reads clearly, keep the ✓. */
.todo-item.grace .todo-check { background: transparent; border-color: transparent; }
.todo-ring { position: absolute; inset: -1.5px; width: 23px; height: 23px; }
.todo-ring-track { fill: none; stroke: var(--border); stroke-width: 2; }
.todo-ring-fill {
  fill: none; stroke: var(--accent); stroke-width: 2; stroke-linecap: round;
  stroke-dasharray: 62.83; stroke-dashoffset: 0;
  transform: rotate(-90deg); transform-origin: 50% 50%;
}
@keyframes todo-ring-deplete { to { stroke-dashoffset: 62.83; } }
.todo-check .todo-tick { position: relative; z-index: 1; }
.todo-text { flex: 1 1 auto; min-width: 0; overflow-wrap: anywhere; }
.todo-item.done .todo-text { text-decoration: line-through; color: var(--muted); }
.todo-remove {
  flex: 0 0 auto; border: none; background: transparent; color: var(--muted);
  font-size: 20px; line-height: 1; cursor: var(--ui-cursor, pointer); padding: 0 4px;
  opacity: 0; transition: opacity 0.12s;
}
.todo-item:hover .todo-remove, .todo-remove:focus-visible { opacity: 1; }
@media (pointer: coarse) { .todo-remove { opacity: 1; } }
.todo-completed { margin-top: 12px; }
.todo-completed-toggle {
  background: none; border: none; padding: 6px 2px; font: inherit; font-size: 13px; font-weight: 600;
  color: var(--muted); cursor: var(--ui-cursor, pointer);
}
.todo-completed-toggle:hover { color: var(--ink); }
.todo-list--done { margin-top: 2px; }
`,

  // Full-pane render: add row, a count line, the live checklist (active items plus
  // ones inside their grace window), then a collapsible "Completed" section.
  render(state, el, ctx) {
    const items = (state && state.items) || [];
    const tid = ctx.threadId;

    const form = document.createElement("form");
    form.className = "todo-add";
    const input = document.createElement("input");
    input.className = "todo-input";
    input.placeholder = "Add a to-do…";
    input.maxLength = 200;
    const add = document.createElement("button");
    add.type = "submit";
    add.textContent = "Add";
    form.append(input, add);
    form.onsubmit = (ev) => {
      ev.preventDefault();
      const t = input.value.trim();
      if (t) {
        ctx.emit({ type: "todo.add", id: ctx.id(), text: t });
        input.value = "";
      }
      input.focus();
    };
    el.appendChild(form);

    const count = document.createElement("div");
    count.className = "todo-count";
    el.appendChild(count);

    const list = document.createElement("ul");
    list.className = "todo-list";
    el.appendChild(list);

    const completed = document.createElement("div");
    completed.className = "todo-completed";
    el.appendChild(completed);

    // paint() rebuilds ONLY the count + list + completed containers (never the
    // form), so the ticker can repaint on a grace→archive transition without
    // clobbering what you're typing. A done item with no doneAt (from before this
    // feature) reads as long-archived (doneAt = 1), so old completed items tuck
    // straight into the Completed section rather than reappearing as active.
    const doneAt = (i) => (i.done ? i.doneAt || 1 : 0);
    let archivedKey = null;
    const paint = () => {
      const now = Date.now();
      const { active, archived } = partitionByGrace(items, doneAt, now);

      count.textContent = items.length ? (active.length ? `${active.length} left` : "all done 🎉") : "No to-dos yet — add one above";

      // Visible list = everything not yet archived, newest-first, IN PLACE (a
      // just-checked item stays where it sits, struck-through with its ring).
      const archivedIds = new Set(archived.map((i) => i.id));
      list.replaceChildren();
      for (const item of [...items].reverse()) {
        if (!archivedIds.has(item.id)) list.appendChild(buildRow(item, now, ctx));
      }

      completed.replaceChildren();
      if (archived.length) {
        const open = !!completedOpen[tid];
        const toggle = document.createElement("button");
        toggle.type = "button";
        toggle.className = "todo-completed-toggle";
        toggle.textContent = `${open ? "▾" : "▸"} Completed (${archived.length})`;
        toggle.onclick = () => {
          completedOpen[tid] = !completedOpen[tid];
          paint();
        };
        completed.appendChild(toggle);
        if (open) {
          const ul = document.createElement("ul");
          ul.className = "todo-list todo-list--done";
          for (const item of [...archived].sort((a, b) => (b.doneAt || 0) - (a.doneAt || 0))) {
            ul.appendChild(buildRow(item, now, ctx));
          }
          completed.appendChild(ul);
        }
      }
      archivedKey = [...archivedIds].sort().join(",");
    };

    paint();

    // Repaint only when the archived set changes (a grace window expired) — so the
    // form is never wiped and the CSS ring animations don't restart each second.
    ctx.interval(() => {
      const now = Date.now();
      const key = partitionByGrace(items, doneAt, now).archived.map((i) => i.id).sort().join(",");
      if (key !== archivedKey) paint();
    }, 1000);
  },
});

// The completed section's expand state, per app-thread (module scope so it
// survives repaints and re-renders — it's transient UI, not fold state).
const completedOpen = {};

// buildRow renders one to-do row. Tapping anywhere on the row toggles done/reopen
// (so a tap during the grace period is the "undo"); the × removes it. A row inside
// its grace window shows a depleting ring around the ✓ — a visible countdown until
// it tucks into Completed.
function buildRow(item, now, ctx) {
  const grace = !!(item.done && item.doneAt && now - item.doneAt < DONE_GRACE_MS);
  const li = document.createElement("li");
  li.className = "todo-item" + (item.done ? " done" : "") + (grace ? " grace" : "");
  if (grace) li.title = "Tap to undo";
  li.onclick = () => ctx.emit({ type: item.done ? "todo.reopen" : "todo.done", id: item.id });

  const check = document.createElement("button");
  check.type = "button";
  check.className = "todo-check";
  check.setAttribute("aria-label", item.done ? "Reopen" : "Mark done");
  // No own handler: the click bubbles to the row's toggle. Keeping it a real
  // <button> means it stays keyboard-focusable and labelled (Space/Enter works).
  if (grace) {
    check.appendChild(graceRing(now - item.doneAt));
    const tick = document.createElement("span");
    tick.className = "todo-tick";
    tick.textContent = "✓";
    check.appendChild(tick);
  } else {
    check.textContent = item.done ? "✓" : "";
  }

  const text = document.createElement("span");
  text.className = "todo-text";
  text.textContent = item.text; // textContent — never innerHTML for user content

  const rm = document.createElement("button");
  rm.type = "button";
  rm.className = "todo-remove";
  rm.setAttribute("aria-label", "Remove");
  rm.textContent = "×";
  rm.onclick = (e) => {
    e.stopPropagation(); // remove the item — don't also toggle the row
    ctx.emit({ type: "todo.remove", id: item.id });
  };

  li.append(check, text, rm);
  return li;
}

// An SVG ring that depletes over the grace window. animation-delay is set to the
// negative elapsed time so it picks up mid-countdown on a repaint (or reopen) —
// the duration is DONE_GRACE_MS so JS and the visual stay in lockstep.
function graceRing(elapsed) {
  const NS = "http://www.w3.org/2000/svg";
  const svg = document.createElementNS(NS, "svg");
  svg.setAttribute("class", "todo-ring");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("aria-hidden", "true");
  const track = document.createElementNS(NS, "circle");
  track.setAttribute("class", "todo-ring-track");
  track.setAttribute("cx", "12");
  track.setAttribute("cy", "12");
  track.setAttribute("r", "10");
  const fill = document.createElementNS(NS, "circle");
  fill.setAttribute("class", "todo-ring-fill");
  fill.setAttribute("cx", "12");
  fill.setAttribute("cy", "12");
  fill.setAttribute("r", "10");
  fill.style.animation = `todo-ring-deplete ${DONE_GRACE_MS}ms linear forwards`;
  fill.style.animationDelay = `-${Math.max(0, Math.round(elapsed))}ms`;
  svg.append(track, fill);
  return svg;
}
