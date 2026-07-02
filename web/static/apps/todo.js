// The /todo mini-app: a shared to-do list per thread. Proves the mini-app model
// end to end — a command that emits typed events, a reducer that folds them into
// state, and two surfaces (a live panel above the feed + a subtle line in the
// message stream). Every event is a normal encrypted message, so the list is
// end-to-end encrypted and syncs to every member for free; the server sees only
// ciphertext, never a to-do.
//
// Relative import (not "/static/apps.js") so the reducer is exercisable in Node
// tests while still resolving to /static/apps.js in the browser.
import { defineApp } from "../apps.js";

// Fold to-do events into { items: [{ id, text, done, by }] }. Append-only events
// (add / done / reopen / remove) make the fold order-independent enough for a
// shared list: last writer wins per item, which is fine for ticking things off.
export function reduce(state, e) {
  const items = state ? state.items.map((i) => ({ ...i })) : [];
  switch (e.type) {
    case "todo.add":
      if (e.id && e.text) items.push({ id: e.id, text: e.text, done: false, by: e.name || "" });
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
  types: ["todo.add", "todo.done", "todo.reopen", "todo.remove"],
  surface: "panel",
  commands,
  reduce,

  // This app's CSS travels with it — the framework injects it once. It reads the
  // theme's CSS variables (var(--accent) etc.) so it follows the chosen theme.
  styles: `
.todo-head {
  font-size: 12px; font-weight: 600; color: var(--muted);
  margin-bottom: 6px; letter-spacing: 0.02em;
}
.todo-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 2px; }
.todo-item { display: flex; align-items: center; gap: 8px; padding: 2px 0; }
.todo-check {
  flex: 0 0 auto; width: 18px; height: 18px; border-radius: 50%;
  border: 1.5px solid var(--border); background: transparent; color: var(--accent-ink);
  font-size: 12px; line-height: 1; display: flex; align-items: center; justify-content: center;
  cursor: var(--ui-cursor, pointer); padding: 0;
}
.todo-item.done .todo-check { background: var(--accent); border-color: var(--accent); color: var(--accent-ink); }
.todo-text { flex: 1 1 auto; min-width: 0; overflow-wrap: anywhere; }
.todo-item.done .todo-text { text-decoration: line-through; color: var(--muted); }
.todo-remove {
  flex: 0 0 auto; border: none; background: transparent; color: var(--muted);
  font-size: 18px; line-height: 1; cursor: var(--ui-cursor, pointer); padding: 0 2px;
  opacity: 0; transition: opacity 0.12s;
}
.todo-item:hover .todo-remove, .todo-remove:focus-visible { opacity: 1; }
@media (pointer: coarse) { .todo-remove { opacity: 1; } }
`,

  // Panel surface: the live list above the feed. Renders nothing when empty, so
  // the panel collapses until the first item is added.
  render(state, el, ctx) {
    const items = (state && state.items) || [];
    if (!items.length) return;
    const open = items.filter((i) => !i.done).length;

    const head = document.createElement("div");
    head.className = "todo-head";
    head.textContent = open ? `To-do · ${open} left` : "To-do · all done 🎉";
    el.appendChild(head);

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

  // Stream surface: a subtle line in the feed when an item is added, so the
  // to-do also leaves a trace in the conversation. Other events fold silently.
  renderEvent(e) {
    if (e.type !== "todo.add") return null;
    const line = document.createElement("div");
    line.className = "app-line";
    line.textContent = `${e.name || "Someone"} added “${e.text}” to the to-do`;
    return line;
  },
});
