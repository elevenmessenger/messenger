// 🤖 ops carloku deploy (deploy/ops-carloku.sh) for an app with no web address,
// against stub carlos and git. Nothing real is touched. What this pins: every
// sidecar has to be running the new release and connected to its space, and
// anything short of that, or nothing to check at all, is a failure.
import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { spawnSync } from "node:child_process";

const NEW = "abc12345", OLD = "0d3b1fe0";
const line = (who, text) => `2026-12-25 09:00:00 [${who}] james.eleven-bots.bdr.sidecar.internal  ${text}`;
const stopped = line("platform", "worker exited: signal: terminated") + "\n" + line("platform", "sidecar restarted");
const build = (v) => line("app", `2026/12/25 09:00:00 bot run: build ${v}`);
const connected = line("app", "2026/12/25 09:00:01 [Eleven] connected to https://james.11ch.at");
const running = (v) => [stopped, build(v), connected].join("\n");

const CARLOS = `#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/calls"
case "$1 $2" in
  "releases "*) echo "VERSION LABEL"; echo "${NEW} x" ;;
  "routes "*) echo "HOST REGION KIND"; echo "no routes for proving-bots on this deployment's box" ;;
  "sidecars ls") [ ! -f "$STUB_DIR/ls-fails" ] || exit 1; echo "NAME REGION CHANNEL"; for f in "$STUB_DIR"/logs/*; do [ ! -f "$f" ] || echo "$(basename "$f") fleet edge"; done ;;
  "sidecars logs") for name; do :; done; cat "$STUB_DIR/logs/$name" ;;
esac`;
const GIT = `#!/usr/bin/env bash
case "$*" in *rev-parse*) echo ${NEW} ;; *log*) echo "a commit" ;; esac`;

function deploy(logs, { args = [], lsFails } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "ops-deploy-"));
  try {
    mkdirSync(join(dir, "logs"));
    for (const [name, text] of Object.entries(logs)) writeFileSync(join(dir, "logs", name), text + "\n");
    if (lsFails) writeFileSync(join(dir, "ls-fails"), "");
    writeFileSync(join(dir, "carlos"), CARLOS, { mode: 0o755 });
    writeFileSync(join(dir, "git"), GIT, { mode: 0o755 });
    const r = spawnSync("bash", [resolve("deploy/ops-carloku.sh"), "deploy", "proving-bots", ...args], {
      encoding: "utf8",
      env: { ...process.env, PATH: dir + ":" + process.env.PATH, STUB_DIR: dir, CARLOS: "carlos", CARLOKU_SIDECAR_WAIT: "0", CARLOKU_SIDECAR_POLL: "0" },
    });
    assert.match(readFileSync(join(dir, "calls"), "utf8"), /^promote /m);
    return { status: r.status, out: r.stdout + r.stderr };
  } finally { rmSync(dir, { recursive: true, force: true }); }
}

test("every sidecar on the new release and connected: done", () => {
  const { status, out } = deploy({ james: running(NEW), team: [running(OLD), running(NEW)].join("\n") });
  assert.equal(status, 0, out);
  assert.match(out, /james — running abc12345/);
  assert.match(out, /team — running abc12345/);
});

for (const [what, log, says] of [
  ["still on the old release", running(OLD), /team — NOT running abc12345 \(its log says 0d3b1fe0\)/],
  ["on a release from before the build was logged", [stopped, connected].join("\n"), /team — NOT running abc12345 \(its log says no build\)/],
  ["started, but not connected", [stopped, build(NEW)].join("\n"), /team — NOT running/],
  ["stopped since", [running(NEW), line("platform", "worker exited: exit status 1")].join("\n"), /team — NOT running/],
  ["back on an older one after an undo", [running(NEW), stopped, connected].join("\n"), /team — NOT running/],
  ["no log at all", "", /team — NOT running/],
]) {
  test("one sidecar " + what + ": it fails, and names it", () => {
    const { status, out } = deploy({ james: running(NEW), team: log });
    assert.equal(status, 1, out);
    assert.match(out, says);
    assert.match(out, /james — running abc12345/, "the others are still checked");
    assert.match(out, /carlos rollback/);
  });
}

test("nothing to check, or a list that can't be read, is a failure", () => {
  let r = deploy({});
  assert.equal(r.status, 1);
  assert.match(r.out, /no instance routes or sidecars found/);
  r = deploy({ james: running(NEW) }, { lsFails: true });
  assert.equal(r.status, 1);
  assert.match(r.out, /couldn't be listed/);
});

test("a brand-new app with nothing running yet says so, and isn't a failure", () => {
  const r = deploy({}, { args: ["--no-instance-yet"] });
  assert.equal(r.status, 0, r.out);
  assert.match(r.out, /nothing was checked running/);
});
