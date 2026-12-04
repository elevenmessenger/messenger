// The GitHub companion app (docs/connected-services.md § companion apps,
// docs/integrations.md). Once you've linked GitHub in Integrations (a
// fine-grained PAT), this app "installs": it appears in New chat and opens as
// its own thread — your repositories, with a drill-in to any repo's open
// issues and a form to open one.
//
// There is NO GitHub sidecar and no new bot: every fetch goes through the host
// bridge (ctx.host.connected.requestOp), which seals your token to the
// instance's EXISTING bot for one op — read-scoped for lists, write-scoped
// only when you submit the new-issue form — and the bot answers with a
// non-rendering connect.result. What comes back is bounded by the github
// manifest's `pick` projection (integrations/registry/), so only the reviewed
// fields ever ride into the thread. The server relays ciphertext throughout.
//
// It's a TAKEOVER app (no chatMessage): the tables ARE the thread, so repo
// and issue data never echoes into chat bubbles, previews, or notifications.
//
// 🤖 The surface (render + styles) lives in githubui.js, fetched the first
// time the app opens (lazyRender in appmount.js), so it stays off the boot path.
import { defineApp, lazyRender } from "../apps.js";
import { LOGO_GITHUB } from "../logos.js";

// Results arrive as pick-projected rows with flattened dot-path keys
// ("user.login") — normalise to plain fields once, at fold time, and tolerate
// anything malformed by dropping it.
export const normalizeRepos = (list) =>
  (Array.isArray(list) ? list : [])
    .filter((r) => r && typeof r.full_name === "string")
    .map((r) => ({
      full_name: r.full_name,
      description: typeof r.description === "string" ? r.description : "",
      private: !!r.private,
      archived: !!r.archived,
      fork: !!r.fork,
      html_url: typeof r.html_url === "string" ? r.html_url : "",
      open_issues: typeof r.open_issues_count === "number" ? r.open_issues_count : null,
      stars: typeof r.stargazers_count === "number" ? r.stargazers_count : null,
      pushed_at: typeof r.pushed_at === "string" ? r.pushed_at : "",
    }));

const normalizeIssues = (list) =>
  (Array.isArray(list) ? list : [])
    .filter((i) => i && typeof i.number === "number" && typeof i.title === "string")
    .map((i) => ({
      number: i.number,
      title: i.title,
      html_url: typeof i.html_url === "string" ? i.html_url : "",
      by: typeof i["user.login"] === "string" ? i["user.login"] : "",
      comments: typeof i.comments === "number" ? i.comments : 0,
      updated_at: typeof i.updated_at === "string" ? i.updated_at : "",
      is_pr: !!i["pull_request.url"],
      draft: !!i.draft,
    }));

// Bound the folded issues map: keep the most recently fetched handful of
// repos so the snapshot never balloons (the repo list itself is one array).
const MAX_ISSUE_REPOS = 6;
function trimIssues(issues) {
  const keys = Object.keys(issues);
  if (keys.length <= MAX_ISSUE_REPOS) return issues;
  keys.sort((a, b) => (issues[b].fetchedAt || 0) - (issues[a].fetchedAt || 0));
  const out = {};
  for (const k of keys.slice(0, MAX_ISSUE_REPOS)) out[k] = issues[k];
  return out;
}

export const app = defineApp({
  name: "github",
  title: "GitHub",
  glyph: "🐙",
  mark: "github", // native chrome: the vendored template asset iOS/Mac render (docs/icons.md)
  logo: LOGO_GITHUB,
  places: ["you"],
  // Only listed in New chat once GitHub is linked (shell.js gates on this).
  requiresService: "github",
  initialState: () => ({ repos: [], fetchedAt: 0, issues: {} }),

  // Two events: the fetched repo list (latest refresh replaces), and one
  // repo's fetched open issues (keyed by full_name, trimmed to a handful).
  events: {
    "github.repos": (s, e) =>
      Array.isArray(e.repos) ? { ...s, repos: normalizeRepos(e.repos), fetchedAt: e.ts || s.fetchedAt } : s,
    "github.issues": (s, e) =>
      typeof e.repo === "string" && Array.isArray(e.issues)
        ? { ...s, issues: trimIssues({ ...s.issues, [e.repo]: { items: normalizeIssues(e.issues), fetchedAt: e.ts || Date.now() } }) }
        : s,
  },

  render: lazyRender("github", () => import("../githubui.js")),
});
