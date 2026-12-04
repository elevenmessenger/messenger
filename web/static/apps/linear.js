// The Linear companion app (docs/connected-services.md § companion apps,
// docs/integrations.md). Once you've linked Linear in Integrations (OAuth or
// a personal API key), this app "installs": it appears in New chat and opens
// as its own thread — your teams, with a drill-in to any team's active issues
// and a form to create one.
//
// Same trust shape as the GitHub app: NO Linear sidecar and no new bot — every
// fetch goes through the host bridge (ctx.host.connected.requestOp), which
// seals your credential to the instance's EXISTING bot for one op —
// read-scoped for lists, write-scoped only when you submit the new-issue form.
// What comes back is bounded by the linear manifest's `pick` projection
// (integrations/registry/), so only the reviewed fields ever ride into the
// thread. The server relays ciphertext throughout.
//
// It's a TAKEOVER app (no chatMessage): the tables ARE the thread, so team
// and issue data never echoes into chat bubbles, previews, or notifications.
//
// 🤖 The surface (render + styles) lives in linearui.js, fetched the first
// time the app opens (lazyRender in appmount.js), so it stays off the boot path.
import { defineApp, lazyRender } from "../apps.js";

// Results arrive as pick-projected rows with flattened dot-path keys
// ("state.name") — normalise to plain fields once, at fold time, and tolerate
// anything malformed by dropping it.
export const normalizeTeams = (list) =>
  (Array.isArray(list) ? list : [])
    .filter((t) => t && typeof t.key === "string" && t.key && typeof t.id === "string" && t.id)
    .map((t) => ({
      id: t.id, // the UUID issue.create needs
      key: t.key, // the short code issues.list filters by ("ENG")
      name: typeof t.name === "string" ? t.name : t.key,
    }));

const normalizeIssues = (list) =>
  (Array.isArray(list) ? list : [])
    .filter((i) => i && typeof i.identifier === "string" && i.identifier && typeof i.title === "string")
    .map((i) => ({
      identifier: i.identifier,
      title: i.title,
      url: typeof i.url === "string" ? i.url : "",
      state: typeof i["state.name"] === "string" ? i["state.name"] : "",
      assignee: typeof i["assignee.displayName"] === "string" ? i["assignee.displayName"] : "",
      priority: typeof i.priorityLabel === "string" ? i.priorityLabel : "",
      updated_at: typeof i.updatedAt === "string" ? i.updatedAt : "",
    }));

// Bound the folded issues map: keep the most recently fetched handful of
// teams so the snapshot never balloons (the team list itself is one array).
const MAX_ISSUE_TEAMS = 6;
function trimIssues(issues) {
  const keys = Object.keys(issues);
  if (keys.length <= MAX_ISSUE_TEAMS) return issues;
  keys.sort((a, b) => (issues[b].fetchedAt || 0) - (issues[a].fetchedAt || 0));
  const out = {};
  for (const k of keys.slice(0, MAX_ISSUE_TEAMS)) out[k] = issues[k];
  return out;
}

export const app = defineApp({
  name: "linear",
  title: "Linear",
  glyph: "📐",
  mark: "linear", // native chrome: the vendored template asset iOS/Mac render (docs/icons.md)
  places: ["you"],
  // Only listed in New chat once Linear is linked (shell.js gates on this).
  requiresService: "linear",
  initialState: () => ({ teams: [], fetchedAt: 0, issues: {} }),

  // Two events: the fetched team list (latest refresh replaces), and one
  // team's fetched active issues (keyed by team key, trimmed to a handful).
  events: {
    "linear.teams": (s, e) =>
      Array.isArray(e.teams) ? { ...s, teams: normalizeTeams(e.teams), fetchedAt: e.ts || s.fetchedAt } : s,
    "linear.issues": (s, e) =>
      typeof e.team === "string" && Array.isArray(e.issues)
        ? { ...s, issues: trimIssues({ ...s.issues, [e.team]: { items: normalizeIssues(e.issues), fetchedAt: e.ts || Date.now() } }) }
        : s,
  },

  render: lazyRender("linear", () => import("../linearui.js")),
});
