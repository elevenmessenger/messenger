// 🤖 ops homesupport (deploy/ops-homesupport.sh) against stub bw / curl /
// carlos / openssl / sleep and the ops-carloku-service verb. Nothing real is
// touched. What this pins: the support key never reaches a command line or
// the verb's output; home.env gets the key's SHA-256 and never the key; the
// key's own note is written before home's env; `account` sends the key on
// curl's stdin and prints a readable summary; and the own-terminal guard
// refuses inside an agent shell before anything moves.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, rmSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync, execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';

const KEY = 'SUPPORTKEYSECRET-0123456789abcdefABCDEF_xyz';
const HOME_ENV = 'LCHAT_HOME_ORIGIN=https://home.elevenmessenger.com\nLCHAT_CLOUD_TOKEN=cloudtok';
const realJq = execFileSync('sh', ['-c', 'command -v jq'], { encoding: 'utf8' }).trim();
const realOpenssl = execFileSync('sh', ['-c', 'command -v openssl'], { encoding: 'utf8' }).trim();

const PRELUDE = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);
const log=(cmd)=>fs.appendFileSync(path.join(D,'argv.log'),JSON.stringify({cmd,argv})+'\\n');
const stdin=()=>{try{return fs.readFileSync(0,'utf8')}catch{return ''}};
const st=(f,v)=>{const p=path.join(D,f);if(v===undefined)return fs.existsSync(p)?fs.readFileSync(p,'utf8'):'';fs.writeFileSync(p,v)};
const seq=(e)=>fs.appendFileSync(path.join(D,'seq.log'),e+'\\n');
`;

const STUBS = {
  bw: `log('bw');const a=argv[0];
const items=()=>{const out=[{id:'h1',name:'home.env'}];if(st('keynote')!=='')out.push({id:'k1',name:'home-support.key'});return out};
if(a==='status'){console.log(JSON.stringify({status:'unlocked'}))}
else if(a==='sync'){}
else if(a==='list'){const q=argv[argv.indexOf('--search')+1];console.log(JSON.stringify(items().filter(i=>i.name===q)))}
else if(a==='get'&&argv[1]==='template'){console.log(JSON.stringify({type:1,name:'',notes:'',login:{}}))}
else if(a==='get'){const id=argv[2];if(id==='h1')console.log(JSON.stringify({id,name:'home.env',notes:st('note')}));else if(id==='k1')console.log(JSON.stringify({id,name:'home-support.key',notes:st('keynote')}));else process.exit(1)}
else if(a==='encode'){process.stdout.write(Buffer.from(stdin()).toString('base64'))}
else if(a==='edit'||a==='create'){const item=JSON.parse(Buffer.from(stdin(),'base64').toString());
  if(item.name==='home-support.key'){st('keynote',item.notes);seq('key-note')}else{st('note',item.notes);seq('home-note')}}
else process.exit(3);`,
  service: `log('service');st('box',st('note'));seq('bundle')`,
  carlos: `log('carlos');if(argv[0]==='restart'){st('restarted','1');seq('restart')}else if(argv[0]==='secrets'){seq('unset')}else process.exit(4);`,
  curl: `log('curl');const url=argv.find(x=>x.startsWith('http'))||'';
