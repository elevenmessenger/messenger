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
