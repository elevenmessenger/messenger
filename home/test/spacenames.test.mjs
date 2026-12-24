// 🤖 spacenames.test.mjs: which spaces are asked for their name, which answers
// count, and that saving one never undoes somebody else's change. In a real
// browser: space-names.browser.mjs.
import test from "node:test";
import assert from "node:assert/strict";
import { chosenName, namelessSpaces, saveNames, withNames } from "../web/static/spacenames.js";
import { generateDEK, openBlob, sealBlob } from "../web/static/crypto.js";

const credentials = { token: "t", userPriv: "k" };
const A = "https://a.test", B = "https://b.test";

test("only a space with a key and no name is asked", () => {
  assert.deepEqual(namelessSpaces([
    { url: A, credentials }, { url: B, name: "Named", credentials }, { url: "https://c.test", setup: "x" }, null,
  ]), [A]);
  assert.deepEqual(namelessSpaces(undefined), []);
});

test("only a name somebody chose counts", () => {
  assert.equal(chosenName({ name: "26 Voices", name_set: true }, A), "26 Voices");
  for (const no of [null, {}, { name: "Eleven", name_set: false }, { name: "Eleven" }, { name: "X", name_set: "true" },
    { name: "X", name_set: true, sealed: true }, { name: 7, name_set: true }, { name: " \n ", name_set: true }])
    assert.equal(chosenName(no, A), "", JSON.stringify(no));
});

test("a name is one short line of text", () => {
  assert.equal(chosenName({ name: " a\n\tb\u202E\u2066c\u0000 ", name_set: true }, A), "a bc");
  assert.equal([...chosenName({ name: "🎻".repeat(80), name_set: true }, A)].length, 60);
  assert.equal(chosenName({ name: "👩‍👧 Us", name_set: true }, A), "👩‍👧 Us");
});

test("a name already there is never replaced", () => {
  const servers = [{ url: A, credentials }, { url: B, name: "Mine", credentials }];
  assert.equal(withNames(servers, new Map([[A, "One"], [B, "Two"]])), true);
  assert.deepEqual(servers.map((s) => s.name), ["One", "Mine"]);
  assert.equal(withNames(servers, new Map([[A, "Again"]])), false);
});

// home: the saved list behind a version check, as home's server keeps it.
async function home(servers) {
  const dek = await generateDEK(), keys = { cred: "wrapped" };
  const h = { dek, version: 1, puts: 0, bytes: await sealBlob({ v: 1, servers }, dek, keys) };
  h.change = async (fn) => {
    const { obj, keys } = await openBlob(h.bytes, dek);
    fn(obj);
    h.bytes = await sealBlob(obj, dek, keys); h.version++;
  };
  h.fetchBlob = async () => ({ bytes: h.bytes, version: String(h.version) });
  h.putBlob = async (bytes, version) => {
    h.puts++;
    await h.before?.();
    if (version !== String(h.version)) return null;
    h.bytes = bytes; h.version++;
    return String(h.version);
  };
  h.open = () => openBlob(h.bytes, dek);
  return h;
}

test("saved over a change that landed in between, which stays", async () => {
  const h = await home([{ url: A, credentials }, { url: B, credentials }]);
  h.before = async () => {
    h.before = null;
    await h.change((o) => { o.servers = [{ url: "https://new.test", name: "New" }, o.servers[0]]; });
  };
  const done = await saveNames({ ...h, names: new Map([[A, "One"], [B, "Two"]]) });
  assert.deepEqual(done, { from: "2", version: "3" });
  const { obj, keys } = await h.open();
  assert.deepEqual(obj.servers.map((s) => s.name), ["New", "One"], "a removed space isn't brought back");
  assert.deepEqual(obj.servers[1].credentials, credentials);
  assert.deepEqual(keys, { cred: "wrapped" }, "the keys to the list are untouched");
});

test("nothing to add, or no longer wanted, writes nothing", async () => {
  const h = await home([{ url: A, name: "Theirs", credentials }]);
  assert.equal(await saveNames({ ...h, names: new Map([[A, "One"]]) }), null);
  await h.change((o) => { o.servers[0].name = ""; });
  assert.equal(await saveNames({ ...h, names: new Map([[A, "One"]]), wanted: () => false }), null);
  assert.equal(h.puts, 0);
});

test("a list that won't hold still is left for another time", async () => {
  const h = await home([{ url: A, credentials }]);
  h.before = () => h.change(() => {});
  await assert.rejects(saveNames({ ...h, names: new Map([[A, "One"]]) }));
  assert.equal(h.puts, 3);
});
