// 🤖 ops homepush (deploy/ops-homepush.sh) against stub bw / ssh / curl / go /
// sleep / carlos and the Carloku bundle verb, plus a jq wrapper that logs its
// argv before running the real jq. Nothing real is touched. What this pins:
// secrets never reach any command line or the verb's own output; the vault
// note is written BEFORE production home's bundle and the bundle is written
// from the note; values aren't re-minted when present; a home that doesn't
// come up is rolled back (note, bundle incl. added keys, token);
// and the relay-readiness + own-terminal guards refuse before anything moves.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync, execFileSync } from 'node:child_process';

const SECRETS = ['RELAYSECRET123', 'VAPIDPRIVSECRET', 'ADMINSECRET999'];
const ORIGINAL = 'LCHAT_HOME_ORIGIN=https://home.elevenmessenger.com\nLCHAT_CLOUD_TOKEN=cloudtok\n# a comment the operator wrote';
const head = execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
const realJq = execFileSync('sh', ['-c', 'command -v jq'], { encoding: 'utf8' }).trim();

// Every stub appends {cmd, argv} to argv.log; state lives in files in `dir`.
const PRELUDE = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);const all=argv.join(' ');
const log=(cmd)=>fs.appendFileSync(path.join(D,'argv.log'),JSON.stringify({cmd,argv})+'\\n');
const stdin=()=>{try{return fs.readFileSync(0,'utf8')}catch{return ''}};
const st=(f,v)=>{const p=path.join(D,f);if(v===undefined)return fs.existsSync(p)?fs.readFileSync(p,'utf8'):'';fs.writeFileSync(p,v)};
const seq=(e)=>fs.appendFileSync(path.join(D,'seq.log'),e+'\\n');
const live=(env)=>!process.env.STUB_HOME_BROKEN&&/^LCHAT_PUSH_RELAY_TOKEN=./m.test(env)&&/^LCHAT_HOME_VAPID_PRIVATE_KEY=./m.test(env);
`;

const STUBS = {
  bw: `log('bw');
const a=argv[0];
if(a==='status'){console.log(JSON.stringify({status:'unlocked'}))}
else if(a==='sync'){}
else if(a==='list'){const q=argv[argv.indexOf('--search')+1];
  const items=q==='home.env'?[{id:'h1',name:'home.env'}].concat(process.env.STUB_DUP?[{id:'h2',name:'home.env'}]:[]):q==='push.env'?[{id:'p1',name:'push.env'}]:[];
  console.log(JSON.stringify(items))}
else if(a==='get'){const id=argv[2];
  if(id==='h1')console.log(JSON.stringify({id:'h1',name:'home.env',type:2,notes:st('note')}));
  else if(id==='p1')console.log(JSON.stringify({id:'p1',name:'push.env',type:2,notes:'LCHAT_APNS_KEY_ID=x\\nLCHAT_ADMIN_TOKEN=ADMINSECRET999\\n'}));
  else process.exit(1)}
else if(a==='encode'){process.stdout.write(Buffer.from(stdin()).toString('base64'))}
else if(a==='edit'){const item=JSON.parse(Buffer.from(stdin(),'base64').toString());st('note',item.notes);seq('bw-edit');console.log(JSON.stringify(item))}
else process.exit(3);
`,
  ssh: `log('ssh');const input=stdin();
if(all.includes('/data/home.env.homepush-prev')){seq(all.includes('mv ')?'dev-restore':'dev-cleanup')}
else if(all.includes('sudo systemctl restart lchat-home')){st('restarted','1');seq('restart')}
else if(all.includes('systemctl is-active')){}
else if(all.includes('InvocationID')){const env=all.includes('sudo journalctl')?st('devbox'):st('box');
  if(process.env.STUB_HOME_BROKEN)console.log('2026/10/26 approval pushes need BOTH LCHAT_PUSH_RELAY_URL and LCHAT_PUSH_RELAY_TOKEN (or neither)');
  else if(st('restarted')&&live(env)){console.log('2026/10/26 approval pushes to the iPhone app via https://push.elevenmessenger.com');console.log('2026/10/26 approval pushes to browsers (Web Push) on')}}
