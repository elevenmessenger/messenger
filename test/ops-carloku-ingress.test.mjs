// 🤖 ops carloku fleet ingress (deploy/ops-carloku-ingress.sh) against stub
// carlos / curl / dig / openssl and a simulated DNSimple zone. Nothing real
// is touched. What this pins:
//   - every write refuses inside an agent shell (own terminal), and a dry run
//     writes nothing;
//   - cert: the wildcard goes on the apex's own claim (the links app), never
//     --catchall; the delegation CNAME the console asks for is created, and
//     a challenge TXT already at that name stops it unless replaced on purpose;
//   - canary: the old records are recorded before the name moves, the name
//     becomes a CNAME to the steered edge name, the DNSimple token never
//     rides argv, and a name under 11ch.at moves only once the edges serve it;
//   - all: refused until a canary passed; then the zone wildcard → the edge
//     name, each space's own record goes, the Eleven-account custom names
//     move, Paul's personal-account names are only NAMED, and services, the
//     apex and box names are untouched;
//   - rollback all puts back exactly the records that were there.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

const DNSTOK = 'DNSIMPLETOKENsecret987';
const KEPLER = '77.68.125.53';
const EDGES = ['192.0.2.10', '192.0.2.11'];

// The zone as it is before anything runs: every name at kepler, the spaces
// each with their own record (fleet move wrote them).
const ZONE = [
  { zone: '11ch.at', name: '', type: 'A', content: KEPLER },
  { zone: '11ch.at', name: '*', type: 'A', content: KEPLER },
  { zone: '11ch.at', name: 'fetch', type: 'A', content: KEPLER },
  { zone: '11ch.at', name: 'tunnel', type: 'A', content: KEPLER },
  { zone: '11ch.at', name: 'kepler', type: 'A', content: KEPLER },
  { zone: '11ch.at', name: 'abc', type: 'A', content: KEPLER },
  { zone: '11ch.at', name: 'team', type: 'A', content: KEPLER },
  { zone: '11ch.at', name: 'fi.dev', type: 'A', content: '198.51.100.7' },
  { zone: 'elevenmessenger.com', name: 'team', type: 'A', content: KEPLER },
  { zone: 'elevenmessenger.com', name: 'home', type: 'A', content: KEPLER },
].map((r, i) => ({ id: i + 1, ...r }));

const PRELUDE = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);const all=argv.join(' ');
const stdin=()=>{try{return fs.readFileSync(0,'utf8')}catch{return ''}};
const log=(cmd,extra)=>fs.appendFileSync(path.join(D,'calls.log'),JSON.stringify({cmd,argv,...extra})+'\\n');
const has=(f)=>fs.existsSync(path.join(D,f));const touch=(f)=>fs.writeFileSync(path.join(D,f),'');
const zf=path.join(D,'zone.json');const Z=()=>JSON.parse(fs.readFileSync(zf,'utf8'));const save=(z)=>fs.writeFileSync(zf,JSON.stringify(z));
const ZONES=['11ch.at','elevenmessenger.com','11relay.com'];
const split=(h)=>{for(const z of ZONES){if(h===z)return [z,''];if(h.endsWith('.'+z))return [z,h.slice(0,-z.length-1)]}return [null,null]};
// what a name resolves to: its own records, else the zone wildcard's
const resolveName=(h,type)=>{const [z,l]=split(h);if(!z)return [];const recs=Z().records.filter(r=>r.zone===z);
  let own=recs.filter(r=>r.name===l&&(r.type===type||(type==='A'&&r.type==='CNAME')));
  if(!recs.some(r=>r.name===l)&&l.split('.').length===1&&l!==''){own=recs.filter(r=>r.name==='*'&&(r.type===type||(type==='A'&&r.type==='CNAME')))}
  return own};
`;
const STUBS = {
  carlos: `log('carlos');
if(all.startsWith('protection'))console.log('Protection records only on eleven. Nothing is blocked.');
else if(all.startsWith('domains list')&&argv.includes('eleven-links')){console.log('HOST     ROUTE                          STATE  DNS  CERT-EXPIRES  WILDCARD  CATCHALL  DELEGATION  GUIDANCE');console.log('11ch.at  eleven-links.bdr.oncarlos.com  misdirected  elsewhere  -  -  x')}
else if(all.startsWith('domains list')){console.log('HOST ROUTE STATE DNS CERT-EXPIRES WILDCARD CATCHALL DELEGATION GUIDANCE');
  for(const h of ['team.elevenmessenger.com','chat.paulca.com'])console.log(h+'  team.11ch.at  misdirected  elsewhere  -  -  Point a CNAME for '+h+' at edge.oncarlos.com. An A record for '+h+' at ${EDGES.join(', ')} also works. It distributes.')}
