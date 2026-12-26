// 🤖 level-keys.browser.mjs: an access level's key reaching someone who shares
// no chat with anyone who has it, in a real browser against a real space. Run it
// as admin-page.browser.mjs says, when billingui.js or levelkeys.go changes.
import assert from "node:assert/strict";
import * as C from "../web/static/crypto.js";
import { browse, member, person, post, run, sleep, sql, until } from "./adminbrowser.mjs";

// level: one with its key made, and a copy for each of these.
async function level(admin, ...who) {
  const key = await C.generateKey();
  const { id } = await post("/api/tiers", { token: admin.token, name: "Coaches" });
  for (const m of who) await post(`/api/tiers/${id}/members`, { token: admin.token, user_id: m.id });
  await post(`/api/tiers/${id}/keys`, { token: admin.token, grants: await Promise.all(who.map(async (m) => ({ user_id: m.id, wrapped: await C.wrapThreadKey(key.b64, m.kp.publicKey) }))) });
  return { id, key: key.b64, add: (m) => post(`/api/tiers/${id}/members`, { token: admin.token, user_id: m.id }) };
}
const copy = (l, m) => String(sql(`SELECT wrapped FROM tier_keys WHERE tier_id='${l.id}' AND user_id='${m.id}'`)).trim();
const opens = async (l, m) => assert.equal(await C.unwrapThreadKey(await until("their copy", () => copy(l, m)), m.kp.privateKey), l.key, "it opens to the level's key");
const strangers = async (who, m) => assert.equal(await who.page.evaluate(async (id) => (await import("/static/shellstate.js")).roster.some((e) => e.user_id === id), m.id), false, "they share no chat");

const cases = {
  "someone's put in while a member is there": async () => {
    const admin = await member(), ben = await person({ role: "member", name: "Ben" }), cal = await member({ role: "member" });
    const l = await level(admin, ben);
    await ben.load();
    await strangers(ben, cal);
    await l.add(cal);
    await opens(l, cal);
    await strangers(ben, cal);
    assert.deepEqual(ben.errors, []);
  },
  "someone was put in while everyone was away": async () => {
    const admin = await member(), ben = await member({ role: "member" }), cal = await member({ role: "member" });
    const l = await level(admin, ben);
    await l.add(cal);
    await sleep(300);
    assert.equal(copy(l, cal), "", "nobody could");
    await strangers(await browse(ben, { name: "Ben" }), cal);
    await opens(l, cal);
  },
};
await run(cases);
