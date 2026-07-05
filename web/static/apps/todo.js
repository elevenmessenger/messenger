// The to-do mini-app: your own personal checklist. It's a `personal` app, so it
// lives as its own thread in the sidebar and renders full-pane; `/todo buy milk`
// typed in ANY chat files into it. Every action is a normal encrypted message on
// the app's thread, so the list syncs across your devices for free and the server
// only ever sees ciphertext — never a to-do.
//
// Relative import (not "/static/apps.js") so the reducer is exercisable in Node
// tests while still resolving to /static/apps.js in the browser.
import { defineApp, addItem, updateItem, removeItem } from "../apps.js";

// A to-do is { id, text, done, by }. The events map below IS the model: its keys
// are the event types this app owns, its values fold each event into new state.
// The collection helpers keep the fold idempotent (addItem dedupes by id) and
// snapshot-safe (every op returns a new array) — so folding the same window twice
// on reopen never duplicates, and two devices converge. `by` is the sender's
// screen name, injected by the transport as `e.name`.
export const app = defineApp({
  name: "todo",
  title: "To-do",
  glyph: "✓",
  scope: "personal",
  initialState: () => ({ items: [] }),
  events: {
    "todo.add": (s, e) => (e.text ? { items: addItem(s.items, { id: e.id, text: e.text, done: false, by: e.name || "" }) } : s),
    "todo.done": (s, e) => ({ items: updateItem(s.items, e.id, { done: true }) }),
    "todo.reopen": (s, e) => ({ items: updateItem(s.items, e.id, { done: false }) }),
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
.todo-count { font-size: 12px; font-weight: 600; color: var(--muted); letter-spacing: 0.02em; }
.todo-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 4px; }
.todo-item { display: flex; align-items: center; gap: 10px; padding: 6px 8px; margin: 0 -8px; border-radius: 8px; cursor: var(--ui-cursor, pointer); }
.todo-item:hover { background: var(--bubble-them); }
.todo-check {
  flex: 0 0 auto; width: 20px; height: 20px; border-radius: 50%;
  border: 1.5px solid var(--border); background: transparent; color: var(--accent-ink);
  font-size: 13px; line-height: 1; display: flex; align-items: center; justify-content: center;
  cursor: var(--ui-cursor, pointer); padding: 0;
}
.todo-item.done .todo-check { background: var(--accent); border-color: var(--accent); color: var(--accent-ink); }
.todo-text { flex: 1 1 auto; min-width: 0; overflow-wrap: anywhere; }
.todo-item.done .todo-text { text-decoration: line-through; color: var(--muted); }
.todo-remove {
  flex: 0 0 auto; border: none; background: transparent; color: var(--muted);
  font-size: 20px; line-height: 1; cursor: var(--ui-cursor, pointer); padding: 0 4px;
  opacity: 0; transition: opacity 0.12s;
}
.todo-item:hover .todo-remove, .todo-remove:focus-visible { opacity: 1; }
@media (pointer: coarse) { .todo-remove { opacity: 1; } }
`,

  // Full-pane render: an add row on top, a count line, then the checklist.
  render(state, el, ctx) {
    const items = (state && state.items) || [];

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

    const open = items.filter((i) => !i.done).length;
    const count = document.createElement("div");
    count.className = "todo-count";
    count.textContent = items.length ? (open ? `${open} left` : "all done 🎉") : "No to-dos yet — add one above";
    el.appendChild(count);

    const list = document.createElement("ul");
    list.className = "todo-list";
    // Newest on top: the fold appends new items, so render the list reversed.
    for (const item of [...items].reverse()) {
      const li = document.createElement("li");
      li.className = "todo-item" + (item.done ? " done" : "");
      // Tapping anywhere on the row checks it off (or reopens it) — the whole item
      // is the target, not just the little circle. Remove (×) stops the click from
      // also toggling (see its handler below).
      li.onclick = () => ctx.emit({ type: item.done ? "todo.reopen" : "todo.done", id: item.id });

      const check = document.createElement("button");
      check.type = "button";
      check.className = "todo-check";
      check.setAttribute("aria-label", item.done ? "Reopen" : "Mark done");
      check.textContent = item.done ? "✓" : "";
      // No own handler: the click bubbles to the row's toggle. Keeping it a real
      // <button> means it stays keyboard-focusable and labelled, so Space/Enter
      // on the circle checks the item off too.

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
      list.appendChild(li);
    }
    el.appendChild(list);
  },
});
