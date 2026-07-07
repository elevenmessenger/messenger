// 🤖 The drafting table — the mini-app frame where a bot-under-design takes
// shape while you talk to Eleven. Each time the builder proposes (or revises)
// a draft, it dry-runs the bot's task and posts a builder.draft event; this
// panel renders the design AND that real sample output above the
// conversation, so what you approve is something you've already seen work.
// builder.done (posted after creation) folds the table away.
//
// Shared scope: the panel rides whatever chat the design conversation is in
// (Eleven's DM) and collapses to nothing when there's no draft — the standard
// shared-app contract.
import { defineApp } from "../apps.js";
import { renderCard, CARD_CSS } from "../cards.js";

export const app = defineApp({
  name: "builder",
  title: "Bot designer",
  glyph: "🛠",
  scope: "shared",

  initialState: () => ({ draft: null }),

  events: {
    // Latest draft wins — iteration replaces the table's contents. Everything
    // here came from another member (a bot), so validate defensively.
    "builder.draft": (s, e) => {
      if (typeof e.bot !== "string" || !e.bot || !e.spec || typeof e.spec !== "object") return s;
      return {
        draft: {
          bot: e.bot.slice(0, 60),
          glyph: typeof e.glyph === "string" ? e.glyph.slice(0, 8) : "",
          summary: typeof e.summary === "string" ? e.summary.slice(0, 400) : "",
          spec: e.spec,
          sample: e.sample && typeof e.sample === "object" ? e.sample : null,
          sampleError: typeof e.sample_error === "string" ? e.sample_error.slice(0, 400) : "",
          ts: e.ts || 0,
        },
      };
    },
    "builder.done": () => ({ draft: null }),
  },

  styles: `
.builder-panel {
  margin: 10px 14px 0; padding: 12px 14px;
  background: var(--panel); border: 1px solid var(--border);
  border-radius: var(--radius); display: flex; flex-direction: column; gap: 8px;
}
.builder-eyebrow {
  font-size: 0.7em; font-weight: 600; letter-spacing: 0.08em;
  text-transform: uppercase; color: var(--muted);
}
.builder-name { font-weight: 700; font-size: 1.1em; }
.builder-summary { color: var(--muted); font-size: 0.9em; overflow-wrap: anywhere; }
.builder-facts { display: flex; flex-wrap: wrap; gap: 6px; }
.builder-fact {
  font-size: 0.78em; padding: 3px 9px; border-radius: 999px;
  border: 1px solid var(--border); background: var(--bubble-them); color: var(--ink);
  overflow-wrap: anywhere; max-width: 100%;
}
.builder-demo-label { font-size: 0.78em; color: var(--muted); margin-top: 2px; }
.builder-demo-text {
  padding: 10px 12px; border-radius: var(--radius);
  background: var(--bubble-them); color: var(--ink);
  white-space: pre-wrap; overflow-wrap: anywhere; font-size: 0.92em;
  max-height: 40vh; overflow-y: auto;
}
.builder-error { color: var(--warn); font-size: 0.88em; overflow-wrap: anywhere; }
` + CARD_CSS,

  render(state, el) {
    const d = state && state.draft;
    if (!d) return; // no draft on the table — the panel collapses

    const panel = document.createElement("div");
    panel.className = "builder-panel";

    const eyebrow = document.createElement("div");
    eyebrow.className = "builder-eyebrow";
    eyebrow.textContent = "Designing together";
    panel.appendChild(eyebrow);

    const name = document.createElement("div");
    name.className = "builder-name";
    name.textContent = `${d.glyph ? d.glyph + " " : ""}${d.bot}`;
    panel.appendChild(name);

    if (d.summary) {
      const sub = document.createElement("div");
      sub.className = "builder-summary";
      sub.textContent = d.summary;
      panel.appendChild(sub);
    }

    // The charter as facts a person can check at a glance.
    const facts = document.createElement("div");
    facts.className = "builder-facts";
    const fact = (text) => {
      const f = document.createElement("span");
      f.className = "builder-fact";
      f.textContent = text;
      facts.appendChild(f);
    };
    const spec = d.spec || {};
    if (spec.at) fact(`daily at ${spec.at}${spec.tz ? " · " + spec.tz : ""}`);
    if (spec.every) fact(`every ${spec.every}`);
    for (const src of Array.isArray(spec.sources) ? spec.sources.slice(0, 8) : []) {
      if (typeof src === "string") fact(`reads ${src.replace(/^https?:\/\//, "")}`);
    }
    for (const u of Array.isArray(spec.uses) ? spec.uses.slice(0, 8) : []) {
      if (typeof u === "string") fact(`uses ${u}`);
    }
    if (facts.childNodes.length) panel.appendChild(facts);

    if (d.sampleError) {
      const err = document.createElement("div");
      err.className = "builder-error";
      err.textContent = `Test run failed: ${d.sampleError}`;
      panel.appendChild(err);
    } else if (d.sample) {
      const label = document.createElement("div");
      label.className = "builder-demo-label";
      label.textContent = `A real test run — what ${d.bot} will send you:`;
      panel.appendChild(label);
      const cardEl = d.sample.card ? renderCard(d.sample.card) : null;
      if (cardEl) {
        panel.appendChild(cardEl);
      } else if (typeof d.sample.text === "string" && d.sample.text) {
        const demo = document.createElement("div");
        demo.className = "builder-demo-text";
        demo.textContent = d.sample.text;
        panel.appendChild(demo);
      }
    }

    el.appendChild(panel);
  },
});
