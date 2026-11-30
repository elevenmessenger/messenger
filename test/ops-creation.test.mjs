// 🤖 ops creation (deploy/ops-creation.sh) against a stub ssh that plays the
// box's lchat-svc. What this pins: a dry run never writes; pause disables AND
// stops controld (so a reboot can't reopen creation); resume undoes exactly
// that; only the allowlisted lchat-svc is ever invoked; and a unit that
// doesn't reach the wanted state fails the verb. 🤖 Once the public name is
// served by Carloku (the edge's x-carlos-version header), the switch is the
// LCHAT_CLOUD_CREATION_PAUSED line in eleven-cloud's `cloud` bundle: a plain
// carlos env set/unset, no SSH, read back after the write.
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
// The journal read behind "does cloud create on Carloku?": not on this box.
if(cmd.includes('journalctl')){console.log('0');process.exit(0)}
if(process.env.STUB_STUCK)process.exit(0);
if(cmd.includes('lchat-svc disable --now lchat-control')){fs.writeFileSync(st,'inactive disabled');process.exit(0)}
if(cmd.includes('lchat-svc enable --now lchat-control')){fs.writeFileSync(st,'active enabled');process.exit(0)}
process.exit(9);
`;

// curl: the public name answers from Carloku only when STUB_CARLOKU is set.
const CURL = `#!/usr/bin/env node
if(process.env.STUB_CARLOKU&&process.argv.includes('-D'))console.log('x-carlos-version: abc1234');
console.log('ok abc1234');
`;
// carlos: plays the eleven-cloud bundle, its state in a file.
const CARLOS = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);fs.appendFileSync(path.join(D,'carlos.log'),argv.join(' ')+'\\n');
const st=path.join(D,'paused');
if(argv[0]==='env'&&argv[1]==='list'){console.log('KEY VALUE');console.log('LCHAT_SERVICE cloud');if(fs.existsSync(st))console.log('LCHAT_CLOUD_CREATION_PAUSED 1');process.exit(0)}
if(argv[0]==='env'&&argv[1]==='set'&&argv.includes('LCHAT_CLOUD_CREATION_PAUSED=1')){fs.writeFileSync(st,'');process.exit(0)}
if(argv[0]==='env'&&argv[1]==='unset'&&argv.includes('LCHAT_CLOUD_CREATION_PAUSED')){fs.rmSync(st,{force:true});process.exit(0)}
process.exit(9);
`;

function rig() {
  const dir = mkdtempSync(join(tmpdir(), 'ops-creation-'));
  writeFileSync(join(dir, 'ssh'), SSH, { mode: 0o755 });
  writeFileSync(join(dir, 'curl'), CURL, { mode: 0o755 });
  writeFileSync(join(dir, 'carlos'), CARLOS, { mode: 0o755 });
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
    // Writes only ever go through the allowlisted lchat-svc; the one other
    // call is the read of lchat-cloud's own journal.
    assert.ok(calls().split('\n').filter(Boolean).every((l) => l.startsWith('elevenbox sudo -n /usr/local/sbin/lchat-svc ') || l.includes('journalctl')), calls());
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

test('cloud on Carloku: the switch is the app bundle, never the box', () => {
  const { dir, run, calls } = rig();
  const carlos = () => { try { return readFileSync(join(dir, 'carlos.log'), 'utf8'); } catch { return ''; } };
  const env = { STUB_CARLOKU: '1' };
  try {
    let r = run(['status'], env);
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /on Carloku \(eleven-cloud\): space creation is OPEN/);
    r = run(['pause'], env);
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /would run: carlos env set --account eleven --app eleven-cloud --no-prompt --environment cloud LCHAT_CLOUD_CREATION_PAUSED=1/);
    assert.ok(!/ set | unset /.test(carlos()), 'a dry run writes nothing');
    r = run(['pause', '--apply'], env);
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /space creation is PAUSED \(bundle 'cloud'/);
    assert.match(run(['status'], env).stdout, /PAUSED/);
    r = run(['resume', '--apply'], env);
    assert.equal(r.status, 0, r.stderr);
    assert.match(carlos(), /env unset --account eleven --app eleven-cloud --no-prompt --environment cloud LCHAT_CLOUD_CREATION_PAUSED/);
    assert.match(r.stdout, /space creation is OPEN/);
    assert.equal(calls(), '', 'no SSH to any box');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
