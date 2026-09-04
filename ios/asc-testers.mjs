#!/usr/bin/env node
// 🤖 The TestFlight beta roster: who is in the beta, and whether anyone can
// join it. Every one of these used to be a click in App Store Connect (or, in
// a session, a hand-rolled curl) — encoded here so the beta's membership is a
// command with a record, not a cookbook (CLAUDE.md § no LLM cookbooks).
//
// Usage:
//   node ios/asc-testers.mjs list [--emails]
//   node ios/asc-testers.mjs add <email> [more@…] [--group "External Testers"]
//                                        [--name "First Last"]
//   node ios/asc-testers.mjs remove <email> [--group "External Testers"]
//   node ios/asc-testers.mjs public-link on|off [--limit N | --no-limit]
//                                               [--group "External Testers"]
//
// Auth: the App Store Connect API key, same env as ios/asc-testflight.mjs —
//   LCHAT_ASC_KEY_PATH / LCHAT_ASC_KEY_ID / LCHAT_ASC_ISSUER_ID
//
// Two things worth knowing before you use it:
//   • Internal vs external. "Internal" testers must be App Store Connect users
//     and get every build the moment it processes. "External Testers" is the
//     group Apple's beta review gates — a new build reaches them only after
//     `asc-testflight.mjs … --external` clears review. A person you just want
//     to hand the app to belongs in External Testers.
//   • The public link distributes the group's newest APPROVED build, so
//     enabling it needs no fresh review — but it does mean strangers get
//     whatever last passed, which may be behind the internal builds.
import { api, APP_ID, groupNamed } from "./asc-api.mjs";

const [verb, ...rest] = process.argv.slice(2);
const args = [];
const opts = {};
for (let i = 0; i < rest.length; i++) {
  const a = rest[i];
  if (a.startsWith("--")) {
    const key = a.slice(2);
    // Value flags take the next token; bare flags (--emails, --no-limit) don't.
    if (["group", "name", "limit"].includes(key)) opts[key] = rest[++i];
    else opts[key] = true;
  } else args.push(a);
}
const GROUP = opts.group || "External Testers";

function usage(msg) {
  if (msg) console.error(`error: ${msg}`);
  console.error(`usage: asc-testers.mjs list [--emails]
       asc-testers.mjs add <email…> [--group NAME] [--name "First Last"]
       asc-testers.mjs remove <email> [--group NAME]
       asc-testers.mjs public-link on|off [--limit N | --no-limit] [--group NAME]`);
  process.exit(2);
}

// Apple wants a first/last name on a tester. We rarely know one, and the email
// is what identifies the person in TestFlight anyway, so default to the local
// part rather than blocking on a name we'd only be inventing.
function nameFor(email) {
  if (opts.name) {
    const parts = String(opts.name).trim().split(/\s+/);
    return { firstName: parts[0], lastName: parts.slice(1).join(" ") || parts[0] };
  }
  const local = email.split("@")[0];
  return { firstName: local, lastName: "" };
}

async function testersIn(groupId) {
  const out = [];
  let url = `/v1/betaGroups/${groupId}/betaTesters?limit=200`;
  while (url) {
    const page = await api(url);
    out.push(...page.data);
    url = page.links?.next ? page.links.next.replace("https://api.appstoreconnect.apple.com", "") : null;
  }
  return out;
}

async function list() {
  const groups = await api(`/v1/apps/${APP_ID}/betaGroups?limit=50`);
  for (const g of groups.data) {
    const a = g.attributes;
    const testers = await testersIn(g.id);
    const kind = a.isInternalGroup ? "internal" : "external";
    const n = testers.length;
    console.log(`${a.name} — ${kind}, ${n} ${n === 1 ? "tester" : "testers"}`);
    if (!a.isInternalGroup) {
      const cap = a.publicLinkLimitEnabled ? `capped at ${Number(a.publicLinkLimit).toLocaleString()}` : "uncapped";
      console.log(a.publicLinkEnabled
        ? `  public link: on (${cap}) — ${a.publicLink}`
        : "  public link: off");
    }
    if (opts.emails) for (const t of testers) console.log(`  · ${t.attributes.email} (${t.attributes.state})`);
  }
}

