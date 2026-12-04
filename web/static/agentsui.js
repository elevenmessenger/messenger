// 🤖 The agents app's surface (render + styles), split out of apps/agents.js so
// the chat page doesn't fetch it at boot; apps/agents.js loads it through
// lazyRender (appmount.js) the first time the app opens.
import { N } from "./apps/agents.js";

function buildCard(sess, ctx) {
  const card = document.createElement("div");
  card.className = N.cls("card") + (sess.state === "ended" ? " ended" : "");

  const head = document.createElement("div");
  head.className = N.cls("head");
  const name = document.createElement("span");
  name.className = N.cls("name");
  name.textContent = sess.name || sess.id;
  head.appendChild(name);
  const flavor = document.createElement("span");
  flavor.className = N.cls("flavor");
  flavor.textContent = sess.flavor === "plain" ? "🖥 full workstation" : `📁 ${sess.root || "project"}`;
  head.appendChild(flavor);
  const stateEl = document.createElement("span");
  stateEl.className = N.cls("state") + (sess.state === "waiting" ? " waiting" : "");
  stateEl.textContent =
    sess.state === "ended"
      ? sess.reason || "ended"
      : sess.state === "waiting"
        ? "waiting for approval"
        : `${sess.state} · turn ${sess.turns.toLocaleString()}`;
  head.appendChild(stateEl);
  card.appendChild(head);

  if (sess.activity) {
    const act = document.createElement("div");
    act.className = N.cls("activity");
    act.textContent = `⚙ ${sess.activity}`;
    card.appendChild(act);
  }
  if (sess.state !== "ended") {
    // The ephemeral hook writes the live tool/stream tail into this line.
    const live = document.createElement("div");
    live.className = N.cls("live");
    live.dataset.sid = sess.id;
    card.appendChild(live);
  }
  if (sess.result) {
    const res = document.createElement("div");
    res.className = N.cls("result");
    res.textContent = `✅ ${sess.result}`;
    card.appendChild(res);
  }

  for (const a of sess.approvals || []) {
    if (a.state !== "pending") continue;
    const row = document.createElement("div");
    row.className = N.cls("approval");
    const label = document.createElement("span");
    label.textContent = `wants to run ${a.tool || "a tool"}${a.digest ? ` — ${a.digest}` : ""}`;
    row.appendChild(label);
    for (const decision of ["allowed", "denied"]) {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = N.cls("approve-btn") + (decision === "allowed" ? " allow" : "");
      btn.textContent = decision === "allowed" ? "Allow" : "Deny";
      btn.setAttribute("aria-label", `${decision === "allowed" ? "Allow" : "Deny"} ${a.tool || "the tool"} on ${sess.name || sess.id}`);
      btn.onclick = () =>
        ctx.emit({ type: N.ev("approval"), id: sess.id, rid: a.rid, tool: a.tool, session: sess.name, state: decision });
      row.appendChild(btn);
    }
    card.appendChild(row);
  }

  if (sess.state !== "ended") {
    // Closing is a member act, per the accepted design: the bridge sees the
    // event, ends the Claude session, and removes a scoped session's worktree
    // (committed branches survive). Two-step inline confirm, like the
    // whiteboard's Clear — confirm() is dead in embedded webviews.
    const end = document.createElement("button");
    end.type = "button";
    end.className = N.cls("end-btn");
    end.textContent = "Close session";
    end.onclick = () => {
      if (!end.dataset.armed) {
        end.dataset.armed = "1";
        end.textContent = "Close for everyone? (removes its worktree)";
        setTimeout(() => {
          delete end.dataset.armed;
          if (end.isConnected) end.textContent = "Close session";
        }, 4000);
        return;
      }
      ctx.emit({ type: N.ev("end"), id: sess.id, session: sess.name, reason: "closed" });
    };
    card.appendChild(end);
  }

  const meta = document.createElement("div");
  meta.className = N.cls("meta");
  const bits = [];
  if (sess.by) bits.push(`for ${sess.by}`);
  if (sess.prompts) bits.push(`${sess.prompts.toLocaleString()} ${sess.prompts === 1 ? "prompt" : "prompts"}`);
  if (bits.length) {
    meta.textContent = bits.join(" · ");
    card.appendChild(meta);
  }

  return card;
}

export const styles = `
.session-board { display: flex; flex-direction: column; gap: 10px; padding: 4px 0; }
.session-empty { color: var(--muted); font-size: 13px; padding: 18px 6px; text-align: center; }
.session-card {
  border: 1px solid var(--border); border-radius: 12px; background: var(--panel);
  padding: 10px 12px; display: flex; flex-direction: column; gap: 6px;
}
.session-card.ended { opacity: 0.6; }
.session-head { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
.session-name { font-weight: 600; font-size: 14px; color: var(--ink); }
.session-flavor {
  font-size: 11px; color: var(--muted); border: 1px solid var(--border);
  border-radius: 6px; padding: 1px 6px; white-space: nowrap;
}
.session-state { font-size: 12px; color: var(--muted); margin-left: auto; white-space: nowrap; }
.session-state.waiting { color: var(--accent); }
.session-activity, .session-live { font-size: 12px; color: var(--muted); overflow-wrap: anywhere; }
.session-result { font-size: 12px; color: var(--ink); overflow-wrap: anywhere; }
.session-meta { font-size: 11px; color: var(--muted); }
.session-approval { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; font-size: 12px; color: var(--ink); }
.session-approve-btn {
  border: 1px solid var(--border); background: transparent; color: var(--ink);
  border-radius: 8px; font: inherit; font-size: 12px; padding: 3px 10px;
  cursor: var(--ui-cursor, pointer); min-height: 24px;
}
.session-approve-btn.allow { border-color: var(--accent); }
.session-end-btn {
  border: none; background: transparent; padding: 0; font: inherit; font-size: 12px;
  color: var(--link); cursor: var(--ui-cursor, pointer); text-decoration: underline;
  text-underline-offset: 2px; align-self: flex-start;
}
`;

// The fleet board: one card per session, rebuilt from state every fold
// (small surface — the default wipe-rebuild is right). Ended sessions sink
// to the bottom, dimmed, so lifecycle stays honest without hiding history.
export function render(state, el, ctx) {
  const board = document.createElement("div");
  board.className = N.cls("board");
  const sessions = (state && state.sessions) || [];
  if (!sessions.length) {
    const empty = document.createElement("div");
    empty.className = N.cls("empty");
    empty.textContent = "No sessions yet — a workstation bridge posts its Claude Code sessions here.";
    board.appendChild(empty);
    el.appendChild(board);
    return;
  }
  const order = [...sessions].sort((a, b) => (a.state === "ended") - (b.state === "ended") || a.ts - b.ts);
  for (const sess of order) board.appendChild(buildCard(sess, ctx));
  el.appendChild(board);
}