else if(all.startsWith('instances list')){console.log('HOST REGION');for(const h of ['abc.11ch.at','team.11ch.at','new.11ch.at'])console.log(h+' fleet eleven edge')}
else if(all.startsWith('domains attach')){
  if(!has('cname')){console.error('domains attach: 422: create CNAME _acme-challenge.11ch.at -> _acme-challenge.11ch.at.acme.example, then retry');process.exit(1)}
  touch('wildcard');console.log('attached 11ch.at (wildcard)')}
`,
  curl: `
if(argv.includes('-K')){const cfg=stdin();
  if(cfg.includes('/ws?token='))process.exit(0);
  log('curl',{dns:true,auth:cfg.includes('${DNSTOK}')});
  const m=argv[argv.indexOf('-X')+1];const url=argv.find(a=>a.startsWith('https://api.dnsimple.com'));
  const p=new URL(url);const parts=p.pathname.split('/');const zone=parts[4];const z=Z();
  if(m==='GET'){const n=decodeURIComponent(p.searchParams.get('name')??'');const t=p.searchParams.get('type');
    console.log(JSON.stringify({data:z.records.filter(r=>r.zone===zone&&r.name===n&&(!t||r.type===t))}));process.exit(0)}
  if(m==='POST'){const b=JSON.parse(argv[argv.indexOf('-d')+1]);z.next=(z.next||100)+1;z.records.push({id:z.next,zone,name:b.name,type:b.type,content:b.content});save(z);
    if(b.type==='CNAME'&&b.name==='_acme-challenge')touch('cname');console.log('{}');process.exit(0)}
  if(m==='DELETE'){const id=+parts[6];z.records=z.records.filter(r=>r.id!==id);save(z);process.exit(0)}
  process.exit(9)}
log('curl');
const res=argv.find((a,i)=>argv[i-1]==='--resolve')||'';const [host,,ip]=res.split(':');
const viaEdge=${JSON.stringify(EDGES)}.includes(ip);
// The edges hold *.11ch.at once the wildcard is attached; a custom name
// only once DNS points at the edge name.
const edgeCert=(h)=>{if(h.endsWith('.11ch.at'))return has('wildcard');return resolveName(h,'A').some(r=>r.content==='edge.oncarlos.com')};
if(viaEdge&&!edgeCert(host)){process.stderr.write('curl: (35) TLS alert');process.exit(35)}
if(all.includes('/ws?token=')){console.log('invalid invite');console.log('403');process.exit(0)}
if(argv.includes('-w')){process.stdout.write(viaEdge?'0.010 0.040 0.090 0.091':'0.030 0.080 0.120 0.121');process.exit(0)}
if(argv.includes('-D')){console.log('HTTP/2 200');console.log('x-carlos-version: abc1234');process.exit(0)}
process.exit(0);
`,
  dig: `const type=argv[1],name=argv[2];
if(name==='edge.oncarlos.com'){console.log('${EDGES[0]}');process.exit(0)}
for(const r of resolveName(name,type)){
  if(type==='CNAME'&&r.type!=='CNAME')continue;
  if(type==='A'&&r.type==='CNAME'){console.log(r.content+'.');console.log('${EDGES[0]}');continue}
  console.log(r.content+(r.type==='CNAME'?'.':''))}
`,
  openssl: `
if(argv[0]==='s_client'){const sn=argv[argv.indexOf('-servername')+1];const ip=argv[argv.indexOf('-connect')+1].split(':')[0];
  if(${JSON.stringify(EDGES)}.includes(ip)&&sn.endsWith('.11ch.at')&&has('wildcard')){console.log('CERT *.11ch.at');process.exit(0)}
  if(!${JSON.stringify(EDGES)}.includes(ip)){console.log('CERT '+sn);process.exit(0)}
  process.exit(1)}
if(argv[0]==='x509'){const c=stdin().trim();if(!c)process.exit(1);const n=c.replace('CERT ','');
  console.log('subject=CN='+n);console.log("issuer=C=US, O=Let's Encrypt, CN=E6");console.log('notAfter=Mar  1 00:00:00 2027 GMT');console.log('X509v3 Subject Alternative Name: ');console.log('    DNS:'+n)}