async function add(emails) {
  if (!emails.length) usage("add needs at least one email");
  const group = await groupNamed(GROUP);
  for (const email of emails) {
    // Idempotent: a tester who already exists on the app (another group, or a
    // previous run) is joined to this group rather than re-created — Apple
    // answers a duplicate create with a 409 that says nothing useful.
    const existing = await api(`/v1/betaTesters?filter[email]=${encodeURIComponent(email)}&limit=1`);
    if (existing.data.length) {
      const id = existing.data[0].id;
      const already = (await api(`/v1/betaTesters/${id}/betaGroups?limit=50`)).data.some((g) => g.id === group.id);
      if (already) { console.log(`= ${email} already in "${GROUP}"`); continue; }
      await api(`/v1/betaGroups/${group.id}/relationships/betaTesters`, {
        method: "POST",
        body: { data: [{ type: "betaTesters", id }] },
      });
      console.log(`✓ ${email} added to "${GROUP}" (existing tester)`);
      continue;
    }
    await api("/v1/betaTesters", {
      method: "POST",
      body: {
        data: {
          type: "betaTesters",
          attributes: { email, ...nameFor(email) },
          relationships: { betaGroups: { data: [{ type: "betaGroups", id: group.id }] } },
        },
      },
    });
    console.log(`✓ ${email} invited to "${GROUP}"`);
  }
}

async function remove([email]) {
  if (!email) usage("remove needs an email");
  const group = await groupNamed(GROUP);
  const found = await api(`/v1/betaTesters?filter[email]=${encodeURIComponent(email)}&limit=1`);
  if (!found.data.length) { console.log(`= ${email} is not a tester on this app`); return; }
  await api(`/v1/betaGroups/${group.id}/relationships/betaTesters`, {
    method: "DELETE",
    body: { data: [{ type: "betaTesters", id: found.data[0].id }] },
  });
  console.log(`✓ ${email} removed from "${GROUP}"`);
}

async function publicLink([state]) {
  if (state !== "on" && state !== "off") usage("public-link takes on or off");
  const group = await groupNamed(GROUP);
  if (group.attributes.isInternalGroup) usage(`"${GROUP}" is an internal group — it has no public link`);
  const attributes = { publicLinkEnabled: state === "on" };
  if (state === "on") {
    if (opts["no-limit"]) attributes.publicLinkLimitEnabled = false;
    else if (opts.limit) {
      const n = Number(opts.limit);
      // Apple's ceiling for a public link; past it the PATCH is rejected.
      if (!Number.isInteger(n) || n < 1 || n > 10000) usage("--limit must be a whole number, 1–10000");
      attributes.publicLinkLimitEnabled = true;
      attributes.publicLinkLimit = n;
    }
  }
  await api(`/v1/betaGroups/${group.id}`, {
    method: "PATCH",
    body: { data: { type: "betaGroups", id: group.id, attributes } },
  });
  // Re-read: Apple mints the link itself, so the URL only exists after the flip.
  const now = (await api(`/v1/betaGroups/${group.id}`)).data.attributes;
  if (!now.publicLinkEnabled) { console.log(`✓ public link off for "${GROUP}"`); return; }
  const cap = now.publicLinkLimitEnabled ? `capped at ${Number(now.publicLinkLimit).toLocaleString()}` : "uncapped";
  console.log(`✓ public link on for "${GROUP}" (${cap})`);
  console.log(`  ${now.publicLink}`);
}

const verbs = { list, add, remove, "public-link": publicLink };
if (!verbs[verb]) usage(verb ? `unknown verb "${verb}"` : null);
await verbs[verb](args);
