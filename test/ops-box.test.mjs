// 🤖 ops box retire (deploy/ops-box.sh) against stub ssh / aws / curl /
// dnsimple and a simulated box. Nothing real is touched. What this pins:
//   - every privileged box command goes through the sudoers allowlist
//     (sudo -n /usr/local/sbin/lchat-svc …), nothing else is run with sudo;
//   - the order: the collector's last pass before its timer stops, the
//     replicator stopped and its S3 copies checked before the router stops;
//   - a replica behind its database stops the verb with the router still up;
//     an idle database (not written since its newest copy) is fine;
//   - a re-run changes nothing on a finished box (idempotent);
//   - --apply needs --since; a dry run stops nothing;
//   - --dns lists what names the box's address (and CNAMEs onto those names)
//     with the DNSimple token on stdin only, and opens no SSH session;
//   - --ledger-check compares session ids, not bytes.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

const DNSTOK = 'DNSIMPLETOKENsecret987';
const IP = '89.167.122.227';
const SINCE = '2026-12-01T21:42:00Z';
const at = (iso) => Math.floor(Date.parse(iso) / 1000);

const BOX = {
  units: {
    'lchat-ssh-ledger.service': ['inactive', 'static'],
    'lchat-status.timer': ['active', 'enabled'],
    'lchat-ssh-ledger.timer': ['active', 'enabled'],
    'lchat-hardening.timer': ['active', 'enabled'],
    'lchat-update.timer': ['active', 'enabled'],
    'lchat-litestream.service': ['active', 'enabled'],
    'lchat-router.service': ['active', 'enabled'],
  },
  dbs: ['cloud.db', 'registry.db'],
  // the box's own file times (stat -c '%n %Y')
  mtimes: { 'cloud.db': at('2026-12-01T21:41:00Z'), 'cloud.db-wal': at('2026-12-01T21:41:30Z'), 'registry.db': at('2026-11-20T10:00:00Z') },
  // newest object per replica
  s3: { 'cloud.db': '2026-12-01T21:43:00+00:00', 'registry.db': '2026-11-20T10:01:00+00:00' },
};

const PRELUDE = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);const all=argv.join(' ');
const stdin=()=>{try{return fs.readFileSync(0,'utf8')}catch{return ''}};
const log=(cmd,extra)=>fs.appendFileSync(path.join(D,'calls.log'),JSON.stringify({cmd,argv,...extra})+'\\n');
const bf=path.join(D,'box.json');const B=()=>JSON.parse(fs.readFileSync(bf,'utf8'));const save=(b)=>fs.writeFileSync(bf,JSON.stringify(b));
`;
const STUBS = {
  ssh: `const i=argv.findIndex((a,k)=>k>0&&!a.startsWith('-')&&argv[k-1]!=='-o');const remote=argv.slice(i+1).join(' ');
log('ssh',{remote});const b=B();
let m;
if(remote==='true')process.exit(0);
if((m=remote.match(/lchat-svc is-active (\\S+)/))){const u=b.units[m[1]];console.log(u?u[0]:'inactive');process.exit(u&&u[0]==='active'?0:3)}
if((m=remote.match(/lchat-svc is-enabled (\\S+)/))){const u=b.units[m[1]];if(!u){console.error('Failed to get unit file state');process.exit(1)}console.log(u[1]);process.exit(0)}
if((m=remote.match(/lchat-svc disable --now (\\S+)/))){b.units[m[1]]=['inactive','disabled'];save(b);process.exit(0)}
if((m=remote.match(/lchat-svc start (\\S+)/))){process.exit(0)}
if(remote.startsWith('cat /etc/litestream.yml')){console.log('dbs:');for(const d of b.dbs)console.log('  - path: /data/'+d+'\\n    replica:\\n      type: s3\\n      path: fleet/'+d);process.exit(0)}
if(remote.includes('stat -c')){for(const [n,t] of Object.entries(b.mtimes))console.log(n+' '+t);process.exit(0)}
if(remote.startsWith('systemctl list-units')){for(const [n,u] of Object.entries(b.units))if(u[0]==='active')console.log(n+' loaded active running x');process.exit(0)}
process.exit(9);
`,
  aws: `log('aws');const b=B();const p=argv[argv.indexOf('--prefix')+1]||'';
