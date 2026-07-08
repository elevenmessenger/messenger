// Integrations — the `connect` app (prototype) — docs/connected-services.md.
//
// A small surface to link a third-party account so a bot can act for you. You
// authorize on the provider's own site (OAuth PKCE) — no key is pasted, no
// client secret exists, and the server only ever holds an opaque, client-
// encrypted blob. The privileged crypto lives in shell.js and is reached via
// ctx.host.connected (an app can't touch the session keypair, roster, or fetch).
//
// Command: `/connect` opens this surface. (Listing domains is not a generic
// verb owned here — it belongs to the service you connected: the DNSimple app
// owns a context-local `/list` that only works inside its own thread.)
import { defineApp, namespace } from "../apps.js";

// One declaration of the app's prefix, reused everywhere: N.cls("card") → the
// "connect-card" CSS class. Change "connect" here and every string below follows.
const N = namespace("connect");

const unavailable = (ctx) => ctx.reply({ text: "Connecting services isn't available here yet." });

export const app = defineApp({
  name: "connect",
  title: "Integrations",
  // A one-line blurb shown as the sidebar subtitle before the thread has any
  // activity (mirrored natively in ThreadStore.appDescriptions — keep in sync).
  blurb: "Connect third-party services",
  glyph: "🔌",
  scope: "personal",
  initialState: () => ({}),
  events: {},
  commands: {
    "/connect": {
      desc: "Connect a third-party service",
      args: "",
      run: (_args, ctx) => {
        if (!ctx.host || !ctx.host.connected) return unavailable(ctx);
        ctx.reply({ text: "Open Integrations to link an account — you'll authorize on the provider's site, no key to paste.", actions: [{ label: "Open Integrations", run: ctx.open }] });
      },
    },
  },

  render(_state, el, ctx) {
    el.textContent = "";
    const wrap = document.createElement("div");
    wrap.className = N.cls("app");

    const h = document.createElement("h2");
    h.className = N.cls("h");
    h.textContent = "Integrations";
    wrap.appendChild(h);

    const sub = document.createElement("p");
    sub.className = N.cls("sub");
    sub.textContent = "Link an account so a bot can act for you. You authorize on the provider's own site — no key is pasted, and the server never sees it.";
    wrap.appendChild(sub);

    const row = document.createElement("div");
    row.className = N.cls("row");
    const name = document.createElement("span");
    name.className = N.cls("name");
    name.textContent = "DNSimple";
    const status = document.createElement("span");
    status.className = N.cls("status");
    const btn = document.createElement("button");
    btn.className = N.cls("btn");
    btn.type = "button";
    row.append(name, status, btn);
    wrap.appendChild(row);

    const note = document.createElement("div");
    note.className = N.cls("note");
    wrap.appendChild(note);
    el.appendChild(wrap);

    const host = ctx.host && ctx.host.connected;
    if (host && host.prepare) host.prepare("dnsimple"); // warm OAuth config so Connect opens directly
    let busy = false;
    async function paint() {
      if (!host) {
        status.textContent = "unavailable here";
        btn.hidden = true;
        return;
      }
      // Mid-exchange (just came back from consent): show a loading state, not a
      // flash of "Not connected".
      if (host.pending && host.pending()) {
        status.textContent = "Connecting…";
        status.classList.remove("on");
        btn.textContent = "Connecting…";
        btn.disabled = true;
        return;
      }
      const services = await host.list();
      const on = services.includes("dnsimple");
      status.textContent = on ? "Connected" : "Not connected";
      status.classList.toggle("on", on);
      btn.textContent = busy ? "Connecting…" : on ? "Disconnect" : "Connect with DNSimple";
      btn.disabled = busy;
      btn.onclick = async () => {
        if (busy) return;
        if (on) {
          // Confirm first — disconnecting removes the stored token. Inline (no
          // floating dialog), per the house style: the prompt occupies layout.
          note.textContent = "";
          const confirm = document.createElement("div");
          confirm.className = N.cls("confirm");
          const q = document.createElement("span");
          q.textContent = "Disconnect DNSimple? Your saved token will be removed from this server.";
          const yes = document.createElement("button");
          yes.type = "button";
          yes.className = `${N.cls("btn")} ${N.cls("danger")}`;
          yes.textContent = "Disconnect";
          yes.onclick = () => host.disconnect("dnsimple"); // onChange repaints + notes on completion
          const cancel = document.createElement("button");
          cancel.type = "button";
          cancel.className = `${N.cls("btn")} ${N.cls("cancel")}`;
          cancel.textContent = "Cancel";
          cancel.onclick = () => (note.textContent = "");
          confirm.append(q, yes, cancel);
          note.appendChild(confirm);
          return;
        }
        note.textContent = "";
        busy = true;
        paint();
        const res = await host.startOAuth("dnsimple");
        busy = false;
        paint();
        if (!res.ok) note.textContent = res.error || "Couldn't start connecting.";
      };
    }
    paint();

    // shell.js fires this after a connect/disconnect completes (it carries a
    // human-readable note); repaint and surface the note inline (no toast).
    const onChange = (e) => {
      if (e.detail && typeof e.detail.text === "string") note.textContent = e.detail.text;
      busy = false;
      paint();
    };
    window.addEventListener("lchat:connected-changed", onChange);
    ctx.onCleanup(() => window.removeEventListener("lchat:connected-changed", onChange));
  },

  styles: `
    .connect-app { max-width: 560px; margin: 0 auto; padding: 24px 20px; }
    .connect-h { margin: 0 0 6px; font-size: 20px; }
    .connect-sub { margin: 0 0 20px; color: var(--muted, #667); font-size: 14px; line-height: 1.5; }
    .connect-row { display: flex; align-items: center; gap: 12px; padding: 14px 16px; border: 1px solid var(--line, #e3e3e8); border-radius: 12px; }
    .connect-name { font-weight: 600; }
    .connect-status { margin-left: auto; font-size: 13px; color: var(--muted, #889); }
    .connect-status.on { color: #1a8f4c; }
    .connect-btn { padding: 8px 14px; border-radius: 9px; border: 0; background: var(--accent, #2f6fed); color: #fff; font: inherit; font-weight: 600; cursor: pointer; }
    .connect-btn:disabled { opacity: .6; cursor: default; }
    .connect-note { margin-top: 12px; min-height: 18px; font-size: 13px; color: var(--muted, #667); }
    .connect-confirm { display: flex; flex-wrap: wrap; align-items: center; gap: 8px; }
    .connect-confirm span { flex: 1 1 200px; color: var(--ink, #222); }
    .connect-danger { background: #d64545; }
    .connect-cancel { background: transparent; color: var(--muted, #667); border: 1px solid var(--line, #e3e3e8); }
  `,
});
