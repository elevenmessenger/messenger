// 🤖 Giving a passkey its own key to the saved list
// (home/web/static/passkeyentry.js), against a pretend home that keeps one saved
// list and refuses a save over a version it has moved past, as the real one does.
//
//   node --test home/test/passkeyentry.test.mjs
import { test } from "node:test";
import assert from "node:assert/strict";
import { generateDEK, kekFromPRF, openBlob, rekeyEnvelope, sealBlob, unpackBlob, unwrapDEK } from "../web/static/crypto.js";
import { addPasskeyEntry } from "../web/static/passkeyentry.js";

const PK = "credential-1", OTHER = "credential-2", DEV = "device/AAAAAAAAAAAAAAAAAAAAAA";
const LIST = { servers: [{ url: "https://space.example" }] };
const prf = (n) => new Uint8Array(32).fill(n);

async function setup({ keys = { [DEV]: "device-wrap", "phrase/v1": "phrase-wrap" }, account = [PK] } = {}) {
  const dek = await generateDEK();
  const home = { bytes: await sealBlob(LIST, dek, keys), version: 1, account: [...account], puts: 0 };
  const args = {
    credId: PK, dek, kek: await kekFromPRF(prf(7)),
    fetchBlob: async () => ({ bytes: home.bytes, version: String(home.version) }),
    putBlob: async (bytes, version) => {
      home.puts++;
      if (version !== String(home.version)) return null;
      home.bytes = bytes;
      return String(++home.version);
    },
    passkeys: async () => [...home.account],
    removeEntry: async () => {
      const { [PK]: _, ...rest } = unpackBlob(home.bytes).keys;
      home.bytes = rekeyEnvelope(home.bytes, rest);
      home.version++;
    },
  };
  return { home, args, dek, saved: () => unpackBlob(home.bytes).keys };
}

test("the passkey alone opens the list afterwards, and nothing else changed", async () => {
  const { home, args, saved } = await setup();
  const before = unpackBlob(home.bytes);
  const r = await addPasskeyEntry(args);
  assert.equal(r.result, "added");
  const { [PK]: wrap, ...rest } = saved();
  assert.equal(wrap, r.wrap);
  assert.deepEqual(rest, before.keys, "every other entry as it was");
  const opened = await openBlob(home.bytes, await unwrapDEK(wrap, await kekFromPRF(prf(7))));
  assert.deepEqual(opened.obj, LIST);
});

test("an entry that's already there is never replaced, whatever it holds", async () => {
  const { home, args, saved } = await setup({ keys: { [DEV]: "d", [PK]: "from another browser" } });
  assert.deepEqual(await addPasskeyEntry(args), { result: "there", wrap: "from another browser" });
  assert.equal(home.puts, 0);
  assert.equal(saved()[PK], "from another browser");
});

test("a passkey that isn't on the account gets nothing", async () => {
  const { home, args } = await setup({ account: [OTHER] });
  assert.deepEqual(await addPasskeyEntry(args), { result: "gone" });
  assert.equal(home.puts, 0);
});

test("one taken off the account while this saved loses its entry again", async () => {
  const { home, args, saved } = await setup();
  const put = args.putBlob;
  args.putBlob = async (...a) => { const v = await put(...a); home.account = []; return v; };
  assert.deepEqual(await addPasskeyEntry(args), { result: "gone" });
  assert.deepEqual(Object.keys(saved()).sort(), [DEV, "phrase/v1"].sort());
});

test("someone else saving first: look again, and keep what they saved", async () => {
  const { home, args, dek, saved } = await setup();
  const put = args.putBlob;
  let raced = false;
  args.putBlob = async (...a) => {
    if (!raced) {
      raced = true;
      home.bytes = await sealBlob({ servers: [] }, dek, { [DEV]: "device-wrap", [OTHER]: "theirs" });
      home.version++;
    }
    return put(...a);
  };
  assert.equal((await addPasskeyEntry(args)).result, "added");
  assert.deepEqual(Object.keys(saved()).sort(), [DEV, OTHER, PK].sort(), "their entry stands, the one they removed stays removed");
  assert.deepEqual((await openBlob(home.bytes, dek)).obj, { servers: [] }, "and so does their list");
});

test("a race where they added this very passkey leaves theirs alone", async () => {
  const { home, args, saved } = await setup();
  const put = args.putBlob;
  args.putBlob = async (...a) => {
    home.bytes = rekeyEnvelope(home.bytes, { ...saved(), [PK]: "theirs" });
    home.version++;
    return put(...a);
  };
  assert.deepEqual(await addPasskeyEntry(args), { result: "there", wrap: "theirs" });
});

test("a list started fresh elsewhere isn't given a key that opens nothing", async () => {
  const { home, args } = await setup();
  home.bytes = await sealBlob(LIST, await generateDEK(), { [DEV]: "new" });
  assert.deepEqual(await addPasskeyEntry(args), { result: "otherKey" });
  assert.equal(home.puts, 0);
});

test("signed out part way: nothing is saved", async () => {
  const { home, args } = await setup();
  assert.deepEqual(await addPasskeyEntry({ ...args, wanted: () => false }), { result: "left" });
  assert.equal(home.puts, 0);
});

test("no saved list yet, home out of reach, and a list that won't hold still", async () => {
  const { home, args } = await setup();
  assert.deepEqual(await addPasskeyEntry({ ...args, fetchBlob: async () => null }), { result: "unsaved" });
  await assert.rejects(addPasskeyEntry({ ...args, passkeys: async () => { throw new Error("offline"); } }), /offline/);
  assert.equal(home.puts, 0, "not knowing whether it's on the account is not a yes");
  await assert.rejects(addPasskeyEntry({ ...args, putBlob: async () => null }), /after retry/);
});

test("only the wrapped key is ever sent", async () => {
  const { args } = await setup();
  const sent = [];
  const put = args.putBlob;
  args.putBlob = (bytes, version) => { sent.push(Buffer.from(bytes)); return put(bytes, version); };
  await addPasskeyEntry(args);
  assert.equal(args.kek.extractable, false, "the browser won't give the derived key up");
  for (const b of sent) assert.equal(b.includes(Buffer.from(prf(7))), false);
});