`,
  sleep: `log('sleep')`,
};

function rig(extraEnv = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ops-ingress-'));
  const home = join(dir, 'home'); mkdirSync(home);
  for (const [n, body] of Object.entries(STUBS)) writeFileSync(join(dir, n), PRELUDE + body, { mode: 0o755 });
  writeFileSync(join(dir, 'zone.json'), JSON.stringify({ records: ZONE }));
  const run = (args, extra = {}) => spawnSync('bash', [resolve('deploy/ops-carloku-ingress.sh'), ...args], {
    encoding: 'utf8',
    env: { ...process.env, PATH: dir + ':' + process.env.PATH, STUB_DIR: dir, HOME: home,
      CARLOKU_INGRESS_TEST: '1', DNSIMPLE_TOKEN: DNSTOK, CARLOKU_INGRESS_POLL: '0', CARLOKU_INGRESS_RUNS: '2',
      CARLOKU_INGRESS_WAIT_DNS: '1', CARLOKU_INGRESS_WAIT_CERT: '1', CLAUDECODE: '', ...extraEnv, ...extra },
  });
  const calls = () => (existsSync(join(dir, 'calls.log')) ? readFileSync(join(dir, 'calls.log'), 'utf8') : '')
    .split('\n').filter(Boolean).map((l) => JSON.parse(l));
  const zone = () => JSON.parse(readFileSync(join(dir, 'zone.json'), 'utf8')).records;
  const at = (zoneName, name) => zone().filter((r) => r.zone === zoneName && r.name === name).map((r) => `${r.type} ${r.content}`).sort();
  const facts = () => readFileSync(join(home, 'secrets/carloku-ingress.facts'), 'utf8');
  const writes = () => calls().filter((c) => c.cmd === 'curl' && c.dns && (c.argv.includes('POST') || c.argv.includes('DELETE')));
  return { dir, home, run, calls, zone, at, facts, writes, done: () => rmSync(dir, { recursive: true, force: true }) };
}

test('every write refuses inside an agent shell', () => {
  const r = rig({ CARLOKU_INGRESS_TEST: '', CLAUDECODE: '1' });
  try {
    for (const args of [['cert', '--apply'], ['canary', 'abc.11ch.at', '--apply'], ['all', '--apply']]) {
      const res = r.run(args);
      assert.notEqual(res.status, 0, args.join(' '));
      assert.match(res.stderr, /own-terminal/);
    }
    assert.equal(r.writes().length, 0);
  } finally { r.done(); }
});

test('dry runs write nothing', () => {
  const r = rig();
  try {
    for (const args of [['plan'], ['cert'], ['canary', 'abc.11ch.at'], ['all']]) {
      r.run(args);
    }
    assert.equal(r.writes().length, 0, 'no DNS write');
    assert.ok(!r.calls().some((c) => c.cmd === 'carlos' && c.argv[1] === 'attach'), 'no attach');
    const plan = r.run(['plan']);
    assert.match(plan.stdout, /chat\.paulca\.com — not on the Eleven DNSimple account/);
    assert.match(plan.stdout, /team\.elevenmessenger\.com A 77\.68\.125\.53 → CNAME edge\.oncarlos\.com/);
    assert.match(plan.stdout, /abc\.11ch\.at has its own record/);
  } finally { r.done(); }
});

test('cert: wildcard on the links claim, delegation CNAME, never --catchall', () => {
  const r = rig();
  try {
    const res = r.run(['cert', '--apply']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const attaches = r.calls().filter((c) => c.cmd === 'carlos' && c.argv[1] === 'attach');
    assert.ok(attaches.length >= 2, 'retried after creating the CNAME');
    for (const a of attaches) {
      assert.ok(a.argv.includes('eleven-links') && a.argv.includes('--wildcard') && a.argv.at(-1) === '11ch.at');
      assert.ok(!a.argv.includes('--catchall'), 'a catch-all would send every label to links');
    }
    assert.deepEqual(r.at('11ch.at', '_acme-challenge'), ['CNAME _acme-challenge.11ch.at.acme.example']);
    assert.deepEqual(r.at('11ch.at', '*'), [`A ${KEPLER}`], 'no traffic moved');
    assert.ok(r.calls().filter((c) => c.dns).every((c) => c.auth && !c.argv.join(' ').includes(DNSTOK)), 'token only on stdin');
    assert.match(r.facts(), /^cname _acme-challenge\.11ch\.at$/m);
  } finally { r.done(); }
});

test('cert stops on a challenge TXT unless told to replace it', () => {
  const r = rig();
  try {
    const z = JSON.parse(readFileSync(join(r.dir, 'zone.json'), 'utf8'));
    z.records.push({ id: 99, zone: '11ch.at', name: '_acme-challenge', type: 'TXT', content: 'stale' });
    writeFileSync(join(r.dir, 'zone.json'), JSON.stringify(z));
    const res = r.run(['cert', '--apply']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /--replace-challenge-txt/);
    assert.deepEqual(r.at('11ch.at', '_acme-challenge'), ['TXT stale']);
    const ok = r.run(['cert', '--apply', '--replace-challenge-txt']);
    assert.equal(ok.status, 0, ok.stderr);
    assert.deepEqual(r.at('11ch.at', '_acme-challenge'), ['CNAME _acme-challenge.11ch.at.acme.example']);
  } finally { r.done(); }
});

test('canary before the cert is refused; after it, the name moves and is checked', () => {
  const r = rig();
  try {
    const early = r.run(['canary', 'abc.11ch.at', '--apply']);
    assert.notEqual(early.status, 0);
    assert.match(early.stderr, /ingress cert --apply first/);
    assert.equal(r.writes().length, 0);

    assert.equal(r.run(['cert', '--apply']).status, 0);
    const res = r.run(['--canary', 'abc.11ch.at', '--apply']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    assert.deepEqual(r.at('11ch.at', 'abc'), ['CNAME edge.oncarlos.com']);
    assert.match(r.facts(), new RegExp(`^old abc\\.11ch\\.at A ${KEPLER.replace(/\./g, '\\.')}$`, 'm'));
    assert.match(r.facts(), /^canary abc\.11ch\.at ok /m);
    assert.match(res.stdout, /403 invalid invite/);
    assert.match(res.stdout, /latency/);
    assert.match(res.stdout, /subject=CN=\*\.11ch\.at/);
  } finally { r.done(); }
});

test('a custom name needs --accept-cert-gap', () => {
  const r = rig();
  try {
    const res = r.run(['canary', 'team.elevenmessenger.com', '--apply']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /--accept-cert-gap/);
    const ok = r.run(['canary', 'team.elevenmessenger.com', '--apply', '--accept-cert-gap']);
    assert.equal(ok.status, 0, ok.stderr + ok.stdout);
    assert.deepEqual(r.at('elevenmessenger.com', 'team'), ['CNAME edge.oncarlos.com']);
  } finally { r.done(); }
});

test('all: refused before a canary; then spaces and Eleven names move, the rest stays; rollback restores', () => {
  const r = rig();
  try {
    assert.equal(r.run(['cert', '--apply']).status, 0);
    const early = r.run(['all', '--apply']);
    assert.notEqual(early.status, 0);
    assert.match(early.stderr, /no canary has passed/);
    assert.deepEqual(r.at('11ch.at', '*'), [`A ${KEPLER}`]);

    assert.equal(r.run(['canary', 'abc.11ch.at', '--apply']).status, 0);
    const before = ZONE;
    const res = r.run(['all', '--apply']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    assert.deepEqual(r.at('11ch.at', '*'), ['CNAME edge.oncarlos.com']);
    assert.deepEqual(r.at('11ch.at', 'team'), [], 'a space loses its own record to the wildcard');
    assert.deepEqual(r.at('elevenmessenger.com', 'team'), ['CNAME edge.oncarlos.com']);
    for (const [z, n] of [['11ch.at', ''], ['11ch.at', 'fetch'], ['11ch.at', 'tunnel'], ['11ch.at', 'kepler'], ['11ch.at', 'fi.dev'], ['elevenmessenger.com', 'home']]) {
      assert.deepEqual(r.at(z, n), before.filter((x) => x.zone === z && x.name === n).map((x) => `${x.type} ${x.content}`), `${n}.${z} untouched`);
    }
    assert.match(res.stdout, /chat\.paulca\.com — not on the Eleven DNSimple account/);

    const rb = r.run(['rollback', 'all', '--apply']);
    assert.equal(rb.status, 0, rb.stderr + rb.stdout);
    const after = r.zone().filter((x) => x.name !== '_acme-challenge');
    const key = (x) => `${x.zone} ${x.name} ${x.type} ${x.content}`;
    assert.deepEqual(after.map(key).sort(), before.map(key).sort(), 'every record back as it was');
    assert.deepEqual(r.at('11ch.at', '_acme-challenge'), ['CNAME _acme-challenge.11ch.at.acme.example'], 'delegation kept');
    assert.equal(r.run(['rollback', 'cert', '--apply']).status, 0);
    assert.deepEqual(r.at('11ch.at', '_acme-challenge'), []);
  } finally { r.done(); }
});
