// A team-configured scripted bot. Its private transcript is encrypted in the
// member's app thread; changing the admin script affects first opens only.
import { defineApp, setupBridge } from "../apps.js";
import { donationPresentation, renderDonationAmount, renderDonationSettings } from "../donations-ui.js";

export const app = defineApp({
  name: "donations", title: "Donate", glyph: "💝", symbol: "heart", senderKind: "bot",
  blurb: "Support your team with a one-off contribution", places: ["you"],
  initialState: () => ({ intro: null }),
  events: {
    "donations.intro": (state, event) => state.intro || typeof event.script !== "string" || !event.script.trim() || event.script.length > 6000
      ? state : { ...state, intro: donationPresentation(event) },
  },
  commands: {
    "/donate": { desc: "Open your team’s donation app", args: "", run: (_args, ctx) => ctx.open() },
  },
  incremental: true,
  styles: `
.donations-root {max-width:640px;width:100%;margin:0 auto;display:flex;flex-direction:column;gap:16px}
.donations-message {background:var(--bubble-them);border-radius:16px;padding:14px 18px;white-space:pre-wrap;line-height:1.5}
.donations-root button,.donations-root input,.donations-root select,.donations-root textarea {font:inherit;padding:8px;border:1px solid var(--border);border-radius:8px;background:var(--panel);color:var(--ink)}
.donations-root button {cursor:pointer}
.donations-root label,.donations-settings label {display:block;margin:12px 0}
.donations-settings textarea {display:block;width:100%;box-sizing:border-box}
.donations-settings input:not([type=checkbox]) {max-width:100%}
.donations-root a {color:var(--accent)}
`,
  render(state, el, ctx) {
    // A new app thread has no folded state until its first event arrives.
    state = state || app.initialState();
    if (el.querySelector(".donations-root")) return;
    const root = document.createElement("div"); root.className = "donations-root"; el.append(root);
    const bridge = setupBridge();
    if (!bridge?.donations) { root.textContent = "Donations are unavailable on this client."; return; }
    const add = (tag, text) => { const e = document.createElement(tag); e.textContent = text; root.append(e); return e; };
    add("p", "Loading…");
    (async () => {
      const config = await bridge.donations();
      root.textContent = "";
      const admin = await bridge.isAdmin();
      if (!config.enabled || !config.available) {
        add("p", "This team isn’t accepting contributions right now.");
      } else {
        const intro = state.intro || donationPresentation(config);
        add("h2", config.name);
        add("strong", "Eleven");
        // One fixed transcript per member. The pure reducer accepts only the
        // first event, so reconnects and competing devices cannot replace it.
        const first = !state.intro;
        if (first) await ctx.emit({ type: "donations.intro", ...intro });
        for (const line of intro.script.split(/\n\s*\n/).filter(Boolean)) {
          if (first) await new Promise((resolve) => setTimeout(resolve, Math.min(1500, 350 + line.length * 4)));
          const bubble = add("div", line); bubble.className = "donations-message";
        }
        const chip = add("button", config.name); chip.type = "button";
        const payment = add("div", "");
        chip.onclick = () => renderDonationAmount(payment, config, bridge);
      }
      if (admin) {
        const details = add("details", "");
        const summary = document.createElement("summary"); summary.textContent = "Configure donations";
        const settings = document.createElement("div"); details.append(summary, settings);
        details.ontoggle = () => { if (details.open && !settings.childNodes.length) renderDonationSettings(settings, bridge, () => { root.remove(); app.render(ctx.getState() || state, el, ctx); }); };
      }
    })().catch((error) => { root.textContent = error.message || "Couldn’t load donations."; });
  },
});
