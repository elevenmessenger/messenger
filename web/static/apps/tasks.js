// The shared task-list mini-app: one checklist the WHOLE GROUP shares. Unlike the
// personal /todo (its own single-member thread), Tasks is a `shared` app — its
// events are ordinary encrypted messages on the CURRENT group thread, so every
// member folds the same log and converges on the same list. The server only ever
// sees ciphertext: it never learns a task, who added it, or that a list exists.
//
// Because the events live on the group thread, the list inherits the group's
// membership and keys for free — a member who leaves stops receiving new events
// (the server drops them from fan-out), exactly like the chat itself. There's no
// separate roster or key to keep in sync.
//
// Relative import (not "/static/apps.js") so the reducer is exercisable in Node
// tests while still resolving to /static/apps.js in the browser.
import { defineApp, addItem, updateItem, removeItem } from "../apps.js";

// A task is { id, text, done, by, byId, at }. `by`/`byId` are the adder's screen
// name + uid (injected by the transport as e.name/e.uid) — attribution matters on
// a shared list in a way it never did for a personal one. The collection helpers
// keep the fold idempotent (addItem dedupes by id) and snapshot-safe (every op
// returns a new array), so re-folding the window on reopen never duplicates and
// two members' devices converge. done carries who checked it off (doneBy) so the
// list can read "✓ by Ada" — a small but load-bearing bit of shared context.
export const app = defineApp({
  name: "tasks",
  title: "Tasks",
  glyph: "📋",
  scope: "shared",
  // Opt into a full thread-level Interface view (not just the panel above the
  // feed): a group chat hosting a task list gains a [Chat | Interface] toggle,
  // the conversation on one side and the list on the other. This is the shared
  // counterpart to a personal app implementing chatMessage — see apps.js
  // (appWantsInterface) and CLAUDE.md "Views".
  interfaceView: true,
  initialState: () => ({ items: [] }),
  events: {
    "tasks.add": (s, e) =>
      e.text ? { items: addItem(s.items, { id: e.id, text: e.text, done: false, by: e.name || "", byId: e.uid || "", at: e.ts || 0 }) } : s,
    "tasks.done": (s, e) => ({ items: updateItem(s.items, e.id, { done: true, doneBy: e.name || "", doneById: e.uid || "" }) }),
    "tasks.reopen": (s, e) => ({ items: updateItem(s.items, e.id, { done: false, doneBy: "", doneById: "" }) }),
    "tasks.remove": (s, e) => ({ items: removeItem(s.items, e.id) }),
  },
  commands: {
    "/tasks": {
      desc: "Add to the group task list",
      args: "<task>",
      run: (args, ctx) => {
        const text = args.trim();
        if (!text) {
          // No args: open the existing list, or explain how to start one.
          const items = (ctx.getState() && ctx.getState().items) || [];
          if (items.length) {
            const open = items.filter((i) => !i.done).length;
            return ctx.reply({
              text: open ? `The group task list has ${open} still to do.` : "The group task list is all done 🎉",
              actions: [{ label: "Open list", run: ctx.open }],
            });
          }
          return ctx.reply({ text: "Usage: /tasks <task> — e.g. /tasks book the venue. Everyone in this chat shares the list." });
        }
        ctx.emit({ type: "tasks.add", id: ctx.id(), text });
        ctx.reply({ text: `Added “${text}” to the group task list.`, actions: [{ label: "Open list", run: ctx.open }] });
      },
    },
  },

  // A new task reads as a live event worth surfacing in the chat list: preview the
  // text and light the unread dot (checking one off stays quiet — the list updates
  // anyway). Mirrors poll's presence hooks.
  preview: (e) => (e.type === "tasks.add" && e.text ? `📋 ${e.text}` : null),
  unread: (e) => e.type === "tasks.add",

  // This app's CSS travels with it — the framework injects it once. It reads the
  // theme's CSS variables (var(--accent) etc.) so it follows the chosen theme.
  styles: `
.tasks-pane { display: flex; flex-direction: column; gap: 12px; max-width: 620px; width: 100%; margin: 0 auto; }
.tasks-add { display: flex; gap: 8px; }
.tasks-input {
  flex: 1 1 auto; width: auto; padding: 10px 12px; border-radius: 12px;
  border: 1px solid var(--border); background: var(--panel); color: var(--ink);
}
.tasks-add-btn { flex: 0 0 auto; }
.tasks-count { font-size: 12px; font-weight: 600; color: var(--muted); letter-spacing: 0.02em; }
.tasks-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 2px; }
.tasks-item { display: flex; align-items: flex-start; gap: 10px; padding: 8px 2px; border-bottom: 1px solid var(--border); }
.tasks-item:last-child { border-bottom: none; }
.tasks-check {
  flex: 0 0 auto; width: 20px; height: 20px; margin-top: 1px; border-radius: 50%;
  border: 1.5px solid var(--border); background: transparent; color: var(--accent-ink);
  font-size: 13px; line-height: 1; display: flex; align-items: center; justify-content: center;
  cursor: var(--ui-cursor, pointer); padding: 0;
}
.tasks-item.done .tasks-check { background: var(--accent); border-color: var(--accent); color: var(--accent-ink); }
.tasks-body { flex: 1 1 auto; min-width: 0; display: flex; flex-direction: column; gap: 1px; }
.tasks-text { overflow-wrap: anywhere; }
.tasks-item.done .tasks-text { text-decoration: line-through; color: var(--muted); }
.tasks-meta { font-size: 11px; color: var(--muted); }
.tasks-remove {
  flex: 0 0 auto; border: none; background: transparent; color: var(--muted);
  font-size: 20px; line-height: 1; cursor: var(--ui-cursor, pointer); padding: 0 4px;
  opacity: 0; transition: opacity 0.12s;
}
.tasks-item:hover .tasks-remove, .tasks-remove:focus-visible { opacity: 1; }
@media (pointer: coarse) { .tasks-remove { opacity: 1; } }
`,

  // Full-surface render (Interface view). An add row on top, a count line, then the
  // shared checklist with author attribution. `me`/`meName` let it recognise your
  // own items; anyone in the group can check off or remove any task (it's a shared
  // list). The framework clears `el` and re-renders on every fold, so always build
  // from state — no diffing.
  render(state, el, ctx) {
    const items = (state && state.items) || [];

    const pane = document.createElement("div");
    pane.className = "tasks-pane";

    const form = document.createElement("form");
    form.className = "tasks-add";
    const input = document.createElement("input");
    input.className = "tasks-input";
    input.placeholder = "Add a task for the group…";
    input.maxLength = 200;
    const add = document.createElement("button");
    add.type = "submit";
    add.textContent = "Add";
    form.append(input, add);
    form.onsubmit = (ev) => {
      ev.preventDefault();
      const t = input.value.trim();
      if (t) {
        ctx.emit({ type: "tasks.add", id: ctx.id(), text: t });
        input.value = "";
      }
      input.focus();
    };
    pane.appendChild(form);

    const open = items.filter((i) => !i.done).length;
    const count = document.createElement("div");
    count.className = "tasks-count";
    count.textContent = items.length ? (open ? `${open} of ${items.length} left` : "all done 🎉") : "No tasks yet — add the first one above";
    pane.appendChild(count);

    const list = document.createElement("ul");
    list.className = "tasks-list";
    for (const item of items) {
      const li = document.createElement("li");
      li.className = "tasks-item" + (item.done ? " done" : "");

      const check = document.createElement("button");
      check.type = "button";
      check.className = "tasks-check";
      check.setAttribute("aria-label", item.done ? "Reopen" : "Mark done");
      check.textContent = item.done ? "✓" : "";
      check.onclick = () => ctx.emit({ type: item.done ? "tasks.reopen" : "tasks.done", id: item.id });

      const body = document.createElement("div");
      body.className = "tasks-body";
      const text = document.createElement("span");
      text.className = "tasks-text";
      text.textContent = item.text; // textContent — never innerHTML for user content
      body.appendChild(text);
      const meta = metaLine(item, ctx);
      if (meta) {
        const m = document.createElement("span");
        m.className = "tasks-meta";
        m.textContent = meta;
        body.appendChild(m);
      }

      const rm = document.createElement("button");
      rm.type = "button";
      rm.className = "tasks-remove";
      rm.setAttribute("aria-label", "Remove");
      rm.textContent = "×";
      rm.onclick = () => ctx.emit({ type: "tasks.remove", id: item.id });

      li.append(check, body, rm);
      list.appendChild(li);
    }
    pane.appendChild(list);
    el.appendChild(pane);
  },
});

// metaLine builds the small attribution under a task — "added by Ada", and once
// it's checked off, "done by Ben". "you" replaces your own name so the list reads
// naturally from each member's side. Pure so it's covered by the app tests.
export function metaLine(item, ctx) {
  const who = (name, id) => (id && ctx && id === ctx.me ? "you" : name || "");
  if (item.done && item.doneBy) return `done by ${who(item.doneBy, item.doneById)}`;
  const by = who(item.by, item.byId);
  return by ? `added by ${by}` : "";
}
