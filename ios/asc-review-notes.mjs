#!/usr/bin/env node
// 🤖 The notes Apple's beta reviewers read. They live on the app in App Store
// Connect, not on a build, so they outlive the screens they describe: by 0.9.18
// they sent reviewers to a space that no longer existed. The words are now in
// ios/testflight-review-notes.txt, reviewed like anything else, and the one
// private part (the join link) stays out of the repo and out of the output.
//
//   node ios/asc-review-notes.mjs show                     # what Apple has now
//   node ios/asc-review-notes.mjs set --link-file <path>   # the file's words + that link
//
// Run it through `./deploy/ops native review-notes …`, which finds the key.
// `set` refuses a link that wouldn't let a reviewer straight in.
import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { api, APP_ID } from "./asc-api.mjs";
import { checkReviewLink, fillNotes, maskLinks } from "./review-notes.mjs";

const [verb, flag, path] = process.argv.slice(2);
const detail = async () => (await api(`/v1/apps/${APP_ID}/betaAppReviewDetail`)).data;

if (verb === "show") {
  console.log(maskLinks((await detail()).attributes.notes));
} else if (verb === "set" && flag === "--link-file" && path) {
  const link = readFileSync(path, "utf8").trim();
  const space = await checkReviewLink(link);
  const words = readFileSync(fileURLToPath(new URL("./testflight-review-notes.txt", import.meta.url)), "utf8");
  const notes = fillNotes(words, link);
  const { id } = await detail();
  await api(`/v1/betaAppReviewDetails/${id}`, {
    method: "PATCH", body: { data: { type: "betaAppReviewDetails", id, attributes: { notes } } },
  });
  if ((await detail()).attributes.notes.trim() !== notes.trim()) throw new Error("Apple didn't keep the notes as sent");
  console.log(`✓ Apple's review notes updated; the link lets anyone into ${space}`);
} else {
  console.error("usage: asc-review-notes.mjs show | set --link-file <path>");
  process.exit(2);
}
