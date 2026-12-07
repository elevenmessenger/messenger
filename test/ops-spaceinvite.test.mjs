// 🤖 ops spaceinvite (deploy/ops-spaceinvite.sh) against stub bw / ssh / curl /
// go / openssl / sleep, plus a jq wrapper that logs its argv before running the
// real jq. Nothing real is touched. What this pins: the key never reaches a
// command line or the verb's output; the vault note is written BEFORE the box
// is installed and the box is installed from the note; a key already present
// isn't re-minted; a home that doesn't come up is rolled back (note and box);
// mint hands the key to `home space-invite` through its environment only; and
// the build/own-terminal guards refuse before anything moves.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync, execFileSync } from 'node:child_process';

const SECRET = 'SPACEINVITEKEYSECRET0123456789abcdef0123ab=';
const ORIGINAL = 'LCHAT_HOME_ORIGIN=https://home.elevenmessenger.com\nLCHAT_CLOUD_TOKEN=cloudtok\n# a comment the operator wrote';
const realJq = execFileSync('sh', ['-c', 'command -v jq'], { encoding: 'utf8' }).trim();

const PRELUDE = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);const all=argv.join(' ');
const log=(cmd)=>fs.appendFileSync(path.join(D,'argv.log'),JSON.stringify({cmd,argv})+'\\n');
const stdin=()=>{try{return fs.readFileSync(0,'utf8')}catch{return ''}};
const st=(f,v)=>{const p=path.join(D,f);if(v===undefined)return fs.existsSync(p)?fs.readFileSync(p,'utf8'):'';fs.writeFileSync(p,v)};
const seq=(e)=>fs.appendFileSync(path.join(D,'seq.log'),e+'\\n');
`;

const STUBS = {
  bw: `log('bw');
const a=argv[0];
if(a==='status'){console.log(JSON.stringify({status:'unlocked'}))}
else if(a==='sync'){}
else if(a==='list'){const q=argv[argv.indexOf('--search')+1];
  const items=q==='home.env'?[{id:'h1',name:'home.env'}].concat(process.env.STUB_DUP?[{id:'h2',name:'home.env'}]:[]):[];
  console.log(JSON.stringify(items))}
else if(a==='get'){if(argv[2]==='h1')console.log(JSON.stringify({id:'h1',name:'home.env',type:2,notes:st('note')}));else process.exit(1)}
else if(a==='encode'){process.stdout.write(Buffer.from(stdin()).toString('base64'))}
else if(a==='edit'){const item=JSON.parse(Buffer.from(stdin(),'base64').toString());st('note',item.notes);seq('bw-edit');console.log(JSON.stringify(item))}
else process.exit(3);
`,
  // ops-carloku-service.sh env home --apply: writes the bundle from the note.
  service: `log('service');if(process.env.STUB_BUNDLE_FAIL)process.exit(1);st('box',st('note'));seq('bundle')`,
  carlos: `log('carlos');
if(argv[0]==='restart'){st('restarted','1');seq('restart')}
else if(argv[0]==='secrets'&&argv[1]==='unset'){st('box',st('box').split('\\n').filter(l=>!l.startsWith(argv[argv.length-1]+'=')).join('\\n'));seq('unset')}
else process.exit(4);
`,
  curl: `log('curl');const url=argv.find(x=>x.startsWith('http'))||'';
const w=argv.includes('-w');
if(url.endsWith('/api/space-invites/ops-probe.x')){
  if(process.env.STUB_HOME_ABSENT){process.stdout.write('404 page not found'+(w?'\\n404':''));process.exit(0)}
  const on=process.env.STUB_ALREADY_LIVE||(!process.env.STUB_HOME_BROKEN&&st('restarted')&&/^LCHAT_HOME_SPACE_INVITE_KEY=./m.test(st('box')));
  process.stdout.write(JSON.stringify({ok:false,reason:on?'invalid':'unavailable'})+(w?'\\n200':''))}
