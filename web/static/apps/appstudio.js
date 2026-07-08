// App Studio — the member-facing manager for member apps (docs/member-apps.md).
//
// Two ways an app reaches this instance: ask a bot to build one, or write the
// code yourself and deploy it here. This surface lists the apps you've made,
// and lets you paste a single-file app module, Check it (evaluated in the
// sandbox to read back its manifest), and Deploy it — the SAME encryption +
// opaque-origin sandbox every member app runs in, so your code never touches
// keys, the page DOM, or the network.
//
// It's a TRUSTED compiled-in app (it holds the token + instance key to
// encrypt/deploy), so the privileged work lives in ../sandbox.js; App Studio
// is just the UI over it. The authoring rules are at GET /api/member-app-guide.
import { defineApp } from "../apps.js";
import {
  listDeployedApps,
  deployMemberApp,
  retireMemberApp,
  extractManifest,
  openMemberApp,
} from "../sandbox.js";

const STARTER = `import { defineApp } from "../apps.js";

export const app = defineApp({
  name: "hello",            // unique lowercase id — rename for your app
  title: "Hello",           // shown in the Apps list
  glyph: "👋",              // one emoji

  initialState: () => ({ count: 0 }),

  events: {
    "hello.tap": (s) => ({ count: s.count + 1 }),
  },

  render(state, el, ctx) {
    const btn = document.createElement("button");
    btn.textContent = "Say hello";
    btn.onclick = () => ctx.emit({ type: "hello.tap" });
    el.appendChild(btn);
    if (state.count > 0) {
      const p = document.createElement("p");
      p.textContent = "hello 👋 (×" + state.count + ")";
      el.appendChild(p);
    }
  },
});
`;

// Module-level editor state: the framework clears our pane on each render, so
// keep the draft + edit target here so a re-render (after deploy/remove) is
// seamless. `editing` is the id of the app being updated, or "" for a new one.
let draft = "";
let editing = "";
let editingName = "";
let busy = false;

function el(tag, cls, text) {
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text != null) n.textContent = text;
  return n;
}

