// 🤖 Tests for what Admin's Apps and bots pages say, and where they are.
//   node --test test/adminappswords.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import * as A from "../web/static/adminappswords.js";
import { placeIn } from "../web/static/admintopics.js";

const NOW = new Date(2026, 11, 25, 15, 0).getTime(), CHRISTMAS_EVE = new Date(2026, 11, 24, 9, 0).getTime() / 1000;

test("an app is called what its file is, in small letters", () => {
  assert.equal(A.nameFrom("Seating-Plan.js"), "seating-plan");
  assert.equal(A.nameFrom("rota.JS"), "rota");
  for (const ok of ["rota", "seating-plan", "2048"]) assert.ok(A.validName(ok), ok);
  for (const no of ["", "seating plan", "Rota", "../rota", "rota.js", "rôta"]) assert.ok(!A.validName(no), no);
  // The server decides, so the two have to agree.
  const src = readFileSync(new URL("../internal/messenger/customapps.go", import.meta.url), "utf8");
  assert.equal(/customAppName\s*=\s*regexp\.MustCompile\(`([^`]+)`\)/.exec(src)?.[1], "^[a-z0-9-]+$");
});

test("the line under an app", () => {
  assert.match(A.appLine({ version: 3, size: 2048, updated_at: CHRISTMAS_EVE }, NOW), /^Version 3, 2(\.0)? KB, updated \S/);
  assert.match(A.appLine({ size: 900, updated_at: CHRISTMAS_EVE }, NOW), /^900 B, updated /, "one from the server's folder");
  assert.match(A.appLine({ version: 1200, size: 1, updated_at: CHRISTMAS_EVE }, NOW), new RegExp("^Version " + (1200).toLocaleString() + ","));
});

test("names go into the words as they are", () => {
  assert.equal(A.removeBot("$& Co"), "Remove $& Co? Its messages will be deleted too. This can’t be undone.");
  assert.equal(A.deleteApp("rota"), "Delete the app “rota” for everyone?");
});

test("every page has an address of its own, whatever the bot or the app is called", () => {
  const all = [A.BOTS, A.NEW_BOT, A.APPS, A.PASTED];
  for (const name of [...all, "bot-x", "app-x", "u_1-aB"]) {
    assert.equal(A.botIn(A.botAt(name)), name);
    assert.equal(A.appIn(A.appAt(name)), name);
    for (const at of [A.botAt(name), A.appAt(name)]) {
      assert.ok(!all.includes(at));
      assert.deepEqual(placeIn("#admin/apps/" + at), { topic: "apps", id: at });
    }
    assert.equal(A.appIn(A.botAt(name)), "");
    assert.equal(A.botIn(A.appAt(name)), "");
  }
  assert.deepEqual(["", ...all, A.botAt("a"), A.appAt("a")].filter(A.aboutApps), [A.APPS, A.PASTED, A.appAt("a")]);
});
