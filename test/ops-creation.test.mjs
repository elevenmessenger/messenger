// 🤖 ops creation (deploy/ops-creation.sh) against a stub ssh that plays the
// box's lchat-svc. What this pins: a dry run never writes; pause disables AND
// stops controld (so a reboot can't reopen creation); resume undoes exactly
// that; only the allowlisted lchat-svc is ever invoked; and a unit that
// doesn't reach the wanted state fails the verb.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

const SSH = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);const box=argv[0];const cmd=argv.slice(1).join(' ');
fs.appendFileSync(path.join(D,'calls'),box+' '+cmd+'\\n');
const st=path.join(D,'state');const cur=fs.existsSync(st)?fs.readFileSync(st,'utf8'):'active enabled';
const [a,e]=cur.split(' ');
if(cmd.endsWith('is-active lchat-control')){console.log(a);process.exit(a==='active'?0:3)}
if(cmd.endsWith('is-enabled lchat-control')){console.log(e);process.exit(e==='enabled'?0:1)}
if(process.env.STUB_STUCK)process.exit(0);
if(cmd.includes('lchat-svc disable --now lchat-control')){fs.writeFileSync(st,'inactive disabled');process.exit(0)}
if(cmd.includes('lchat-svc enable --now lchat-control')){fs.writeFileSync(st,'active enabled');process.exit(0)}
process.exit(9);
`;

function rig() {
  const dir = mkdtempSync(join(tmpdir(), 'ops-creation-'));
  writeFileSync(join(dir, 'ssh'), SSH, { mode: 0o755 });
  const run = (args, extra = {}) => spawnSync('bash', [resolve('deploy/ops-creation.sh'), ...args], {
    encoding: 'utf8', env: { ...process.env, PATH: dir + ':' + process.env.PATH, STUB_DIR: dir, ...extra },
  });
  const calls = () => { try { return readFileSync(join(dir, 'calls'), 'utf8'); } catch { return ''; } };
  return { dir, run, calls };
}

test('dry run reports and writes nothing', () => {
  const { dir, run, calls } = rig();
  try {
    const r = run(['pause']);
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /creation is OPEN/);
    assert.match(r.stdout, /would run on elevenbox: .*lchat-svc disable --now lchat-control/);
    assert.ok(!/disable|enable --now/.test(calls()), calls());
    assert.ok(calls().split('\n').filter(Boolean).every((l) => l.startsWith('elevenbox sudo -n /usr/local/sbin/lchat-svc ')));
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('pause disables and stops controld; resume restores it', () => {
  const { dir, run, calls } = rig();
  try {
    let r = run(['pause', '--apply']);
    assert.equal(r.status, 0, r.stderr);
    assert.match(calls(), /lchat-svc disable --now lchat-control/);
    assert.match(r.stdout, /creation is PAUSED \(lchat-control inactive, disabled\)/);
    r = run(['status']);
    assert.match(r.stdout, /PAUSED/);
    r = run(['resume', '--apply', '--box', 'otherbox']);
    assert.equal(r.status, 0, r.stderr);
    assert.match(calls(), /otherbox sudo -n \/usr\/local\/sbin\/lchat-svc enable --now lchat-control/);
    assert.match(r.stdout, /creation is OPEN \(lchat-control active, enabled\)/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('a unit that does not stop fails the verb; bad args are refused', () => {
  const { dir, run } = rig();
  try {
    const r = run(['pause', '--apply'], { STUB_STUCK: '1' });
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /expected inactive/);
    assert.notEqual(run(['open']).status, 0);
    assert.notEqual(run(['pause', '--force']).status, 0);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
