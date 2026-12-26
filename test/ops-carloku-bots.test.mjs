// 🤖 ops carloku bots-limit (deploy/ops-carloku.sh), against a stub carlos.
// Nothing real is touched. What this pins: the app's whole policy is given each
// time, with a limit that isn't Carloku's hour; and a dry run, an app that isn't
// a bots app, or a list that can't be read changes nothing.
import test from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { spawnSync } from "node:child_process";

const CARLOS = `#!/usr/bin/env bash
echo "$*" >> "$STUB_DIR/calls"
case "$1 $2" in
  "sidecars ls") [ -z "$LS_FAILS" ] || exit 1; echo "NAME REGION CHANNEL"; for b in $BOTS; do echo "$b fleet edge"; done ;;
esac`;

function limit(args, env = {}) {
  const dir = mkdtempSync(join(tmpdir(), "ops-bots-"));
  try {
    writeFileSync(join(dir, "carlos"), CARLOS, { mode: 0o755 });
    const r = spawnSync("bash", [resolve("deploy/ops-carloku.sh"), "bots-limit", ...args], {
      encoding: "utf8",
      env: { ...process.env, PATH: dir + ":" + process.env.PATH, STUB_DIR: dir, CARLOS: "carlos", BOTS: "one two", LS_FAILS: "", ...env },
    });
    const calls = existsSync(join(dir, "calls")) ? readFileSync(join(dir, "calls"), "utf8") : "";
    return { status: r.status, out: r.stdout + r.stderr, set: calls.split("\n").filter((c) => c.startsWith("sidecars enable")) };
  } finally { rmSync(dir, { recursive: true, force: true }); }
}

test("--apply gives the whole policy, with a day", () => {
  const { status, out, set } = limit(["--apply"]);
  assert.equal(status, 0, out);
  assert.deepEqual(set, ["sidecars enable -account eleven -app eleven-bots -args bot run -no-hibernate -max-run 24h -channel edge"]);
  assert.match(out, /Undo: .*-max-run 1h/);
});

test("anything short of that changes nothing", () => {
  const dry = limit([]);
  assert.equal(dry.status, 0);
  assert.match(dry.out, /would ask Carloku to let eleven-bots's bots \(one two\) run up to 24h[\s\S]*Dry run/);
  assert.deepEqual(dry.set, []);
  for (const [args, env, says] of [
    [["eleven", "--apply"], {}, /isn't a bots app/],
    [["--apply"], { LS_FAILS: "1" }, /can't list/],
    [["--apply"], { BOTS: "" }, /has no bots/],
  ]) {
    const r = limit(args, env);
    assert.equal(r.status, 1, r.out);
    assert.match(r.out, says);
    assert.deepEqual(r.set, []);
  }
});
