// 🤖 Pins the Node client against the committed cross-language vector
// (test/interop/seal-vector.json, sealed by the server's crypto.go) and
// drives the thin wrapper over a local HTTP stub so enrichment is exercised
// end to end without a live server.
import test from "node:test";
import assert from "node:assert/strict";
import http from "node:http";
import { readFile } from "node:fs/promises";
import { openSealed, openSealedJSON, seal, sealJSON, b64urlToBytes, JellyClient } from "./jelly.mjs";

const vector = JSON.parse(await readFile(new URL("../../test/interop/seal-vector.json", import.meta.url), "utf8"));

test("opens the Go-sealed interop vector", async () => {
  const bytes = await openSealed(vector.privPkcs8, vector.sealed);
  assert.deepEqual(Buffer.from(bytes), Buffer.from(vector.plaintext, "utf8"));
  assert.deepEqual(await openSealedJSON(vector.privPkcs8, vector.sealed), JSON.parse(vector.plaintext));
});

test("fresh seal round-trips through the vector keypair", async () => {
  const sealed = await seal(vector.pub, "fresh from node");
  assert.equal(Buffer.from(await openSealed(vector.privPkcs8, sealed)).toString("utf8"), "fresh from node");

  const value = { text: "internal note — sealed client-side" };
  assert.deepEqual(await openSealedJSON(vector.privPkcs8, await sealJSON(vector.pub, value)), value);

  // Fresh ephemeral key + IV every time — two seals must differ.
  assert.notEqual(await seal(vector.pub, "same"), await seal(vector.pub, "same"));
});

test("sealed blobs carry a 65-byte uncompressed point up front", () => {
  const buf = b64urlToBytes(vector.sealed);
  assert.equal(buf[0], 0x04, "uncompressed EC point marker");
  assert.ok(buf.length > 65 + 12 + 16, "ephPub + iv + ct + tag");
});

test("client decrypts listing and detail fields", async (t) => {
  const subj = await sealJSON(vector.pub, { subject: "Hammer time" });
  const prev = await sealJSON(vector.pub, { text: "when do you open on Saturday" });
  const name = await sealJSON(vector.pub, { name: "Maria Garcia" });
  const body = await sealJSON(vector.pub, { text: "plain body", html: "<p>hi</p>" });

  const server = http.createServer((req, res) => {
    if (req.headers.authorization !== "Bearer tok-123") {
      res.writeHead(401).end();
      return;
    }
    res.setHeader("Content-Type", "application/json");
    const { pathname } = new URL(req.url, "http://stub");
    if (pathname === "/api/conversations") {
      res.end(JSON.stringify({ conversations: [{
        id: 7, status: "open", subject_sealed: subj, preview_sealed: prev,
        contact: { id: 3, email: "maria@example.com", name_sealed: name },
      }] }));
    } else if (pathname === "/api/conversations/7") {
      res.end(JSON.stringify({
        conversation: { id: 7, subject_sealed: subj },
        messages: [{ id: 1, sealed: body }],
        comments: [{ id: 2, sealed: "not-a-real-blob" }],
        contacts: { 3: { id: 3, email: "maria@example.com", name_sealed: name } },
      }));
    } else {
      res.writeHead(404).end();
    }
  });
  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  t.after(() => server.close());

  const client = new JellyClient(`http://127.0.0.1:${server.address().port}`, "tok-123", vector.privPkcs8);
  const convs = await client.conversations();
  assert.equal(convs[0].subject, "Hammer time");
  assert.equal(convs[0].preview, "when do you open on Saturday");
  assert.equal(convs[0].contact.name, "Maria Garcia");

  const detail = await client.conversation(7);
  assert.equal(detail.conversation.subject, "Hammer time");
  assert.equal(detail.messages[0].body.text, "plain body");
  assert.equal(detail.comments[0].body, null, "undecryptable blobs must become null, not junk");
  assert.equal(detail.contacts["3"].name, "Maria Garcia");
});