export const app = defineApp({
  name: "appstudio",
  title: "App Studio",
  blurb: "Make and manage your own apps",
  glyph: "🧩",
  scope: "personal",
  initialState: () => ({}),
  events: {},
  snapshot: false, // a live view of the server, not an event-sourced app

  styles: `
.studio { padding: 16px; max-width: 720px; margin: 0 auto; display: flex; flex-direction: column; gap: 20px; }
.studio h2 { margin: 0; font-size: 18px; }
.studio h3 { margin: 0 0 8px; font-size: 13px; text-transform: uppercase; letter-spacing: .04em; color: var(--muted); }
.studio .sub { margin: 4px 0 0; color: var(--muted); font-size: 13px; line-height: 1.5; }
.studio .row { display: flex; align-items: center; gap: 10px; padding: 10px 0; border-bottom: 1px solid var(--border); }
.studio .row .g { font-size: 20px; width: 28px; text-align: center; }
.studio .row .meta { flex: 1 1 auto; min-width: 0; }
.studio .row .meta .t { font-weight: 600; overflow-wrap: anywhere; }
.studio .row .meta .by { color: var(--muted); font-size: 12px; }
.studio .row button { cursor: var(--ui-cursor, pointer); background: none; border: 1px solid var(--border); border-radius: var(--radius); padding: 5px 10px; color: var(--ink); font-size: 13px; }
.studio .row button.danger { color: var(--danger); border-color: var(--danger); }
.studio .empty { color: var(--muted); font-size: 13px; padding: 8px 0; }
/* Shared input surface (background/border/radius/colour) comes from .eleven-input
   in style.css; this adds the code-editor specifics + vertical breathing room. */
.studio textarea { width: 100%; box-sizing: border-box; min-height: 220px; margin: 12px 0; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12.5px; line-height: 1.5; padding: 10px; resize: vertical; }
.studio .bar { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.studio .bar button { cursor: var(--ui-cursor, pointer); border-radius: var(--radius); padding: 7px 14px; font-size: 13px; border: 1px solid var(--border); background: var(--panel); color: var(--ink); }
.studio .bar button.primary { background: var(--accent); color: var(--accent-ink); border-color: var(--accent); }
.studio .bar button[disabled] { opacity: .5; cursor: default; }
.studio .note { font-size: 13px; line-height: 1.5; padding: 8px 10px; border-radius: var(--radius); background: var(--bubble-them); }
.studio .note.err { color: var(--danger); }
.studio .note.ok { color: var(--accent); }
.studio .spacer { flex: 1 1 auto; }
`,

  render(_state, root, ctx) {
    root.textContent = "";
    const wrap = el("div", "studio");
    root.appendChild(wrap);

    wrap.appendChild(el("h2", null, "App Studio 🧩"));
    wrap.appendChild(
      el("p", "sub", "Make your own apps: paste a single-file app module below, Check it, and Deploy. It runs sandboxed like any app — it can't reach your messages, keys, or the network. Prefer to just describe one? Ask a bot to build it for you."),
    );

    // ---- Your apps ----------------------------------------------------------
    const listSection = el("div");
    listSection.appendChild(el("h3", null, "Apps on this space"));
    const listBody = el("div");
    listSection.appendChild(listBody);
    wrap.appendChild(listSection);
    listBody.appendChild(el("div", "empty", "Loading…"));

    const refreshList = async () => {
      const res = await listDeployedApps();
      listBody.textContent = "";
      if (res.error) {
        listBody.appendChild(el("div", "note err", res.error));
        return;
      }
      if (!res.apps.length) {
        listBody.appendChild(el("div", "empty", "No apps yet — deploy one below, or ask a bot to build you one."));
        return;
      }
      for (const a of res.apps) {
        const m = a.manifest || {};
        const row = el("div", "row");
        row.appendChild(el("span", "g", m.glyph || "▦"));
        const meta = el("div", "meta");
        meta.appendChild(el("div", "t", m.title || m.name || a.id));
        meta.appendChild(el("div", "by", a.mine ? "by you" + (m.chat ? " · chat view" : "") + ((m.commands || []).length ? " · " + m.commands.map((c) => c.name).join(" ") : "") : "by " + (m.by || "another member")));
        row.appendChild(meta);
        if (m.name) {
          const open = el("button", null, "Open");
          open.onclick = () => openMemberApp(m.name);
          row.appendChild(open);
        }
        if (a.mine && a.source) {
          const edit = el("button", null, "Edit code");
          edit.onclick = () => {
            draft = a.source;
            editing = a.id;
            editingName = m.name || "";
            rerender();
          };
          row.appendChild(edit);
          const del = el("button", "danger", "Remove");
          del.onclick = async () => {
            if (!confirm(`Remove “${m.title || m.name}”? This deletes the app for everyone.`)) return;
            del.disabled = true;
            const r = await retireMemberApp(a.id);
            if (r.error) {
              del.disabled = false;
              const e = el("div", "note err", r.error);
              row.after(e);
              return;
            }
            refreshList();
          };
          row.appendChild(del);
        }
        listBody.appendChild(row);
      }
    };

    // ---- Add / edit an app --------------------------------------------------
    const editor = el("div");
    editor.appendChild(el("h3", null, editing ? `Edit “${editingName}”` : "Write a new app"));
    const guide = el("p", "sub");
    guide.appendChild(document.createTextNode("One self-contained ES module — see the "));
    const link = el("a", null, "authoring guide");
    link.href = "/api/member-app-guide";
    link.target = "_blank";
    link.rel = "noreferrer";
    guide.appendChild(link);
    guide.appendChild(document.createTextNode("."));
    editor.appendChild(guide);

    const ta = el("textarea", "eleven-input");
    ta.spellcheck = false;
    ta.value = draft || (editing ? "" : STARTER);
    ta.placeholder = "Paste your app's JavaScript here…";
    ta.oninput = () => { draft = ta.value; };
    editor.appendChild(ta);

    const note = el("div", "note");
    note.style.display = "none";
    const showNote = (text, kind) => {
      note.className = "note" + (kind ? " " + kind : "");
      note.textContent = text;
      note.style.display = "";
    };

    const bar = el("div", "bar");
    const checkBtn = el("button", null, "Check");
    const deployBtn = el("button", "primary", editing ? "Update" : "Deploy");
    bar.appendChild(checkBtn);
    bar.appendChild(deployBtn);
    if (editing) {
      const cancel = el("button", null, "New app instead");
      cancel.onclick = () => { draft = ""; editing = ""; editingName = ""; rerender(); };
      bar.appendChild(cancel);
    }
    editor.appendChild(bar);
    editor.appendChild(note);
    wrap.appendChild(editor);

    const setBusy = (on) => {
      busy = on;
      checkBtn.disabled = on;
      deployBtn.disabled = on;
    };

    checkBtn.onclick = async () => {
      if (busy) return;
      setBusy(true);
      showNote("Checking…");
      const res = await extractManifest(ta.value);
      setBusy(false);
      if (res.error) {
        showNote(res.error, "err");
        return;
      }
      const m = res.manifest;
      const bits = [`${m.glyph || "▦"} ${m.title || m.name} (${m.name})`, `${(m.types || []).length} event type(s)`];
      if ((m.commands || []).length) bits.push("commands: " + m.commands.map((c) => c.name).join(" "));
      if (m.chat) bits.push("companion chat view");
      showNote("Looks good — " + bits.join(" · "), "ok");
    };

    deployBtn.onclick = async () => {
      if (busy) return;
      setBusy(true);
      showNote(editing ? "Updating…" : "Deploying…");
      const res = await deployMemberApp(ta.value, editing ? { id: editing } : {});
      if (res.error) {
        setBusy(false);
        showNote(res.error, "err");
        return;
      }
      if (res.updated) {
        showNote("Updated ✓ — reloading to apply the new code…", "ok");
        // The apps_changed broadcast reloads to pick up the new code.
        return;
      }
      setBusy(false);
      draft = "";
      editing = "";
      editingName = "";
      showNote("Deployed ✓ — it's in your Apps list now.", "ok");
      refreshList();
    };

    // Re-render the whole surface (after edit/deploy/remove state changes).
    function rerender() {
      app.render(_state, root, ctx);
    }

    refreshList();
  },
});
