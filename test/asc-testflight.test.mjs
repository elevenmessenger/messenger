// 🤖 The testers' "What to Test" is written in every language App Store Connect
// lists for a build. Runs the real script over a made-up Apple: a preloaded
// fetch answers, a throwaway key signs, and nothing leaves this machine.
import test from "node:test";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const SCRIPT = fileURLToPath(new URL("../ios/asc-testflight.mjs", import.meta.url));

function run(locales) {
  const dir = mkdtempSync(join(tmpdir(), "asc-"));
  try {
    const calls = join(dir, "calls");
    writeFileSync(calls, "");
    writeFileSync(join(dir, "notes.md"), "🤖 New in this one.\n");
    writeFileSync(join(dir, "key.p8"), generateKeyPairSync("ec", { namedCurve: "P-256" })
      .privateKey.export({ type: "pkcs8", format: "pem" }));
    writeFileSync(join(dir, "apple.mjs"), `
      import { appendFileSync } from "node:fs";
      const data = (path) => {
        if (path.startsWith("/v1/builds?")) return [{ id: "b", attributes: { processingState: "VALID", usesNonExemptEncryption: false } }];
        if (path.endsWith("/betaBuildLocalizations")) return ${JSON.stringify(locales.map((locale) => ({ id: `id-${locale}`, attributes: { locale } })))};
        if (path.includes("/betaGroups")) return [{ id: "g", attributes: { name: "Internal", hasAccessToAllBuilds: true } }];
        throw new Error("not expected: " + path);
      };
      globalThis.fetch = async (url, { method, body }) => {
        const path = String(url).replace("https://api.appstoreconnect.apple.com", "");
        if (method === "GET") return new Response(JSON.stringify({ data: data(path) }));
        appendFileSync(${JSON.stringify(calls)}, JSON.stringify({ method, path, attributes: JSON.parse(body).data.attributes }) + "\\n");
        return new Response("{}");
      };`);
    execFileSync(process.execPath, ["--import", pathToFileURL(join(dir, "apple.mjs")).href, SCRIPT, "9.9.9", "99"], {
      env: { PATH: process.env.PATH, LCHAT_ASC_KEY_PATH: join(dir, "key.p8"), LCHAT_ASC_KEY_ID: "k",
        LCHAT_ASC_ISSUER_ID: "i", LCHAT_RELEASE_NOTES_MD: join(dir, "notes.md") },
      timeout: 20_000,
    });
    return readFileSync(calls, "utf8").trim().split("\n").map((l) => JSON.parse(l));
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test("both kinds of English are filled in", () => {
  assert.deepEqual(run(["en-GB", "en-US"]), ["en-GB", "en-US"].map((l) => (
    { method: "PATCH", path: `/v1/betaBuildLocalizations/id-${l}`, attributes: { whatsNew: "New in this one." } })));
});

test("a build with only UK English gets both", () => {
  assert.deepEqual(run(["en-GB"]), [
    { method: "PATCH", path: "/v1/betaBuildLocalizations/id-en-GB", attributes: { whatsNew: "New in this one." } },
    { method: "POST", path: "/v1/betaBuildLocalizations", attributes: { locale: "en-US", whatsNew: "New in this one." } },
  ]);
});