const db=p.replace(/^fleet\\//,'').replace(/\\/$/,'');
if(argv.includes('--delimiter')){console.log(b.dbs.map(d=>'fleet/'+d+'/').join('\\t'));process.exit(0)}
console.log(b.s3[db]||'None');
`,
  curl: `
if(argv.includes('-K')){const cfg=stdin();log('curl',{dns:true,auth:cfg.includes('${DNSTOK}')});
  const url=argv.find(a=>a.startsWith('https://'));const zone=new URL(url).pathname.split('/')[4];
  const recs={'11ch.at':[{id:1,type:'A',name:'elevenbox',content:'${IP}'},{id:2,type:'A',name:'*',content:'77.68.125.53'},{id:3,type:'CNAME',name:'old',content:'elevenbox.11ch.at'}],
    'elevenmessenger.com':[{id:4,type:'A',name:'*.spaces',content:'${IP}'},{id:5,type:'A',name:'home',content:'77.68.125.53'}],'11relay.com':[]};
  console.log(JSON.stringify({data:recs[zone]||[],pagination:{total_pages:1}}));process.exit(0)}
log('curl');const url=argv.find(a=>a.startsWith('https://'))||'';
const s=(ids)=>JSON.stringify({generated:Date.now()+'',sessions:ids.map((id,k)=>({id,end:'2026-12-0'+(k+1)+'T00:00:00Z'}))});
if(url.includes('s3.'))console.log(s(['a','b','c']));
else console.log(s(process.env.STUB_IMPORTED?['a','b','c']:['a','b']));
`,
  dnsimple: `process.exit(1)`,
  sleep: `log('sleep')`,
};

function rig(box = BOX) {
  const dir = mkdtempSync(join(tmpdir(), 'ops-box-'));
  const home = join(dir, 'home'); mkdirSync(home);
  for (const [n, body] of Object.entries(STUBS)) writeFileSync(join(dir, n), PRELUDE + body, { mode: 0o755 });
  writeFileSync(join(dir, 'box.json'), JSON.stringify(box));
  const run = (args, extra = {}) => spawnSync('bash', [resolve('deploy/ops-box.sh'), ...args], {
    encoding: 'utf8',
    env: { ...process.env, PATH: dir + ':' + process.env.PATH, STUB_DIR: dir, HOME: home, DNSIMPLE_TOKEN: DNSTOK,
      LCHAT_BOX_SETTLE_SECONDS: '0', AWS_ACCESS_KEY_ID: '', ...extra },
  });
  const calls = () => (existsSync(join(dir, 'calls.log')) ? readFileSync(join(dir, 'calls.log'), 'utf8') : '')
    .split('\n').filter(Boolean).map((l) => JSON.parse(l));
  const remote = () => calls().filter((c) => c.cmd === 'ssh').map((c) => c.remote);
  const units = () => JSON.parse(readFileSync(join(dir, 'box.json'), 'utf8')).units;
  return { run, calls, remote, units, done: () => rmSync(dir, { recursive: true, force: true }) };
}

test('a dry run stops nothing; --apply needs --since', () => {
  const r = rig();
  try {
    const dry = r.run(['retire', 'elevenbox']);
    assert.equal(dry.status, 0, dry.stderr);
    assert.ok(!r.remote().some((c) => /disable|start /.test(c)), 'no writes');
    assert.match(dry.stdout, /would run on elevenbox: sudo -n \/usr\/local\/sbin\/lchat-svc disable --now lchat-router\.service/);
    assert.match(dry.stdout, /snapshot/i);
    const before = r.calls().length;
    const res = r.run(['retire', 'elevenbox', '--apply']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /--since/);
    assert.equal(r.calls().length, before, 'refused before any SSH');
  } finally { r.done(); }
});

test('--apply: ledger pass, timers, replicator checked, router last; only the allowlist', () => {
  const r = rig();
  try {
    const res = r.run(['retire', 'elevenbox', '--since', SINCE, '--apply']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const rm = r.remote();
    const idx = (re) => rm.findIndex((c) => re.test(c));
    const ledger = idx(/lchat-svc start lchat-ssh-ledger\.service/);
    const ledgerTimer = idx(/disable --now lchat-ssh-ledger\.timer/);
    const litestream = idx(/disable --now lchat-litestream\.service/);
    const router = idx(/disable --now lchat-router\.service/);
    const awsAt = r.calls().findIndex((c) => c.cmd === 'aws');
    const routerAt = r.calls().findIndex((c) => c.cmd === 'ssh' && /disable --now lchat-router/.test(c.remote));
    const litestreamAt = r.calls().findIndex((c) => c.cmd === 'ssh' && /disable --now lchat-litestream/.test(c.remote));
    assert.ok(ledger >= 0 && ledger < ledgerTimer && ledgerTimer < litestream && litestream < router, JSON.stringify({ ledger, ledgerTimer, litestream, router }));
    assert.ok(litestreamAt < awsAt && awsAt < routerAt, 'replicas are checked after the replicator stops and before the router');
    for (const t of ['lchat-status.timer', 'lchat-hardening.timer', 'lchat-update.timer']) assert.deepEqual(r.units()[t], ['inactive', 'disabled'], t);
    for (const c of rm.filter((x) => x.includes('sudo'))) assert.match(c, /^sudo -n \/usr\/local\/sbin\/lchat-svc (start|stop|disable|is-active|is-enabled) /, c);
    assert.match(res.stdout, /ok +registry\.db .*not written on elevenbox since/, 'an idle database passes on its file times');
    assert.match(res.stdout, /ok +cloud\.db .*at or after --since/);

    const before = r.remote().length;
    const again = r.run(['retire', 'elevenbox', '--since', SINCE, '--apply']);
    assert.equal(again.status, 0, again.stderr);
    assert.ok(!r.remote().slice(before).some((c) => /disable --now/.test(c)), 'a finished box: nothing to stop');
    assert.match(again.stdout, /already stopped/);
  } finally { r.done(); }
});

test('a replica behind its database stops the verb with the router up', () => {
  const box = structuredClone(BOX);
  box.mtimes['cloud.db-wal'] = at('2026-12-01T21:50:00Z');
  const r = rig(box);
  try {
    const res = r.run(['retire', 'elevenbox', '--since', SINCE, '--apply']);
    assert.notEqual(res.status, 0);
    assert.match(res.stdout, /FAIL cloud\.db/);
    assert.deepEqual(r.units()['lchat-router.service'], ['active', 'enabled'], 'router left running');
  } finally { r.done(); }
});

test('--dns lists what names the box, token on stdin only, no SSH', () => {
  const r = rig();
  try {
    const res = r.run(['retire', 'elevenbox', '--dns']);
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /A +elevenbox\.11ch\.at +89\.167\.122\.227/);
    assert.match(res.stdout, /CNAME +old\.11ch\.at +elevenbox\.11ch\.at/);
    assert.match(res.stdout, /\*\.spaces\.elevenmessenger\.com/);
    assert.ok(!res.stdout.includes('home.elevenmessenger.com') && !res.stdout.includes('*.11ch.at '), 'other addresses are not listed');
    assert.match(res.stdout, /personal DNSimple account/);
    assert.ok(r.calls().filter((c) => c.cmd === 'curl').every((c) => c.auth && !c.argv.join(' ').includes(DNSTOK)));
    assert.equal(r.remote().length, 0);
  } finally { r.done(); }
});

test('--ledger-check compares session ids', () => {
  const r = rig();
  try {
    const no = r.run(['retire', 'elevenbox', '--ledger-check']);
    assert.notEqual(no.status, 0);
    assert.match(no.stdout, /NOT imported yet \(1 session/);
    const yes = r.run(['retire', 'elevenbox', '--ledger-check'], { STUB_IMPORTED: '1' });
    assert.equal(yes.status, 0, yes.stdout + yes.stderr);
    assert.match(yes.stdout, /imported/);
    assert.equal(r.remote().length, 0);
  } finally { r.done(); }
});
