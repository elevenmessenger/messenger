// 🤖 The browser suites' servers go away with the test that started them, even
// when it's killed and never gets to clean up.
import test from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { existsSync } from "node:fs";
import { once } from "node:events";
import { serve } from "./testservers.mjs";

const SERVER = `require("http").createServer((q, r) => r.end(String(process.pid))).listen(+process.argv[1], "127.0.0.1")`;
const setup = (port) => ({ args: ["-e", SERVER, String(port)] });
const ask = (url) => fetch(url).then((r) => r.text(), () => "");
async function until(what, read) {
  for (let i = 0; i < 100; i++) { const v = await read(); if (v) return v; await new Promise((r) => setTimeout(r, 50)); }
  assert.fail(what);
}

test("a server can stop and start again, and close removes its folder", async () => {
  const s = await serve(process.execPath, setup);
  const first = await until("it answers", () => ask(s.url));
  await s.stop();
  assert.equal(await ask(s.url), "", "stopped");
  assert.ok(existsSync(s.dir), "its database is kept");
  s.start();
  assert.notEqual(await until("it answers again", () => ask(s.url)), first);
  await s.close();
  assert.equal(await ask(s.url), "", "closed");
  assert.equal(existsSync(s.dir), false);
});

// A test that starts a server, says where, and then ends in the given way.
const CHILD = `
  const { serve } = await import(process.argv[1]);
  const s = await serve(process.execPath, (port) => ({ args: ["-e", process.argv[2], String(port)] }));
  while (!await fetch(s.url).then(() => true, () => false)) await new Promise((r) => setTimeout(r, 50));
  if (process.argv[3] === "stopped") await s.stop();
  process.stdout.write(JSON.stringify([s.url, s.dir]) + "\\n");
  process.stdin.once("data", () => { throw new Error("crashed"); });`;

for (const how of ["SIGKILL", "SIGTERM", "SIGINT", "crash", "stopped"]) {
  test("nothing is left when the test ends by " + how, async () => {
    const child = spawn(process.execPath, ["--input-type=module", "-e", CHILD, new URL("./testservers.mjs", import.meta.url).href, SERVER, how],
      { stdio: ["pipe", "pipe", "ignore"] });
    const [url, dir] = JSON.parse((await once(child.stdout, "data"))[0]);
    assert.ok(existsSync(dir));
    if (how === "crash") child.stdin.write("now\n");
    else child.kill(how === "stopped" ? "SIGKILL" : how);
    await until("its folder is removed", () => !existsSync(dir));
    assert.equal(await ask(url), "", "the server is gone");
  });
}
