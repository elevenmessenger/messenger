#!/usr/bin/env node
// 🤖 Print the highest build number App Store Connect has ever seen for the
// app, across every marketing version — the floor for the next mint's build
// number. `ops native` bumps past this AND the Mac appcast's head, so the
// iPhone and the Mac stay on one shared build number without anyone picking
// it by hand (docs: ios/README.md § Releasing).
//
// Usage: node ios/asc-latest-build.mjs        # prints e.g. 26, or 0 if none
// Auth: LCHAT_ASC_KEY_PATH / LCHAT_ASC_KEY_ID / LCHAT_ASC_ISSUER_ID (asc-api.mjs).
import { api, APP_ID } from "./asc-api.mjs";

// Newest uploads first; builds are numbered monotonically in practice, but the
// max is taken over the page rather than trusting the order, because ASC's
// `version` is a string and an old out-of-order upload must not win.
const res = await api(`/v1/builds?filter[app]=${APP_ID}&sort=-uploadedDate&limit=50&fields[builds]=version`);
let max = 0;
for (const b of res.data || []) {
  const n = Number.parseInt(b.attributes?.version, 10);
  if (Number.isFinite(n) && n > max) max = n;
}
console.log(max);
