// The DNSimple companion app (docs/connected-services.md § companion apps). Once
// you've linked DNSimple (the "Connected services" surface), this app "installs":
// it appears in New chat and opens as its own thread, where the Interface view
// lists your domains and the Chat view reads back as a conversation with it.
//
// There is NO extra sidecar and no new bot: the app fetches your domains through
// the host bridge (ctx.host.connected.requestData), which asks the instance's
// EXISTING bot to run the DNSimple call under a one-op, sealed grant and hand the
// result straight back. The browser can't call DNSimple itself (no CORS), and the
// server only ever relays ciphertext — the token never leaves your trust domain
// except sealed to the bot for that single call.
//
// It's a COMPANION app: implementing chatMessage(e) opts into the Chat | Interface
// split (see apps/README.md). Your domain list is folded state, so it persists
// across devices and survives reopen via the snapshot, just like any other app.
import { defineApp } from "../apps.js";

// A tiny helper so both the Chat projection and the reducer agree on wording.
const summary = (domains) =>
  domains.length ? `${domains.length} domain${domains.length === 1 ? "" : "s"}` : "no domains yet";

// Module-level UI flags (not folded state — they're transient to one render):
// `busy` drives the "Refreshing…" affordance, `autoLoading` guards the one-shot
// fetch we kick off when the app opens with an empty list.
let busy = false;
let autoLoading = false;

