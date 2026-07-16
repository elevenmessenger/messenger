// 🤖 Pins the ECIES wire format across the Go/browser boundary: the committed
// vector in test/interop/seal-vector.json was sealed by crypto.go
// (JELLY_WRITE_VECTOR=1 go test -run TestWriteInteropVector) and must open
// with web/static/crypto.js. If either side drifts — curve, HKDF info, blob
// layout — this fails.
import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { openSealed, sealForPub, b64urlToBytes } from "../web/static/crypto.js";

const vector = JSON.parse(await readFile(new URL("./interop/seal-vector.json", import.meta.url), "utf8"));

test("crypto.js opens a Go-sealed blob", async () => {
  const opened = await openSealed(vector.privPkcs8, vector.sealed);
  assert.deepEqual(opened, JSON.parse(vector.plaintext));
});

test("crypto.js round-trips through its own seal", async () => {
  const obj = { text: "internal note — never plaintext on the wire" };
  const sealed = await sealForPub(vector.pub, obj);
  assert.deepEqual(await openSealed(vector.privPkcs8, sealed), obj);
});

test("sealed blobs carry a 65-byte uncompressed point up front", () => {
  const buf = b64urlToBytes(vector.sealed);
  assert.equal(buf[0], 0x04, "uncompressed EC point marker");
  assert.ok(buf.length > 65 + 12 + 16, "ephPub + iv + ct + tag");
});
