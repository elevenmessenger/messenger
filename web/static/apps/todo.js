// The to-do mini-app: your own personal checklist. It's a `personal` app, so it
// lives as its own thread in the sidebar and renders full-pane; `/todo buy milk`
// typed in ANY chat files into it. Every action is a normal encrypted message on
// the app's thread, so the list syncs across your devices for free and the server
// only ever sees ciphertext — never a to-do.
//
// Relative import (not "/static/apps.js") so the reducer is exercisable in Node
// tests while still resolving to /static/apps.js in the browser.
import { defineApp } from "../apps.js";

// Fold to-do events into { items: [{ id, text, done, by }] }. Append-only events
// (add / done / reopen / remove), deduped by id, make the fold order-independent
// and idempotent — the same event folded twice is a no-op.
export function reduce(state, e) {
  const items = state ? state.items.map((i) => ({ ...i })) : [];
  switch (e.type) {
    case "todo.add":
      if (e.id && e.text && !items.some((i) => i.id === e.id)) {
        items.push({ id: e.id, text: e.text, done: false, by: e.name || "" });
      }
      return { items };
    case "todo.done":
    case "todo.reopen": {
      const it = items.find((i) => i.id === e.id);
      if (it) it.done = e.type === "todo.done";
      return { items };
    }
    case "todo.remove":
      return { items: items.filter((i) => i.id !== e.id) };
    default:
      return state || { items };
  }
}

export const commands = {
  "/todo": (args, ctx) => {
    const text = args.trim();
    if (text) ctx.emit({ type: "todo.add", id: ctx.id(), text });
  },
};

defineApp({
  name: "todo",
  title: "To-do",
  glyph: "✓",
  scope: "personal",
  types: ["todo.add", "todo.done", "todo.reopen", "todo.remove"],
  commands,
  reduce,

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
.todo-item { display: flex; align-items: center; gap: 10px; padding: 6px 2px; }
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
    for (const item of items) {
      const li = document.createElement("li");
      li.className = "todo-item" + (item.done ? " done" : "");

      const check = document.createElement("button");
      check.type = "button";
      check.className = "todo-check";
      check.setAttribute("aria-label", item.done ? "Reopen" : "Mark done");
      check.textContent = item.done ? "✓" : "";
      check.onclick = () => ctx.emit({ type: item.done ? "todo.reopen" : "todo.done", id: item.id });

      const text = document.createElement("span");
      text.className = "todo-text";
      text.textContent = item.text; // textContent — never innerHTML for user content

      const rm = document.createElement("button");
      rm.type = "button";
      rm.className = "todo-remove";
      rm.setAttribute("aria-label", "Remove");
      rm.textContent = "×";
      rm.onclick = () => ctx.emit({ type: "todo.remove", id: item.id });

      li.append(check, text, rm);
      list.appendChild(li);
    }
    el.appendChild(list);
  },
});
