// 🤖 ops spaceadmin (deploy/ops-spaceadmin.sh) against a stub carlos and a stub
// go. Nothing real is touched. What this pins: the link's secret is printed to
// the operator and never put on a command line; the space is told only the id
// and the hash; no link is shown when the space didn't register it; and
// nothing at all runs in a dry run or inside an agent shell.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

const SECRET = 'THELINKSECRET0123456', ID = '-id0123456789', HASH = 'abcdef0123456789';
const HOST = 'x.example.com';

function rig(t) {
  const dir = mkdtempSync(join(tmpdir(), 'ops-spaceadmin-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  const log = join(dir, 'argv.log');
  const stub = (name, body) => writeFileSync(join(dir, name), `#!/bin/sh\necho "${name} $*" >> "${log}"\n${body}\n`, { mode: 0o755 });
  stub('carlos', 'echo registered\nexit "${STUB_EXIT:-0}"');
  // `go build -o <path> …` leaves a stub lchat there.
  stub('go', `cp "${dir}/lchat" "$3"`);
  stub('lchat', `echo "${SECRET} ${ID} ${HASH}"`);
  const run = (args, env = {}) => spawnSync('bash', [resolve('deploy/ops-spaceadmin.sh'), ...args], {
    encoding: 'utf8',
    env: { ...process.env, PATH: dir + ':' + process.env.PATH, CARLOS: 'carlos', CLAUDECODE: '', LCHAT_SPACEADMIN_TEST: '1', ...env },
  });
  return { run, ran: () => (existsSync(log) ? readFileSync(log, 'utf8') : '') };
}

test('the link is printed, and the space is told only the id and the hash', (t) => {
  const { run, ran } = rig(t);
  const r = run(['link', HOST, '--apply']);
  assert.equal(r.status, 0, r.stderr);
  assert.match(r.stdout, new RegExp(`https://${HOST}/join/setup#${SECRET}\\n`));
  assert.match(ran(), new RegExp(`carlos run .*--instance ${HOST} .*-- admin-invite add -id=${ID} -claim-hash=${HASH}\\n`));
  assert.ok(!ran().includes(SECRET), 'the secret reached a command line');
});

test('no link is shown when the space did not register it', (t) => {
  const { run } = rig(t);
  const r = run(['link', HOST, '--apply'], { STUB_EXIT: '1' });
  assert.equal(r.status, 1);
  assert.ok(!(r.stdout + r.stderr).includes(SECRET));
  assert.match(r.stderr, /nothing to open/);
});

test('a dry run, an agent shell and a bad address run nothing', (t) => {
  const { run, ran } = rig(t);
  assert.match(run(['link', HOST]).stdout, /Dry run/);
  const agent = run(['link', HOST, '--apply'], { CLAUDECODE: '1', LCHAT_SPACEADMIN_TEST: '' });
  assert.equal(agent.status, 1);
  assert.match(agent.stderr, /agent shell/);
  const piped = run(['link', HOST, '--apply'], { LCHAT_SPACEADMIN_TEST: '' });
  assert.match(piped.stderr, /own terminal/);
  for (const bad of ['https://x.example.com', 'nodots', '-x.example.com', 'x.example.com;true']) {
    assert.notEqual(run(['link', bad, '--apply']).status, 0, bad);
  }
  assert.equal(ran(), '');
});
