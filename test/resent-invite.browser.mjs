// 🤖 resent-invite.browser.mjs: an invite that's sent again, in a real browser
// against a real space. Whichever link they join with, the one who invited them
// isn't told their key was swapped; and is, when it was, and again if it's
// swapped after they dismissed that. Run it as admin-page.browser.mjs says, when
// invites, invitebinds.js or integrity.js change.
import assert from "node:assert/strict";
import * as C from "../web/static/crypto.js";
import { parseInviteFragment } from "../web/static/invite.js";
import { SPACE, person, post, run, sleep, sql, until } from "./adminbrowser.mjs";

const roster = (page) => page.evaluate(async () => (await import("/static/shellverbs.js")).verbs.loadRoster());
const warned = (page) => page.locator("#integrity-banner:visible").count();

// invited: somebody invites Isla, reloads, and gets another link for her from
// their chat. Both links, the first first.
async function invited() {
  const who = await person({ name: "Aoife" }), { page } = who;
  await page.evaluate(async () => { (await import("/static/lazysurfaces.js")).showNewChat("invite"); });
  await page.locator(".sheet input:visible").first().fill("Isla");
  await page.getByRole("button", { name: "Create invite" }).click();
  const link = () => until("a link", () => page.evaluate(() => document.body.innerText.match(/http\S+\/join\/join#\S+/)?.[0]));
  const first = await link();
  const uid = await page.evaluate(() => Object.keys(JSON.parse(localStorage.getItem("lchat_invite_binds")))[0]);
  const chat = String(sql(`SELECT thread_id FROM key_invites WHERE user_id='${uid}'`)).trim();
  await page.evaluate((t) => localStorage.setItem("lchat_active", t), chat);
  await page.goto("about:blank");
  await page.goto(SPACE + "/");
  await page.getByRole("button", { name: "Get invite link" }).click();
  const second = await link();
  assert.notEqual(first, second);
  return Object.assign(who, { uid, links: [first, second] });
}
// join as Isla's browser would, with the key set up from this link. swap: the
// server puts another key in its place.
async function join(who, link, swap) {
  const inv = await C.deriveInvite(parseInviteFragment(new URL(link).hash.slice(1)).T);
  const { token } = await post(`/api/key-invite/${inv.id}/claim`, { claim_secret: inv.claimSecret });
  assert.ok(token, "the link still works");
  const { publicKey } = await C.generateUserKeypair();
  await post("/api/pubkey", { token, public_key: publicKey, bind_mac: await C.bindMac(inv.bindKey, publicKey) });
  if (swap) await swapped(who);
  else await checked(who);
}
const checked = async (who) => { await roster(who.page); await sleep(500); };
const swapped = async (who) => {
  sql(`UPDATE users SET public_key='${(await C.generateUserKeypair()).publicKey}' WHERE id='${who.uid}'`);
  await checked(who);
};
const told = (who) => until("told so", () => warned(who.page), (n) => n === 1);
const dismiss = async (who) => {
  await who.page.locator("#integrity-banner").getByRole("button", { name: "Dismiss" }).click();
  await checked(who);
  assert.equal(await warned(who.page), 0, "dismissed, and the same key again");
};

await run({
  "joined with the first link": async () => {
    const who = await invited();
    await join(who, who.links[0]);
    assert.equal(await warned(who.page), 0);
    assert.deepEqual(who.errors, []);
  },
  "joined with the second link": async () => {
    const who = await invited();
    await join(who, who.links[1]);
    assert.equal(await warned(who.page), 0, "told their key was swapped, and it wasn't");
  },
  "a key that was swapped": async () => {
    const who = await invited();
    await join(who, who.links[1], true);
    await told(who);
    assert.match(await who.page.locator("#integrity-banner").innerText(), /isn't the one they set up with/);
    await dismiss(who);
    await swapped(who);
    await told(who);
    assert.deepEqual(who.errors, []);
  },
  // What a browser has from when the second link raised a false one.
  "one dismissed before this": async () => {
    const who = await invited();
    await who.page.evaluate((id) => {
      const st = JSON.parse(localStorage.getItem("lchat_ckpt") || "{}");
      localStorage.setItem("lchat_ckpt", JSON.stringify({ ...st, alerts: [{ kind: "key-substitution", id, at: 1 }], acked: ["key-substitution:" + id] }));
    }, who.uid);
    await join(who, who.links[1]);
    assert.equal(await warned(who.page), 0, "still dismissed");
    await swapped(who);
    await told(who);
  },
}, () => {});