else if(all.includes('awk -F=')){process.stdout.write(process.env.STUB_DEV_NAMES||'')}
else if(all.includes('sudo sh -c')&&/ homepush '[^']*'\s*$/.test(all)){st('devbox',input);st('devdrop',all.match(/ homepush '([^']*)'\s*$/)[1]);seq('dev-merge')}
`,
  curl: `log('curl');const url=argv.find(x=>x.startsWith('http'))||'';
if(argv.includes('-K')){fs.appendFileSync(path.join(D,'curl-config.log'),stdin())}
const w=argv.includes('-w');const out=(b)=>process.stdout.write(b+(w?'\\n200':''));
if(url.endsWith('/healthz')){process.stdout.write('ok '+(process.env.STUB_RELAY_VER||process.env.STUB_HEAD))}
else if(url.endsWith('/api/push/config')){const dev=url.includes('home.dev');const env=dev?st('devbox'):st('box');
  if(process.env.STUB_HOME_ABSENT){process.stdout.write('404 page not found'+(w?'\\n404':''))}
  else out(JSON.stringify(st('restarted')&&live(env)||process.env.STUB_ALREADY_LIVE?{apns:true,web_key:'BPUBLIC'}:{apns:false,web_key:''}))}
else if(url.endsWith('/api/admin/tokens')&&argv.includes('POST')){seq('mint');
  const label=JSON.parse(argv[argv.indexOf('-d')+1]).label;console.log(JSON.stringify({id:'tok-new',label,token:'RELAYSECRET123'}))}
else if(url.endsWith('/api/admin/tokens')){console.log(JSON.stringify({tokens:[{id:'tok-old',label:'home'},{id:'tok-new',label:'home'},{id:'tok-dev-old',label:'home.dev'},{id:'x',label:'test.luan.chat'}]}))}
else if(argv.includes('DELETE')){seq('revoke '+url.split('/').pop());console.log('{"ok":true}')}
else process.exit(7);
`,
  go: `log('go');console.log('LCHAT_HOME_VAPID_PUBLIC_KEY=BPUBLIC');console.log('LCHAT_HOME_VAPID_PRIVATE_KEY=VAPIDPRIVSECRET');`,
  sleep: `log('sleep');`,
  // The Carloku bundle verb: writes "the bundle" from the vault note.
  service: `log('service');if(all==='env home --apply'){st('box',st('note'));seq('bundle')}else process.exit(9);`,
  carlos: `log('carlos');
if(argv[0]==='restart'){st('restarted','1');seq('restart')}
else if(argv[1]==='unset'){seq(argv[0]+'-unset '+argv[argv.length-1])}
else process.exit(9);`,
  jq: `log('jq');const r=require('child_process').spawnSync(process.env.REAL_JQ,argv,{input:stdin(),env:process.env});