if(url.endsWith('/ops-probe-x')){const on=process.env.STUB_ON||(st('restarted')&&/^LCHAT_HOME_SUPPORT_KEY_SHA256=[0-9a-f]{64}$/m.test(st('box')));process.stdout.write(on?'401':'404');process.exit(0)}
const hdr=stdin();st('hdr',hdr);
const sum={account:'acct123456',exists:true,blob:true,blob_versions:2,keys:{readable:true,devices:2,passkeys:1,passkeys_live:0,phrase:false,unknown:0},anchors:{siwa:1},signed_in:1,newest_seen:1766000000,approvals_live:0,devices_only:true,nothing_unlocks:false};
process.stdout.write(JSON.stringify(sum)+'\\n200');`,
  openssl: `log('openssl');if(argv[0]==='rand'){console.log(process.env.STUB_KEY)}else{const r=require('child_process').spawnSync(process.env.REAL_OPENSSL,argv,{input:stdin()});process.stdout.write(r.stdout)}`,
  sleep: `log('sleep');`,
  jq: `log('jq');const r=require('child_process').spawnSync(process.env.REAL_JQ,argv,{input:stdin(),env:process.env});process.stdout.write(r.stdout);process.stderr.write(r.stderr);process.exit(r.status);`,
};

function rig() {
  const dir = mkdtempSync(join(tmpdir(), 'ops-homesupport-'));
  for (const [name, body] of Object.entries(STUBS)) {
    writeFileSync(join(dir, name), PRELUDE + body, { mode: 0o755 });
  }
  writeFileSync(join(dir, 'note'), HOME_ENV);
  writeFileSync(join(dir, 'keynote'), '');
  return dir;
}

function run(dir, args, env = {}) {
  return spawnSync('sh', [resolve('deploy/ops-homesupport.sh'), ...args], {
    encoding: 'utf8',
    env: {
      PATH: `${dir}:${process.env.PATH}`, STUB_DIR: dir, REAL_JQ: realJq, REAL_OPENSSL: realOpenssl,
      STUB_KEY: KEY, LCHAT_HOMESUPPORT_TEST: '1', LCHAT_HOMESUPPORT_SERVICE_SH: join(dir, 'service'),
      LCHAT_HOMESUPPORT_HOME_URL: 'https://home.example', ...env,
    },
  });
}

const argvLog = (dir) => existsSync(join(dir, 'argv.log')) ? readFileSync(join(dir, 'argv.log'), 'utf8') : '';

test('configure: key note first, home.env gets only the hash, no key on argv or output', () => {
  const dir = rig();
  try {
    const r = run(dir, ['configure']);
    assert.equal(r.status, 0, r.stderr);
    const hash = createHash('sha256').update(KEY).digest('hex');
    assert.equal(readFileSync(join(dir, 'keynote'), 'utf8'), KEY);
    const note = readFileSync(join(dir, 'note'), 'utf8');
    assert.match(note, new RegExp(`^LCHAT_HOME_SUPPORT_KEY_SHA256=${hash}$`, 'm'));
    assert.ok(!note.includes(KEY), 'the key itself never enters home.env');
    assert.match(note, /^LCHAT_HOME_ORIGIN=/m, 'the rest of the env survives');
    const seq = readFileSync(join(dir, 'seq.log'), 'utf8').trim().split('\n');
    assert.deepEqual(seq, ['key-note', 'home-note', 'bundle', 'restart']);
    assert.ok(!argvLog(dir).includes(KEY), 'the key never reaches a command line');
    assert.ok(!(r.stdout + r.stderr).includes(KEY), 'the key is never printed');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('configure again: an existing key is reused, nothing re-minted', () => {
  const dir = rig();
  try {
    assert.equal(run(dir, ['configure']).status, 0);
    const r = run(dir, ['configure'], { STUB_KEY: 'A-DIFFERENT-KEY' });
    assert.equal(r.status, 0, r.stderr);
    assert.match(r.stdout, /already configured/);
    assert.equal(readFileSync(join(dir, 'keynote'), 'utf8'), KEY);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('account: key rides curl stdin, summary is readable, flags devices-only', () => {
  const dir = rig();
  try {
    writeFileSync(join(dir, 'keynote'), KEY);
    const r = run(dir, ['account', 'acct123456'], { STUB_ON: '1' });
    assert.equal(r.status, 0, r.stderr);
    assert.equal(readFileSync(join(dir, 'hdr'), 'utf8').trim(), `Authorization: Bearer ${KEY}`);
    assert.ok(!argvLog(dir).includes(KEY), 'the key never reaches a command line');
    assert.ok(!(r.stdout + r.stderr).includes(KEY), 'the key is never printed');
    assert.match(r.stdout, /Unlocks it: 2 device key\(s\), 0 passkey\(s\) \(1 wrap\(s\)\), phrase: no/);
    assert.match(r.stdout, /Sign-in methods: siwa 1/);
    assert.match(r.stdout, /WARNING: only device keys open it/);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('guards: agent shell refused, bad code refused, before anything moves', () => {
  const dir = rig();
  try {
    let r = run(dir, ['account', 'acct123456'], { LCHAT_HOMESUPPORT_TEST: '', CLAUDECODE: '1' });
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /own-terminal verb/);
    r = run(dir, ['account', 'bad/code']);
    assert.notEqual(r.status, 0);
    assert.match(r.stderr, /letters, digits/);
    assert.ok(!argvLog(dir).includes('"bw"'), 'bw never ran');
  } finally { rmSync(dir, { recursive: true, force: true }); }
});
