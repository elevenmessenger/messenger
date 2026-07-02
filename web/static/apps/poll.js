// The /poll mini-app: quick polls in the current chat. A command emits a
// poll.create event, votes are poll.vote events, and a pure reducer folds them
// into per-poll tallies keyed by voter uid — so votes are one-per-user and
// changeable, and re-folding the same events never double-counts. Every event
// is a normal encrypted message: the server sees only ciphertext, never a
// question, an option, or who voted for what.
//
// Relative import (not "/static/apps.js") so the reducer is exercisable in Node
// tests while still resolving to /static/apps.js in the browser.
import { defineApp } from "../apps.js";

// Fold poll events into { polls: [{ id, q, options, votes }] }, newest first.
// votes maps voter uid -> option index, so a duplicate poll.create (re-fold),
// a vote for an unknown poll, or an out-of-range choice all fold to a no-op,
// and a user's later vote simply replaces their earlier one.
export function reduce(state, e) {
  const polls = state ? state.polls.map((p) => ({ ...p, votes: { ...p.votes } })) : [];
  switch (e.type) {
    case "poll.create": {
      const options = Array.isArray(e.options)
        ? e.options.filter((o) => typeof o === "string" && o.trim()).map((o) => o.trim())
        : [];
      if (!e.id || typeof e.q !== "string" || !e.q.trim() || options.length < 2) return { polls };
      if (polls.some((p) => p.id === e.id)) return { polls }; // dedupe re-folded creates
      polls.unshift({ id: e.id, q: e.q.trim(), options, votes: {} });
      return { polls };
    }
    case "poll.vote": {
      const poll = polls.find((p) => p.id === e.pollId);
      const choice = e.choice;
      if (poll && e.uid && Number.isInteger(choice) && choice >= 0 && choice < poll.options.length) {
        poll.votes[e.uid] = choice; // last writer wins per uid — a changed vote moves
      }
      return { polls };
    }
    default:
      return state || { polls };
  }
}

export const commands = {
  // /poll Question | Option A | Option B — no "|" means a Yes/No poll.
  "/poll": (args, ctx) => {
    const parts = args.split("|").map((s) => s.trim());
    const q = parts.shift() || "";
    const hadSeparators = args.includes("|");
    const options = hadSeparators ? parts.filter(Boolean) : ["Yes", "No"];
    if (!q || options.length < 2) return;
    ctx.emit({ type: "poll.create", id: ctx.id(), q, options });
  },
};

defineApp({
  name: "poll",
  title: "Poll",
  glyph: "📊",
  scope: "shared",
  types: ["poll.create", "poll.vote"],
  commands,
  reduce,

  // This app's CSS travels with it — the framework injects it once. It reads the
  // theme's CSS variables (var(--accent) etc.) so it follows the chosen theme.
  styles: `
.poll-card { display: flex; flex-direction: column; gap: 6px; }
.poll-card + .poll-card { margin-top: 10px; padding-top: 10px; border-top: 1px solid var(--border); }
.poll-q { font-size: 13px; font-weight: 600; color: var(--ink); overflow-wrap: anywhere; }
.poll-opts { display: flex; flex-direction: column; gap: 4px; }
.poll-opt {
  position: relative; overflow: hidden; display: flex; align-items: center; gap: 8px;
  width: 100%; padding: 5px 8px; border: 1px solid var(--border); border-radius: 8px;
  background: transparent; color: var(--ink); font: inherit; font-size: 13px;
  text-align: left; cursor: var(--ui-cursor, pointer);
}
.poll-opt.mine { border-color: var(--accent); }
.poll-fill {
  position: absolute; inset: 0 auto 0 0; background: var(--accent);
  opacity: 0.15; transition: width 0.2s; pointer-events: none;
}
.poll-opt.mine .poll-fill { opacity: 0.3; }
.poll-label { position: relative; flex: 1 1 auto; min-width: 0; overflow-wrap: anywhere; }
.poll-opt.mine .poll-label { font-weight: 600; }
.poll-tally { position: relative; flex: 0 0 auto; font-size: 11px; color: var(--muted); white-space: nowrap; }
.poll-total { font-size: 11px; color: var(--muted); }
`,

  // Panel surface: renders nothing when there are no polls, so the panel
  // collapses until someone runs /poll.
  render(state, el, ctx) {
    const polls = (state && state.polls) || [];
    if (!polls.length) return;

    for (const poll of polls) {
      const card = document.createElement("div");
      card.className = "poll-card";

      const q = document.createElement("div");
      q.className = "poll-q";
      q.textContent = `📊 ${poll.q}`; // textContent — never innerHTML for user content
      card.appendChild(q);

      const counts = poll.options.map(() => 0);
      for (const choice of Object.values(poll.votes)) counts[choice]++;
      const total = Object.keys(poll.votes).length;
      const mine = poll.votes[ctx.me];

      const opts = document.createElement("div");
      opts.className = "poll-opts";
      poll.options.forEach((label, i) => {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "poll-opt" + (mine === i ? " mine" : "");
        btn.onclick = () => ctx.emit({ type: "poll.vote", pollId: poll.id, choice: i });

        const pct = total ? Math.round((counts[i] / total) * 100) : 0;
        const fill = document.createElement("span");
        fill.className = "poll-fill";
        fill.style.width = `${pct}%`;

        const text = document.createElement("span");
        text.className = "poll-label";
        text.textContent = label;

        const tally = document.createElement("span");
        tally.className = "poll-tally";
        tally.textContent = `${counts[i]} · ${pct}%`;

        btn.append(fill, text, tally);
        opts.appendChild(btn);
      });
      card.appendChild(opts);

      const totalLine = document.createElement("div");
      totalLine.className = "poll-total";
      totalLine.textContent = total === 1 ? "1 vote" : `${total} votes`;
      card.appendChild(totalLine);

      el.appendChild(card);
    }
  },
});
