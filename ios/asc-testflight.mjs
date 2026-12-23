#!/usr/bin/env node
// 🤖 The App Store Connect half of an iPhone release: everything that happens
// AFTER ios/release-ios.sh has uploaded the archive. Split out of the shell
// script because all of it is REST + JSON, and because a failed upload and a
// failed group assignment want different retries — re-run this alone (same
// version + build) and it picks up where it left off; every step is idempotent.
//
// Usage: node ios/asc-testflight.mjs <marketing-version> <build-number> [--external]
//
// Auth is the same App Store Connect API key the rest of the release uses —
// signing lives in ./asc-api.mjs, shared with ios/asc-testers.mjs:
//   LCHAT_ASC_KEY_PATH / LCHAT_ASC_KEY_ID / LCHAT_ASC_ISSUER_ID
// Optional: LCHAT_RELEASE_NOTES_MD (becomes "What to Test"),
//           LCHAT_ASC_APP_ID (default: the Eleven Messenger app record).
import { readFileSync } from "node:fs";
import { api, APP_ID, groupNamed } from "./asc-api.mjs";
import { maskLinks } from "./review-notes.mjs";

const [version, build, ...flags] = process.argv.slice(2);
if (!version || !build) {
  console.error("usage: asc-testflight.mjs <marketing-version> <build-number> [--external]");
  process.exit(2);
}
const external = flags.includes("--external");

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// ── 1. wait for the upload to finish processing ─────────────────────────────
// Apple's processing runs minutes, occasionally much longer; the build simply
// isn't addressable by the API until it lands, so a missing build early on is
// normal rather than an error.
async function waitForBuild() {
  const deadline = Date.now() + 45 * 60 * 1000;
  let announced = false;
  while (Date.now() < deadline) {
    const q =`/v1/builds?filter[app]=${APP_ID}&filter[preReleaseVersion.version]=${version}` +
              `&filter[version]=${build}&limit=1`;
    const found = (await api(q)).data?.[0];
    if (found) {
      const state = found.attributes.processingState;
      if (state === "VALID") return found;
      if (state === "FAILED" || state === "INVALID") {
        throw new Error(`build ${version} (${build}) came back ${state} — check the email from Apple`);
      }
      if (!announced) { console.log(`  build found, ${state}…`); announced = true; }
    } else if (!announced) {
      console.log("  waiting for Apple to accept the upload…");
      announced = true;
    }
    await sleep(30_000);
  }
  throw new Error(`timed out waiting for ${version} (${build}) to process`);
}

// ── main ────────────────────────────────────────────────────────────────────
console.log(`App Store Connect: Eleven ${version} (${build})`);
const built = await waitForBuild();
console.log(`✓ processed — build id ${built.id}`);

// 2. Export compliance. Standard OS crypto only, so the app is exempt; without
// this answer the build sits un-distributable and testers never see it.
if (built.attributes.usesNonExemptEncryption !== false) {
  await api(`/v1/builds/${built.id}`, {
    method: "PATCH",
    body: { data: { type: "builds", id: built.id, attributes: { usesNonExemptEncryption: false } } },
  });
  console.log("✓ export compliance declared (exempt — OS-provided crypto)");
}

// 3. "What to Test" — the same note members read in the changelog, so a tester
// opening TestFlight sees what a member would see.
const notesPath = process.env.LCHAT_RELEASE_NOTES_MD;
if (notesPath) {
  const whatsNew = readFileSync(notesPath, "utf8").replace(/^🤖\s*/, "").trim().slice(0, 4000);
  const locales = await api(`/v1/builds/${built.id}/betaBuildLocalizations`);
  // 🤖 Every language Apple lists, not only en-US: the app's own is en-GB, and
  // its testers were shown nothing.
  for (const l of locales.data) {
    await api(`/v1/betaBuildLocalizations/${l.id}`, {
      method: "PATCH",
      body: { data: { type: "betaBuildLocalizations", id: l.id, attributes: { whatsNew } } },
    });
  }
  if (!locales.data.some((l) => l.attributes.locale === "en-US")) {
    await api("/v1/betaBuildLocalizations", {
      method: "POST",
      body: {
        data: {
          type: "betaBuildLocalizations",
          attributes: { locale: "en-US", whatsNew },
          relationships: { build: { data: { type: "builds", id: built.id } } },
        },
      },
    });
  }
  console.log("✓ what-to-test written");
}

// 4. Tester groups. Internal testers get it immediately; the external group is
// what puts the build in front of Apple's beta review.
for (const name of external ? ["Internal", "External Testers"] : ["Internal"]) {
  const group = await groupNamed(name);
  // A group with access to all builds (our "Internal") already has this one —
  // ASC refuses an explicit assignment with a 422.
  if (group.attributes.hasAccessToAllBuilds) {
    console.log(`✓ "${name}" has access to all builds — nothing to add`);
    continue;
  }
  await api(`/v1/betaGroups/${group.id}/relationships/builds`, {
    method: "POST",
    body: { data: [{ type: "builds", id: built.id }] },
  });
  console.log(`✓ added to "${name}"`);
}

// 5. External review. The notes Apple reads live on the APP, not the build, so
// they carry over from the last submission — print them, because stale notes
// (a dead invite link, a sign-in screen that has since changed) are the usual
// cause of a beta rejection. 🤖 Change them with ./asc-review-notes.mjs.
if (external) {
  const detail = await api(`/v1/apps/${APP_ID}/betaAppReviewDetail`);
  console.log("\n── review notes Apple will read (app-level, unchanged by this script) ──");
  console.log(maskLinks(detail.data.attributes.notes));
  console.log("──────────────────────────────────────────────────────────────────────\n");

  const submissions = await api(`/v1/betaAppReviewSubmissions?filter[build]=${built.id}`);
  if (submissions.data.length) {
    console.log(`✓ already submitted for review (${submissions.data[0].attributes.betaReviewState})`);
  } else {
    const sub = await api("/v1/betaAppReviewSubmissions", {
      method: "POST",
      body: {
        data: {
          type: "betaAppReviewSubmissions",
          relationships: { build: { data: { type: "builds", id: built.id } } },
        },
      },
    });
    console.log(`✓ submitted for external review (${sub.data.attributes.betaReviewState})`);
  }
}

console.log(`\n✅ Eleven ${version} (${build}) is on TestFlight`);
// Say what actually happened. Without --external nothing is submitted for
// review, and claiming external testers will get it sends the next operator
// looking for a review that was never filed (0.9.6, a Mac-only release minted
// on iOS purely for version parity).
console.log(external
  ? "   Internal testers have it now; external testers once Apple's review clears."
  : "   Internal testers only — no external review was submitted (pass --external for that).");