process.stdout.write(r.stdout||'');process.stderr.write(r.stderr||'');process.exit(r.status??1);`,
};

function rig(extra = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'homepush-ops-'));
  for (const [name, body] of Object.entries(STUBS)) writeFileSync(join(dir, name), PRELUDE + body, { mode: 0o755 });
  writeFileSync(join(dir, 'note'), extra.note ?? ORIGINAL);
  const env = { ...process.env, PATH: dir + ':' + process.env.PATH, HOME: dir, STUB_DIR: dir, STUB_HEAD: head,
    REAL_JQ: realJq, LCHAT_HOMEPUSH_TEST: '1', CLAUDECODE: '', BW_SESSION: '',
    LCHAT_HOMEPUSH_SERVICE_SH: join(dir, 'service') };
  delete extra.note;
  const run = (args, more = {}) => spawnSync('sh', [resolve('deploy/ops-homepush.sh'), ...args],
    { encoding: 'utf8', env: { ...env, ...extra, ...more } });
  const read = (f) => (existsSync(join(dir, f)) ? readFileSync(join(dir, f), 'utf8') : '');
  const seq = () => read('seq.log').split('\n').filter(Boolean);
  const argvs = () => read('argv.log').split('\n').filter(Boolean).map((l) => JSON.parse(l));
  const leakFree = (r) => {
    const seen = read('argv.log') + r.stdout + r.stderr;
    for (const s of SECRETS) assert.ok(!seen.includes(s), `${s} leaked to a command line or output`);
  };
  return { dir, run, read, seq, argvs, leakFree, done: () => rmSync(dir, { recursive: true, force: true }) };
}

test('production configure: mint, vault first, bundle from vault, restart, verify, retire old token', () => {
  const r = rig();
  try {
    const res = r.run(['configure']);
    assert.equal(res.status, 0, res.stderr);
    r.leakFree(res);
    const note = r.read('note');
    for (const line of ORIGINAL.split('\n')) assert.ok(note.includes(line), 'kept: ' + line);
    assert.match(note, /^LCHAT_PUSH_RELAY_URL=https:\/\/push\.elevenmessenger\.com$/m);
    assert.match(note, /^LCHAT_PUSH_RELAY_TOKEN=RELAYSECRET123$/m);
    assert.match(note, /^LCHAT_HOME_VAPID_PRIVATE_KEY=VAPIDPRIVSECRET$/m);
    assert.equal(r.read('box').trim(), note.trim(), 'the bundle holds exactly what the vault holds');
    const s = r.seq();
    assert.deepEqual(s.slice(0, 4), ['mint', 'bw-edit', 'bundle', 'restart']);
    assert.ok(!r.argvs().some((c) => c.cmd === 'ssh'), 'production needs no SSH');
    assert.ok(s.includes('revoke tok-old'));
    assert.ok(!s.includes('revoke tok-new') && !s.includes('revoke x') && !s.includes('revoke tok-dev-old'));
    assert.ok(r.read('curl-config.log').includes('Bearer ADMINSECRET999'), 'admin token rides curl stdin');
  } finally { r.done(); }
});

test('production configure is idempotent: present + live means nothing minted, nothing installed', () => {
  const r = rig({ note: ORIGINAL + '\nLCHAT_PUSH_RELAY_URL=https://push.elevenmessenger.com\nLCHAT_PUSH_RELAY_TOKEN=t\nLCHAT_HOME_VAPID_PUBLIC_KEY=p\nLCHAT_HOME_VAPID_PRIVATE_KEY=k', STUB_ALREADY_LIVE: '1' });
  try {
    const res = r.run(['configure']);
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /nothing to do/);
    assert.deepEqual(r.seq(), []);
  } finally { r.done(); }
});

test('--rotate re-mints only the relay token and keeps the VAPID pair', () => {
  const r = rig({ note: ORIGINAL + '\nLCHAT_PUSH_RELAY_URL=https://push.elevenmessenger.com\nLCHAT_PUSH_RELAY_TOKEN=oldtok\nLCHAT_HOME_VAPID_PUBLIC_KEY=p\nLCHAT_HOME_VAPID_PRIVATE_KEY=VAPIDPRIVSECRET' });
  try {
    const res = r.run(['configure', '--rotate']);
    assert.equal(res.status, 0, res.stderr);
    r.leakFree(res);
    const note = r.read('note');
    assert.match(note, /^LCHAT_PUSH_RELAY_TOKEN=RELAYSECRET123$/m);
    assert.ok(!note.includes('oldtok'));
    assert.equal((note.match(/^LCHAT_PUSH_RELAY_TOKEN=/gm) || []).length, 1);
    assert.match(note, /^LCHAT_HOME_VAPID_PUBLIC_KEY=p$/m);
    assert.ok(!r.argvs().some((c) => c.cmd === 'go'), 'VAPID not re-minted');
  } finally { r.done(); }
});

test('a home that does not come up rolls back the note, the bundle and the new token', () => {
  const r = rig({ STUB_HOME_BROKEN: '1' });
  try {
    const res = r.run(['configure']);
    assert.notEqual(res.status, 0);
    r.leakFree(res);
    assert.equal(r.read('note'), ORIGINAL);
    assert.equal(r.read('box').trim(), ORIGINAL);
    for (const k of ['env-unset LCHAT_PUSH_RELAY_URL', 'secrets-unset LCHAT_PUSH_RELAY_TOKEN',
      'env-unset LCHAT_HOME_VAPID_PUBLIC_KEY', 'secrets-unset LCHAT_HOME_VAPID_PRIVATE_KEY']) {
      assert.ok(r.seq().includes(k), 'added key unset: ' + k);
    }
    const s = r.seq();
    assert.ok(s.lastIndexOf('bw-edit') < s.lastIndexOf('bundle'), 'note restored before the bundle is rewritten from it');
    assert.ok(r.seq().includes('revoke tok-new'));
    assert.ok(!r.seq().includes('revoke tok-old'), 'old token kept when the switch failed');
  } finally { r.done(); }
});

test('guards refuse before anything moves', () => {
  const cases = [
    [{ STUB_RELAY_VER: 'not-a-known-build' }, /relay is not ready/],
    [{ note: 'LCHAT_CLOUD_TOKEN=x' }, /no LCHAT_HOME_ORIGIN/],
    [{ STUB_DUP: '1' }, /trash the stale copy/],
    [{ STUB_HOME_ABSENT: '1' }, /predates approval pushes/],
    [{ LCHAT_HOMEPUSH_TEST: '' }, /own terminal/],
    [{ LCHAT_HOMEPUSH_TEST: '', CLAUDECODE: '1' }, /agent shell/],
  ];
  for (const [extra, msg] of cases) {
    const r = rig({ ...extra });
    try {
      const res = r.run(['configure']);
      assert.notEqual(res.status, 0, JSON.stringify(extra));
      assert.match(res.stderr, msg);
      assert.ok(!r.seq().some((e) => ['mint', 'bw-edit', 'bundle', 'restart'].includes(e)), JSON.stringify(extra));
    } finally { r.done(); }
  }
});

test('dev configure merges on the box over stdin, labels home.dev, retires the stale dev token', () => {
  const r = rig();
  try {
    const res = r.run(['configure', '--dev']);
    assert.equal(res.status, 0, res.stderr);
    r.leakFree(res);
    assert.match(r.read('devbox'), /^LCHAT_PUSH_RELAY_TOKEN=RELAYSECRET123$/m);
    assert.match(r.read('devbox'), /^LCHAT_HOME_VAPID_PRIVATE_KEY=VAPIDPRIVSECRET$/m);
    assert.equal(r.read('devdrop'), 'LCHAT_HOME_VAPID_PUBLIC_KEY|LCHAT_HOME_VAPID_PRIVATE_KEY|LCHAT_PUSH_RELAY_URL|LCHAT_PUSH_RELAY_TOKEN');
    assert.equal(r.read('note'), ORIGINAL, 'the production note is untouched');
    const s = r.seq();
    assert.deepEqual(s.slice(0, 3), ['mint', 'dev-merge', 'restart']);
    assert.ok(s.includes('revoke tok-dev-old') && !s.includes('revoke tok-old'));
    assert.ok(s.includes('dev-cleanup'));
  } finally { r.done(); }
});

test('status reports names/states only', () => {
  const r = rig();
  try {
    const res = r.run(['status']);
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /prod home .*approval pushes OFF/);
    assert.match(res.stdout, /relay .*includes approval pushes/);
  } finally { r.done(); }
});