else process.exit(7);
`,
  go: `log('go');st('gokey',process.env.LCHAT_HOME_SPACE_INVITE_KEY||'');console.log('https://home.elevenmessenger.com/s/AAAA.BBBB'+(argv.includes('-for')?'#'+argv[argv.indexOf('-for')+1]:''));`,
  openssl: `log('openssl');console.log(process.env.STUB_KEY||'${SECRET}');`,
  sleep: `log('sleep');`,
  jq: `log('jq');const r=require('child_process').spawnSync(process.env.REAL_JQ,argv,{input:stdin(),env:process.env});
process.stdout.write(r.stdout||'');process.stderr.write(r.stderr||'');process.exit(r.status??1);`,
};

function rig(extra = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'spaceinvite-ops-'));
  for (const [name, body] of Object.entries(STUBS)) writeFileSync(join(dir, name), PRELUDE + body, { mode: 0o755 });
  writeFileSync(join(dir, 'note'), extra.note ?? ORIGINAL);
  const env = { ...process.env, PATH: dir + ':' + process.env.PATH, HOME: dir, STUB_DIR: dir,
    REAL_JQ: realJq, LCHAT_SPACEINVITE_TEST: '1', CLAUDECODE: '', BW_SESSION: '',
    LCHAT_SPACEINVITE_SERVICE_SH: join(dir, 'service') };
  delete extra.note;
  const run = (args, more = {}) => spawnSync('sh', [resolve('deploy/ops-spaceinvite.sh'), ...args],
    { encoding: 'utf8', env: { ...env, ...extra, ...more } });
  const read = (f) => (existsSync(join(dir, f)) ? readFileSync(join(dir, f), 'utf8') : '');
  const seq = () => read('seq.log').split('\n').filter(Boolean);
  const leakFree = (r, secret = SECRET) => {
    const seen = read('argv.log') + r.stdout + r.stderr;
    assert.ok(!seen.includes(secret), 'the key leaked to a command line or output');
  };
  return { dir, run, read, seq, leakFree, done: () => rmSync(dir, { recursive: true, force: true }) };
}

test('configure: new key into the vault first, box installed from the vault, restart, confirmed', () => {
  const r = rig();
  try {
    const res = r.run(['configure']);
    assert.equal(res.status, 0, res.stderr);
    r.leakFree(res);
    const note = r.read('note');
    for (const line of ORIGINAL.split('\n')) assert.ok(note.includes(line), 'kept: ' + line);
    assert.match(note, new RegExp('^LCHAT_HOME_SPACE_INVITE_KEY=' + SECRET.replace(/[+=]/g, '\\$&') + '$', 'm'));
    assert.equal(r.read('box').trim(), note.trim(), 'the bundle is written from exactly what the vault holds');
    assert.deepEqual(r.seq(), ['bw-edit', 'bundle', 'restart']);
    assert.match(res.stdout, /accepts space invites/);
  } finally { r.done(); }
});

test('configure is idempotent: a key present and live means nothing written, nothing installed', () => {
  const r = rig({ note: ORIGINAL + '\nLCHAT_HOME_SPACE_INVITE_KEY=existing', STUB_ALREADY_LIVE: '1' });
  try {
    const res = r.run(['configure']);
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /nothing to do/);
    assert.deepEqual(r.seq(), []);
  } finally { r.done(); }
});

test('--rotate replaces the key, exactly one line of it', () => {
  const r = rig({ note: ORIGINAL + '\nLCHAT_HOME_SPACE_INVITE_KEY=oldkey', STUB_ALREADY_LIVE: '1' });
  try {
    const res = r.run(['configure', '--rotate']);
    assert.equal(res.status, 0, res.stderr);
    r.leakFree(res);
    const note = r.read('note');
    assert.ok(!note.includes('oldkey'));
    assert.equal((note.match(/^LCHAT_HOME_SPACE_INVITE_KEY=/gm) || []).length, 1);
  } finally { r.done(); }
});

test('a home that does not come up rolls back the note and the bundle', () => {
  const r = rig({ STUB_HOME_BROKEN: '1' });
  try {
    const res = r.run(['configure']);
    assert.notEqual(res.status, 0);
    r.leakFree(res);
    assert.equal(r.read('note'), ORIGINAL);
    assert.equal(r.read('box').trim(), ORIGINAL);
    assert.ok(r.seq().includes('unset'), 'a key this run added is unset from the bundle');
    assert.match(res.stderr, /rolling back/);
  } finally { r.done(); }
});

test('guards refuse before anything moves', () => {
  const cases = [
    [{ STUB_HOME_ABSENT: '1' }, /predates space invites/],
    [{ note: 'LCHAT_CLOUD_TOKEN=x' }, /no LCHAT_HOME_ORIGIN/],
    [{ STUB_DUP: '1' }, /trash the stale copy/],
    [{ LCHAT_SPACEINVITE_TEST: '' }, /terminal/],
    [{ LCHAT_SPACEINVITE_TEST: '', CLAUDECODE: '1' }, /agent shell/],
  ];
  for (const [extra, msg] of cases) {
    const r = rig({ ...extra });
    try {
      const res = r.run(['configure']);
      assert.notEqual(res.status, 0, JSON.stringify(extra));
      assert.match(res.stderr, msg);
      assert.deepEqual(r.seq(), [], JSON.stringify(extra));
    } finally { r.done(); }
  }
});

test('mint hands the key to home space-invite through its environment only', () => {
  const r = rig({ note: ORIGINAL + '\nLCHAT_HOME_SPACE_INVITE_KEY=' + SECRET, STUB_ALREADY_LIVE: '1' });
  try {
    const res = r.run(['mint', 'Maya', '--days', '7']);
    assert.equal(res.status, 0, res.stderr);
    r.leakFree(res);
    assert.equal(r.read('gokey'), SECRET);
    assert.match(res.stdout, /\/s\/AAAA\.BBBB#Maya/);
    const goCall = r.read('argv.log').split('\n').filter(Boolean).map((l) => JSON.parse(l)).find((c) => c.cmd === 'go');
    assert.deepEqual(goCall.argv.slice(0, 4), ['run', './home', 'space-invite', '-days']);
    assert.ok(goCall.argv.includes('7'));
  } finally { r.done(); }
});

test('mint --uses mints a shared link and passes the count to home space-invite', () => {
  const r = rig({ note: ORIGINAL + '\nLCHAT_HOME_SPACE_INVITE_KEY=' + SECRET, STUB_ALREADY_LIVE: '1' });
  try {
    const res = r.run(['mint', '--uses', '20']);
    assert.equal(res.status, 0, res.stderr);
    r.leakFree(res);
    const goCall = r.read('argv.log').split('\n').filter(Boolean).map((l) => JSON.parse(l)).find((c) => c.cmd === 'go');
    const i = goCall.argv.indexOf('-uses');
    assert.ok(i > 0 && goCall.argv[i + 1] === '20', JSON.stringify(goCall.argv));
    assert.ok(!goCall.argv.includes('-for'));
  } finally { r.done(); }
});

test('mint refuses while home does not accept invites, and on bad days', () => {
  for (const [args, extra, msg] of [
    [['mint'], {}, /doesn't accept space invites/],
    [['mint', '--days', '200'], { STUB_ALREADY_LIVE: '1' }, /1–90/],
    [['mint', '--uses', '51'], { STUB_ALREADY_LIVE: '1' }, /1–50/],
    [['mint', 'Maya', '--uses', '5'], { STUB_ALREADY_LIVE: '1' }, /greets nobody by name/],
  ]) {
    const r = rig({ note: ORIGINAL + '\nLCHAT_HOME_SPACE_INVITE_KEY=' + SECRET, ...extra });
    try {
      const res = r.run(args);
      assert.notEqual(res.status, 0);
      assert.match(res.stderr, msg);
      assert.equal(r.read('gokey'), '');
    } finally { r.done(); }
  }
});

test('status reports on/off/absent', () => {
  for (const [extra, msg] of [[{}, /space invites OFF/], [{ STUB_ALREADY_LIVE: '1' }, /space invites ON/], [{ STUB_HOME_ABSENT: '1' }, /predates/]]) {
    const r = rig(extra);
    try {
      const res = r.run(['status']);
      assert.equal(res.status, 0, res.stderr);
      assert.match(res.stdout, msg);
    } finally { r.done(); }
  }
});