export const app = defineApp({
  name: "dnsimple",
  title: "DNSimple",
  glyph: "🌐",
  scope: "personal",
  // Only listed in New chat once DNSimple is linked (shell.js gates on this).
  requiresService: "dnsimple",
  initialState: () => ({ domains: [], fetchedAt: 0 }),

  // One event: a fetched domain list. The latest refresh wins (replace, not
  // append). Validate defensively — a malformed event folds to a no-op.
  events: {
    "dnsimple.domains": (s, e) =>
      Array.isArray(e.domains) ? { domains: e.domains.filter((d) => typeof d === "string"), fetchedAt: e.ts || s.fetchedAt } : s,
  },

  // Project each fetch into the Chat view as a reply from DNSimple. Read-only:
  // this app has no bot member to converse with (conversational AI is a
  // follow-up — see the doc), so Chat is a log of what the Interface pulled.
  chatMessage(e) {
    if (e.type !== "dnsimple.domains") return null;
    const domains = Array.isArray(e.domains) ? e.domains.filter((d) => typeof d === "string") : [];
    return { text: domains.length ? `Your domains (${domains.length}):\n${domains.map((d) => `• ${d}`).join("\n")}` : "That DNSimple account has no domains yet." };
  },

  chatIntro:
    "This is DNSimple, connected to your account. Open the Interface view to see your domains, or use the ↻ Refresh there to pull the latest. (Chatting with it — asking it to register or manage domains — comes with AI.)",

  commands: {
    // Context-local: `/list` only lists domains when you're TALKING TO DNSimple
    // (inside its own thread). Typed anywhere else it doesn't act at a distance —
    // it offers a chip to open DNSimple, so leaving your current chat is your tap.
    "/list": {
      desc: "List your DNSimple domains (inside DNSimple)",
      args: "",
      run: async (_args, ctx) => {
        const host = ctx.host && ctx.host.connected;
        if (!host || !host.requestData) return ctx.reply({ text: "DNSimple isn't available here yet — open it in a web browser." });
        if (!ctx.invokedHere)
          return ctx.reply({ text: "Open DNSimple and type /list there to see your domains.", actions: [{ label: "Open DNSimple", run: ctx.open }] });
        const res = await host.requestData("dnsimple", "list");
        // In-thread, a successful fetch shows itself (folded into the list + a Chat
        // bubble); only an error needs a spoken reply, and ctx.reply is suppressed
        // in-thread, so emit a domains event on success and surface errors via emit-less path.
        if (res && res.ok) ctx.emit({ type: "dnsimple.domains", domains: res.domains || [] });
        else ctx.reply({ text: `Couldn't reach DNSimple: ${(res && res.error) || "unknown error"}` });
      },
    },
  },

  styles: `
.dns-head { display: flex; align-items: baseline; gap: 12px; margin: 0 0 14px; }
.dns-title { margin: 0; font-size: 18px; }
.dns-sub { margin-left: auto; font-size: 12px; color: var(--muted); }
.dns-refresh { flex: 0 0 auto; padding: 6px 12px; border-radius: 9px; border: 1px solid var(--border); background: var(--panel); color: var(--ink); font: inherit; cursor: var(--ui-cursor, pointer); }
.dns-refresh:disabled { opacity: .6; cursor: default; }
.dns-list { list-style: none; margin: 0; padding: 0; display: flex; flex-direction: column; gap: 2px; }
.dns-item { display: flex; align-items: center; gap: 10px; padding: 9px 10px; margin: 0 -10px; border-radius: 8px; }
.dns-item:hover { background: var(--bubble-them); }
.dns-dot { flex: 0 0 auto; width: 7px; height: 7px; border-radius: 50%; background: var(--accent); }
.dns-name { flex: 1 1 auto; min-width: 0; overflow-wrap: anywhere; }
.dns-empty { color: var(--muted); padding: 8px 0; }
.dns-note { margin-top: 12px; min-height: 18px; font-size: 13px; color: var(--muted); }
`,

  render(state, el, ctx) {
    const host = ctx.host && ctx.host.connected;
    // appStateFor returns undefined for a thread with no folded state yet (a
    // freshly-opened app-thread), so normalise before touching any field — an
    // unguarded state.fetchedAt here is exactly what crashed the pane.
    state = state || { domains: [], fetchedAt: 0 };
    const domains = state.domains || [];

    const head = document.createElement("div");
    head.className = "dns-head";
    const title = document.createElement("h2");
    title.className = "dns-title";
    title.textContent = "Your domains";
    const sub = document.createElement("span");
    sub.className = "dns-sub";
    const refresh = document.createElement("button");
    refresh.type = "button";
    refresh.className = "dns-refresh";
    head.append(title, sub, refresh);
    el.appendChild(head);

    const listOrEmpty = document.createElement("div");
    el.appendChild(listOrEmpty);

    const note = document.createElement("div");
    note.className = "dns-note";
    el.appendChild(note);

    // No privileged bridge means we're in the native app (no session key to seal
    // a grant with) or on a stale page that predates requestData — connected
    // services are web-only for now. Say so loudly, not with a muted note.
    if (!host || !host.requestData) {
      sub.textContent = "";
      refresh.hidden = true;
      listOrEmpty.className = "dns-empty";
      listOrEmpty.textContent = "DNSimple needs the web app for now — open this chat in a web browser (connecting isn't supported in the app yet).";
      return;
    }

    const drawList = () => {
      listOrEmpty.textContent = "";
      if (!domains.length) {
        listOrEmpty.className = "dns-empty";
        listOrEmpty.textContent = state.fetchedAt ? "No domains in this account yet." : "No domains loaded yet — hit Refresh.";
        return;
      }
      listOrEmpty.className = "";
      const ul = document.createElement("ul");
      ul.className = "dns-list";
      for (const d of domains) {
        const li = document.createElement("li");
        li.className = "dns-item";
        const dot = document.createElement("span");
        dot.className = "dns-dot";
        const name = document.createElement("span");
        name.className = "dns-name";
        name.textContent = d; // textContent — never innerHTML for account data
        li.append(dot, name);
        ul.appendChild(li);
      }
      listOrEmpty.appendChild(ul);
    };

    // Transient bits (busy label, count line) live outside folded state, so paint
    // them directly rather than waiting for a re-render.
    const paint = () => {
      refresh.textContent = busy ? "Refreshing…" : "↻ Refresh";
      refresh.disabled = busy;
      sub.textContent = busy ? "loading…" : domains.length ? summary(domains) : "";
    };

    const refreshNow = async () => {
      if (busy) return;
      busy = true;
      note.textContent = "";
      paint();
      let res;
      try {
        res = await host.requestData("dnsimple", "list");
      } finally {
        busy = false;
        autoLoading = false;
      }
      if (res && res.ok) {
        // Emit the list as an event: it folds into state (so the Interface and
        // Chat both update and it syncs across your devices) and triggers a
        // re-render from the framework with the fresh domains.
        ctx.emit({ type: "dnsimple.domains", domains: res.domains || [] });
      } else {
        // Loud, in the main area — a failed load must never look like "no domains".
        const msg = (res && res.error) || "Couldn't reach DNSimple just now.";
        listOrEmpty.className = "dns-empty";
        listOrEmpty.textContent = domains.length ? "" : `Couldn't load your domains: ${msg}`;
        note.textContent = domains.length ? `Couldn't refresh: ${msg}` : "";
        paint();
      }
    };
    refresh.onclick = refreshNow;

    drawList();
    paint();

    // Opened with nothing loaded yet → pull the list once, automatically.
    if (!state.fetchedAt && !busy && !autoLoading) {
      autoLoading = true;
      refreshNow();
    }
  },
});
