// 🤖 ops carloku service (deploy/ops-carloku-service.sh) against stub carlos /
// ssh / curl / bw / dig / sqlite3. Nothing real is touched. What this pins:
//   - env: a secret value never reaches any command line or the verb's
//     output (sealed one key at a time, value on stdin); box-only keys are
//     dropped, AWS_* renamed for home, a PEM sealed as base64; a value
//     Carloku refuses stops the verb naming the KEY only; home's origin is
//     checked before anything is written;
//   - cutover: a dry run writes nothing; --apply runs in the safe order
//     (freeze stops the old unit BEFORE the snapshot; the instance exists and
//     answers before DNS moves; the old unit stands down and the name is
//     unpinned only after the new home serves it); the DNSimple token rides
//     stdin, never argv; the seed file doesn't outlive the cutover;
//   - tunnel: the relay domain is attached --wildcard --catchall, the
//     delegation CNAME the console asks for is created (and rollback deletes
//     it), protection goes record-only before any name points at the app,
//     and *.<domain> moves with the domain;
//   - cloud: JSON values travel as NAME_B64 (exact bytes), the controld and
//     id-ledger keys stay behind, the instance is born paused, the cutover
//     freezes, seeds and sets the three /jobs schedules before DNS moves, a
//     second instance is refused (cloud is a singleton), and a rollback
//     disarms the Carloku copy before the old unit starts;
//   - refusals: unknown services, a reused instance host.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

const ADMIN = 'RELAYADMINTOKENsecret0123456789';
const PEM = '-----BEGIN PRIVATE KEY-----\\nMIGTAgEAMBMGByqGSM49AgEGCCqGSM49\\n-----END PRIVATE KEY-----';
const DNSTOK = 'DNSIMPLETOKENsecret987';
const PUSH_NOTE = [
  'ADDR=:8080', 'LCHAT_PUSH_DB=/data/push.db', `LCHAT_ADMIN_TOKEN=${ADMIN}`,
  `LCHAT_APNS_KEY="${PEM}"`, 'LCHAT_APNS_KEY_ID=9X6NKTF78A', 'LCHAT_APNS_TEAM_ID=J5NDF5PCD8',
  'LCHAT_APNS_TOPIC=com.elevenmessenger.messenger', '# a comment',
].join('\n');
const HOME_NOTE = [
  'LCHAT_HOME_ORIGIN=https://home.elevenmessenger.com', 'AWS_ACCESS_KEY_ID=AKIAHOMEKEY', 'AWS_SECRET_ACCESS_KEY=homeSECRETaws',
  'LCHAT_HOME_SESSION_KEY=sessSECRET', 'LCHAT_HOME_INFRASTRUCTURE_DIR=/opt/guide', 'LCHAT_CLOUD_URL=https://cloud.elevenmessenger.com',
].join('\n');

const PRICES = '{"family":{"price":"price_1Fam","label":"Family €5/year"}}';
const CLOUD_NOTE = [
  `LCHAT_ADMIN_TOKEN=${ADMIN}`, 'LCHAT_CLOUD_BASE_DOMAIN=11ch.at', 'LCHAT_CLOUD_DB=/data/cloud.db',
  'LCHAT_CONTROL_SOCKET=/run/lchat/control.sock', 'LCHAT_CLOUD_ID_LEDGER=1', 'LCHAT_HIBERNATE_BUCKET=eleven-bucket',
  'LCHAT_CLOUD_CREATION_PAUSED=1', 'LCHAT_CLOUD_REAP_AFTER_DAYS=14', 'LCHAT_POOL_COSTS=fixed_day=1.17,slot_day=0.027',
  `LCHAT_STRIPE_PRICES=${PRICES}`, 'LCHAT_STRIPE_PORTAL_CONFIGS={"community":"bpc_1"}',
  'LCHAT_STRIPE_SECRET_KEY=sk_live_STRIPEsecret', 'LCHAT_CARLOKU_TOKEN=cpp_PLANPUSHsecret',
  'LCHAT_CARLOKU_PROVISION_TOKEN=cpv_PROVISIONsecret', 'AWS_ACCESS_KEY_ID=AKIACLOUD',
].join('\n');
const CLOUD_SEALED = 'LCHAT_ADMIN_TOKEN LCHAT_CARLOKU_TOKEN LCHAT_CARLOKU_PROVISION_TOKEN';

const PRELUDE = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);const all=argv.join(' ');
const stdin=()=>{try{return fs.readFileSync(0,'utf8')}catch{return ''}};
const log=(cmd,extra)=>fs.appendFileSync(path.join(D,'calls.log'),JSON.stringify({cmd,argv,...extra})+'\\n');
const has=(f)=>fs.existsSync(path.join(D,f));const touch=(f)=>fs.writeFileSync(path.join(D,f),'');
`;
const STUBS = {
  carlos: `
if(argv[0]==='secrets'&&argv[1]==='set'&&argv.includes('-')){log('carlos',{stdin:stdin()});process.exit(0)}
log('carlos');
if(all.startsWith('apps list')){console.log('APP STATE REGION');if(!process.env.STUB_NOAPP)console.log((process.env.STUB_APP||'eleven-push')+' live fleet eleven')}
else if(all.startsWith('instances list')){console.log('HOST CHANNEL');if(has('created')||process.env.STUB_INSTANCE)console.log('eleven-'+process.env.STUB_SVC+'.bdr.oncarlos.com edge');if(process.env.STUB_OTHER_INSTANCE)console.log('eleven-'+process.env.STUB_SVC+'-old.bdr.oncarlos.com edge')}
else if(all.startsWith('instances create')){touch('created')}
else if(all.startsWith('env list')||all.startsWith('secrets list')){console.log('KEY');console.log('LCHAT_X');if(all.startsWith('secrets list'))for(const k of (process.env.STUB_SEALED||'').split(' ').filter(Boolean))console.log(k)}
else if(all.startsWith('domains attach')){
  if(argv.includes('--wildcard')&&!has('cname')){console.error('domains attach: 422: create CNAME _acme-challenge.11relay.com -> _acme-challenge.11relay.com.acme.example, then retry');process.exit(1)}
  console.log('attached');if(argv.includes('--wildcard')){const n=argv[argv.length-1];console.log('  Create: A '+n+' -> 192.0.2.10 (TTL 300)');console.log('          A '+n+' -> 192.0.2.11 (TTL 300)');console.log('     Also: CNAME _acme-challenge.'+n+' -> x (TTL 300)')}}
`,
  ssh: `const cmd=argv.slice(argv.indexOf(argv.find(a=>!a.startsWith('-')&&a!=='15'&&!a.startsWith('ConnectTimeout')))+1).join(' ');
log('ssh',{remote:cmd});
if(cmd.includes('service snapshot')){process.stdout.write('SQLITEBYTES')}
else if(/lchat service 2>&1/.test(cmd)){console.log('usage: lchat service snapshot <cloud|connect|fetch|home|push|tunnel> > file.db')}
else if(cmd.includes('is-active')){console.log('active')}
else if(cmd.includes('hosts list')){console.log('push.elevenmessenger.com')}
`,
  curl: `
if(argv.includes('-K')){const cfg=stdin();log('curl',{dns:true,auth:cfg.includes('${DNSTOK}')});
  if(all.includes('"type":"CNAME"'))touch('cname');
  const m=argv[argv.indexOf('-X')+1];
  if(m==='GET'){console.log(JSON.stringify({data:[{id:7,name:argv.find(a=>a.includes('/records')).includes('name=push')?'push':'zz',content:'89.167.122.227'}]}))}
  else console.log('{}');process.exit(0)}
log('curl');
if(all.includes('/healthz')){if(argv.includes('-D'))console.log('x-carlos-version: abc1234');console.log('ok abc1234');process.exit(0)}
process.exit(7);
`,
  bw: `log('bw');
if(argv[0]==='status')console.log(JSON.stringify({status:'unlocked'}));
else if(argv[0]==='sync'){}
else if(argv[0]==='list'){const q=argv[argv.indexOf('--search')+1];console.log(JSON.stringify([{id:'n1',name:q}]))}
else if(argv[0]==='get'&&argv[2]==='n1')console.log(JSON.stringify({notes:fs.readFileSync(path.join(D,'note'),'utf8')}));
else process.exit(4);
`,
  dig: `console.log('89.167.122.227')`,
  sqlite3: `log('sqlite3');const q=argv[1]||'';
if(q.startsWith('PRAGMA'))console.log('ok');else if(q.startsWith('SELECT name'))console.log('tokens');else console.log('3');`,
  sleep: `log('sleep')`,
};

function rig(svc, note, extraEnv = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ops-svc-'));
  const home = join(dir, 'home'); mkdirSync(home);
  for (const [n, body] of Object.entries(STUBS)) writeFileSync(join(dir, n), PRELUDE + body, { mode: 0o755 });
  if (note !== undefined) writeFileSync(join(dir, 'note'), note);
  const run = (args, extra = {}) => spawnSync('bash', [resolve('deploy/ops-carloku-service.sh'), ...args], {
    encoding: 'utf8',
    env: { ...process.env, PATH: dir + ':' + process.env.PATH, STUB_DIR: dir, STUB_SVC: svc, HOME: home,
      CARLOKU_SERVICE_TEST: '1', BW_SESSION: 'sess', CARLOKU_SERVICE_DRAIN_SECONDS: '0', CLAUDECODE: '', ...extraEnv, ...extra },
  });
  const calls = () => (existsSync(join(dir, 'calls.log')) ? readFileSync(join(dir, 'calls.log'), 'utf8') : '')
    .split('\n').filter(Boolean).map((l) => JSON.parse(l));
  return { dir, home, run, calls, done: () => rmSync(dir, { recursive: true, force: true }) };
}

test('env seals secrets by stdin only, drops box keys, base64s the PEM', () => {
  const r = rig('push', PUSH_NOTE);
  try {
    const res = r.run(['env', 'push', '--apply']);
    assert.equal(res.status, 0, res.stderr);
    const calls = r.calls();
    const argvs = calls.map((c) => c.argv.join(' ')).join('\n');
    for (const secret of [ADMIN, 'MIGTAgEAMBMG', 'BEGIN PRIVATE']) {
      assert.ok(!argvs.includes(secret), 'secret on argv: ' + secret);
      assert.ok(!res.stdout.includes(secret) && !res.stderr.includes(secret), 'secret printed: ' + secret);
    }
    const sealed = calls.filter((c) => c.cmd === 'carlos' && c.argv[0] === 'secrets');
    assert.deepEqual(sealed.map((c) => c.argv[c.argv.length - 2]).sort(), ['LCHAT_ADMIN_TOKEN', 'LCHAT_APNS_KEY']);
    assert.ok(sealed.every((c) => c.argv.includes('--environment') && c.argv.includes('push') && c.argv.at(-1) === '-'));
    assert.equal(sealed.find((c) => c.argv.includes('LCHAT_ADMIN_TOKEN')).stdin, ADMIN);
    const pem = Buffer.from(sealed.find((c) => c.argv.includes('LCHAT_APNS_KEY')).stdin, 'base64').toString();
    assert.match(pem, /^-----BEGIN PRIVATE KEY-----\nMIGT/);
    const plain = calls.find((c) => c.cmd === 'carlos' && c.argv[0] === 'env' && c.argv[1] === 'set');
    assert.ok(plain.argv.includes('LCHAT_APNS_KEY_ID=9X6NKTF78A') && plain.argv.includes('LCHAT_APNS_TOPIC=com.elevenmessenger.messenger'));
    assert.ok(!argvs.includes('ADDR=') && !argvs.includes('LCHAT_PUSH_DB'), 'box-only keys must be dropped');
  } finally { r.done(); }
});

test('env refuses a value Carloku would reject, naming only the key', () => {
  const r = rig('push', PUSH_NOTE + '\nLCHAT_WEIRD={"a":"supersecretjson"}');
  try {
    const res = r.run(['env', 'push', '--apply']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /LCHAT_WEIRD/);
    assert.ok(!res.stderr.includes('supersecretjson') && !res.stdout.includes('supersecretjson'));
    assert.ok(!r.calls().some((c) => c.cmd === 'carlos' && /set/.test(c.argv[1] || '')), 'nothing written');
  } finally { r.done(); }
});

test('home: AWS keys renamed, box dir dropped, origin pinned', () => {
  let r = rig('home', HOME_NOTE, { STUB_APP: 'eleven-home' });
  try {
    const res = r.run(['env', 'home', '--apply']);
    assert.equal(res.status, 0, res.stderr);
    const sealed = r.calls().filter((c) => c.cmd === 'carlos' && c.argv[0] === 'secrets').map((c) => c.argv.at(-2));
    assert.deepEqual(sealed.sort(), ['LCHAT_HOME_AWS_ACCESS_KEY_ID', 'LCHAT_HOME_AWS_SECRET_ACCESS_KEY', 'LCHAT_HOME_SESSION_KEY']);
    const all = r.calls().map((c) => c.argv.join(' ')).join('\n');
    assert.ok(!all.includes('INFRASTRUCTURE_DIR') && !/ AWS_ACCESS_KEY_ID/.test(all));
  } finally { r.done(); }
  r = rig('home', HOME_NOTE.replace('https://home.elevenmessenger.com', 'https://home2.example'), { STUB_APP: 'eleven-home' });
  try {
    const res = r.run(['env', 'home', '--apply']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /RP ID/);
    assert.ok(!r.calls().some((c) => c.cmd === 'carlos' && /^(env|secrets)$/.test(c.argv[0]) && c.argv[1] === 'set'));
  } finally { r.done(); }
});

test('cutover dry run writes nothing', () => {
  const r = rig('push', PUSH_NOTE);
  try {
    const res = r.run(['cutover', 'push', '--to', '77.68.125.53']);
    assert.equal(res.status, 0, res.stderr);
    const writes = r.calls().filter((c) =>
      (c.cmd === 'carlos' && /create|attach|set/.test(c.argv.join(' '))) ||
      (c.cmd === 'ssh' && /stop|disable|snapshot|unpin/.test(c.remote)) || (c.cmd === 'curl' && c.dns));
    assert.deepEqual(writes, []);
    assert.match(res.stdout, /would create eleven-push\.bdr\.oncarlos\.com/);
  } finally { r.done(); }
});

function order(calls) {
  const idx = (pred) => calls.findIndex(pred);
  return {
    stop: idx((c) => c.cmd === 'ssh' && / stop lchat-/.test(c.remote)),
    snap: idx((c) => c.cmd === 'ssh' && /service snapshot/.test(c.remote)),
    create: idx((c) => c.cmd === 'carlos' && c.argv[0] === 'instances' && c.argv[1] === 'create'),
    attach: idx((c) => c.cmd === 'carlos' && c.argv[0] === 'domains'),
    point: idx((c) => c.cmd === 'curl' && c.dns && c.argv.includes('PATCH')),
    disable: idx((c) => c.cmd === 'ssh' && /disable --now/.test(c.remote)),
    unpin: idx((c) => c.cmd === 'ssh' && /hosts unpin push\.elevenmessenger\.com|hosts unpin home\./.test(c.remote)),
  };
}

test('cutover --apply (overlap): seed, create, serve, then DNS, then stand down', () => {
  const r = rig('push', PUSH_NOTE, { DNSIMPLE_TOKEN: DNSTOK });
  try {
    const res = r.run(['cutover', 'push', '--to', '77.68.125.53', '--apply']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const calls = r.calls();
    const o = order(calls);
    assert.equal(o.stop, -1, 'overlap style never stops before the flip');
    assert.ok(o.snap >= 0 && o.snap < o.create && o.create < o.attach && o.attach < o.point && o.point < o.disable && o.disable < o.unpin, JSON.stringify(o));
    const create = calls[o.create].argv.join(' ');
    assert.match(create, /--host eleven-push\.bdr\.oncarlos\.com --environment push --channel edge --seed-file .*carloku-seed-push\.db/);
    assert.ok(calls.filter((c) => c.cmd === 'curl' && c.dns).every((c) => c.auth), 'token rides the -K config');
    assert.ok(!calls.some((c) => c.argv.join(' ').includes(DNSTOK)), 'DNSimple token on argv');
    assert.ok(!existsSync(join(r.home, 'secrets/carloku-seed-push.db')), 'seed file removed');
    const facts = readFileSync(join(r.home, 'secrets/carloku-service-push.facts'), 'utf8');
    assert.match(facts, /old_a push\.elevenmessenger\.com 89\.167\.122\.227/);
    assert.match(facts, /instance=eleven-push\.bdr\.oncarlos\.com/);
    // The rollback reads those facts: DNS back to where it was, old unit up.
    const rb = r.run(['rollback', 'push']);
    assert.equal(rb.status, 0, rb.stderr);
    assert.match(rb.stdout, /point push\.elevenmessenger\.com A 89\.167\.122\.227/);
    assert.match(rb.stdout, /would run: on_box .*enable\\ --now\\ lchat-push/);
    assert.equal(r.run(['retire', 'push']).status, 0);
    const plan = r.run(['plan', 'push']);
    assert.equal(plan.status, 0, plan.stderr);
    assert.match(plan.stdout, /LCHAT_ADMIN_TOKEN\(secret\)/);
    assert.ok(!plan.stdout.includes(ADMIN));
  } finally { r.done(); }
});

test('cutover --apply (freeze, home): the old unit stops before the snapshot', () => {
  const r = rig('home', HOME_NOTE, { DNSIMPLE_TOKEN: DNSTOK, STUB_APP: 'eleven-home' });
  try {
    const res = r.run(['cutover', 'home', '--to', '77.68.125.53', '--apply', '--host-suffix', '-2']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const calls = r.calls();
    const o = order(calls);
    assert.ok(o.stop >= 0 && o.stop < o.snap && o.snap < o.create, JSON.stringify(o));
    assert.match(calls[o.create].argv.join(' '), /--host eleven-home-2\.bdr\.oncarlos\.com/);
  } finally { r.done(); }
});

test('refusals: unknown service, a reused instance host, agent shells', () => {
  const r = rig('push', PUSH_NOTE, { DNSIMPLE_TOKEN: DNSTOK });
  try {
    assert.notEqual(r.run(['plan', 'nope']).status, 0);
    let res = r.run(['cutover', 'push', '--to', '77.68.125.53', '--apply'], { STUB_INSTANCE: '1' });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /never reused/);
    res = r.run(['env', 'push', '--apply'], { CARLOKU_SERVICE_TEST: '', CLAUDECODE: '1' });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /own-terminal/);
    assert.notEqual(r.run(['cutover', 'push', '--to', '1.2.3.4', '--host-suffix', 'x']).status, 0);
  } finally { r.done(); }
});

test('cutover --apply (tunnel): catch-all + delegation CNAME, record-only before DNS, wildcard moves', () => {
  const r = rig('tunnel', undefined, { DNSIMPLE_TOKEN: DNSTOK, STUB_APP: 'eleven-tunnel' });
  try {
    const env = r.run(['env', 'tunnel', '--apply']);
    assert.equal(env.status, 0, env.stderr);
    const set = r.calls().find((c) => c.cmd === 'carlos' && c.argv[0] === 'env' && c.argv[1] === 'set');
    for (const kv of ['LCHAT_SERVICE=tunnel', 'LCHAT_TUNNEL_ROUTES=catchall', 'LCHAT_TUNNEL_DOMAIN=11relay.com', 'LCHAT_TUNNEL_RELAY_DOMAIN=11relay.com', 'LCHAT_TUNNEL_MAX_RELAYS=20']) {
      assert.ok(set.argv.includes(kv), kv);
    }
    assert.ok(!r.calls().some((c) => c.cmd === 'bw'), 'the tunnel has no note to read');

    const res = r.run(['cutover', 'tunnel', '--to', '77.68.125.53', '--apply']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const calls = r.calls();
    const at = (pred) => calls.findIndex(pred);
    const snap = at((c) => c.cmd === 'ssh' && /service snapshot tunnel/.test(c.remote));
    const create = at((c) => c.cmd === 'carlos' && c.argv[0] === 'instances' && c.argv[1] === 'create');
    const protect = at((c) => c.cmd === 'carlos' && c.argv[0] === 'protection');
    const cname = at((c) => c.cmd === 'curl' && c.dns && c.argv.join(' ').includes('"type":"CNAME"'));
    const firstPoint = at((c) => c.cmd === 'curl' && c.dns && /"type":"A"/.test(c.argv.join(' ')));
    const wildPoint = at((c) => c.cmd === 'curl' && c.dns && c.argv.join(' ').includes('"name":"*"'));
    const disable = at((c) => c.cmd === 'ssh' && /disable --now lchat-tunnel/.test(c.remote));
    assert.ok(snap >= 0 && snap < create && create < protect && protect < cname && cname < firstPoint && firstPoint < disable, JSON.stringify({ snap, create, protect, cname, firstPoint, disable }));
    assert.ok(wildPoint > cname && wildPoint < disable, 'the zone wildcard moves too');
    assert.deepEqual(calls[protect].argv.slice(-2), ['--record-only', 'on']);
    const attaches = calls.filter((c) => c.cmd === 'carlos' && c.argv[0] === 'domains');
    assert.ok(attaches.filter((c) => c.argv.includes('11relay.com')).every((c) => c.argv.includes('--wildcard') && c.argv.includes('--catchall')));
    assert.ok(attaches.filter((c) => c.argv.includes('tunnel.11ch.at')).every((c) => !c.argv.includes('--wildcard')));
    assert.ok(calls.some((c) => c.cmd === 'curl' && !c.dns && c.argv.join(' ').includes('carloku-probe.11relay.com:443:192.0.2.10')), 'a catch-all label is verified on a platform edge');
    // The wildcard claim's certificate lives on the platform's edges, so both
    // relay names point at every edge address the attach named, never the box.
    const posted = calls.filter((c) => c.cmd === 'curl' && c.dns && c.argv.includes('POST') && /"type":"A"/.test(c.argv.join(' '))).map((c) => c.argv.join(' '));
    for (const name of ['"name":""', '"name":"*"']) {
      for (const ip of ['192.0.2.10', '192.0.2.11']) assert.ok(posted.some((a) => a.includes(name) && a.includes(ip)), name + ' ' + ip);
      assert.ok(!posted.some((a) => a.includes(name) && a.includes('77.68.125.53')), name + ' not at the box');
    }
    assert.ok(posted.some((a) => a.includes('"name":"tunnel"') || a.includes('77.68.125.53')) || calls.some((c) => c.cmd === 'curl' && c.dns && c.argv.includes('PATCH')), 'tunnel.11ch.at still points at the box');
    const facts = readFileSync(join(r.home, 'secrets/carloku-service-tunnel.facts'), 'utf8');
    assert.match(facts, /^old_a \*\.11relay\.com /m);
    assert.match(facts, /^cname _acme-challenge\.11relay\.com$/m);

    const rb = r.run(['rollback', 'tunnel']);
    assert.equal(rb.status, 0, rb.stderr);
    assert.match(rb.stdout, /delete the CNAME _acme-challenge\.11relay\.com/);
    assert.match(rb.stdout, /\*\.11relay\.com/);

    // --resume: the instance exists; nothing is frozen, seeded or created again.
    const before = r.calls().length;
    const again = r.run(['cutover', 'tunnel', '--to', '77.68.125.53', '--resume', '--apply']);
    assert.equal(again.status, 0, again.stderr + again.stdout);
    const later = r.calls().slice(before);
    assert.ok(!later.some((c) => c.cmd === 'ssh' && /service snapshot/.test(c.remote)), 'no second snapshot');
    assert.ok(!later.some((c) => c.cmd === 'carlos' && c.argv[0] === 'instances' && c.argv[1] === 'create'), 'no second create');
    assert.ok(later.some((c) => c.cmd === 'ssh' && /disable --now lchat-tunnel/.test(c.remote)), 'finishes the stand-down');
    assert.match(readFileSync(join(r.home, 'secrets/carloku-service-tunnel.facts'), 'utf8'), /^old_a \*\.11relay\.com /m);
  } finally { r.done(); }
});

test('cloud env: JSON as NAME_B64, controld + ledger keys left behind, born paused', () => {
  const r = rig('cloud', CLOUD_NOTE, { STUB_APP: 'eleven-cloud' });
  try {
    const res = r.run(['env', 'cloud', '--apply']);
    assert.equal(res.status, 0, res.stderr);
    const calls = r.calls();
    const argvs = calls.map((c) => c.argv.join(' ')).join('\n');
    for (const secret of [ADMIN, 'STRIPEsecret', 'PLANPUSHsecret', 'PROVISIONsecret']) {
      assert.ok(!argvs.includes(secret), 'secret on argv: ' + secret);
      assert.ok(!res.stdout.includes(secret) && !res.stderr.includes(secret), 'secret printed: ' + secret);
    }
    const plain = calls.find((c) => c.cmd === 'carlos' && c.argv[0] === 'env' && c.argv[1] === 'set').argv;
    assert.ok(plain.includes('LCHAT_STRIPE_PRICES_B64=' + Buffer.from(PRICES).toString('base64')), 'exact bytes, base64');
    assert.ok(plain.includes('LCHAT_STRIPE_PORTAL_CONFIGS_B64=' + Buffer.from('{"community":"bpc_1"}').toString('base64')));
    for (const kv of ['LCHAT_SERVICE=cloud', 'LCHAT_CLOUD_BASE_DOMAIN=11ch.at', 'LCHAT_CLOUD_REAP_AFTER_DAYS=14',
      'LCHAT_POOL_COSTS=fixed_day=1.17,slot_day=0.027', 'LCHAT_CLOUD_CREATION_PAUSED=1']) assert.ok(plain.includes(kv), kv);
    assert.ok(!plain.some((a) => a.startsWith('LCHAT_STRIPE_PRICES=')), 'the raw JSON never reaches the bundle');
    const sealed = calls.filter((c) => c.cmd === 'carlos' && c.argv[0] === 'secrets').map((c) => c.argv.at(-2));
    assert.deepEqual(sealed.sort(), ['LCHAT_ADMIN_TOKEN', 'LCHAT_CARLOKU_PROVISION_TOKEN', 'LCHAT_CARLOKU_TOKEN', 'LCHAT_STRIPE_SECRET_KEY']);
    for (const gone of ['LCHAT_CONTROL_SOCKET', 'LCHAT_CLOUD_ID_LEDGER', 'LCHAT_HIBERNATE_BUCKET', 'LCHAT_CLOUD_DB', 'AWS_ACCESS_KEY_ID']) {
      assert.ok(!argvs.includes(gone), gone + ' must stay behind');
    }
    assert.match(res.stdout, /drop\s+LCHAT_CLOUD_ID_LEDGER/);
  } finally { r.done(); }
});

test('cloud env: refuses bad JSON and a note without the provision credential, naming keys only', () => {
  let r = rig('cloud', CLOUD_NOTE.replace(PRICES, '{"family":{"price":"price_SECRETISH"'), { STUB_APP: 'eleven-cloud' });
  try {
    const res = r.run(['env', 'cloud', '--apply']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /LCHAT_STRIPE_PRICES's value isn't valid JSON/);
    assert.ok(!res.stderr.includes('price_SECRETISH'));
    assert.ok(!r.calls().some((c) => c.cmd === 'carlos' && c.argv[1] === 'set'), 'nothing written');
  } finally { r.done(); }
  r = rig('cloud', CLOUD_NOTE.split('\n').filter((l) => !l.startsWith('LCHAT_CARLOKU_PROVISION_TOKEN')).join('\n'), { STUB_APP: 'eleven-cloud' });
  try {
    const res = r.run(['env', 'cloud', '--apply']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /no LCHAT_CARLOKU_PROVISION_TOKEN line .*configure/);
  } finally { r.done(); }
});

test('cutover --apply (cloud): freeze, seed, born paused, schedules before DNS; rollback disarms first', () => {
  const r = rig('cloud', CLOUD_NOTE, { DNSIMPLE_TOKEN: DNSTOK, STUB_APP: 'eleven-cloud', STUB_SEALED: CLOUD_SEALED });
  try {
    const res = r.run(['cutover', 'cloud', '--to', '77.68.125.53', '--apply']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const calls = r.calls();
    const at = (pred) => calls.findIndex(pred);
    const stop = at((c) => c.cmd === 'ssh' && / stop lchat-cloud/.test(c.remote));
    const snap = at((c) => c.cmd === 'ssh' && /service snapshot cloud/.test(c.remote));
    const pause = at((c) => c.cmd === 'carlos' && c.argv[0] === 'env' && c.argv.includes('LCHAT_CLOUD_CREATION_PAUSED=1'));
    const create = at((c) => c.cmd === 'carlos' && c.argv[0] === 'instances' && c.argv[1] === 'create');
    const sched = calls.map((c, i) => [c, i]).filter(([c]) => c.cmd === 'carlos' && c.argv[0] === 'schedule');
    const point = at((c) => c.cmd === 'curl' && c.dns && /"type":"A"/.test(c.argv.join(' ')));
    const disable = at((c) => c.cmd === 'ssh' && /disable --now lchat-cloud/.test(c.remote));
    assert.ok(stop >= 0 && stop < snap && snap < pause && pause < create && create < sched[0][1] && sched.at(-1)[1] < point && point < disable,
      JSON.stringify({ stop, snap, pause, create, sched: sched.map(([, i]) => i), point, disable }));
    const protect = at((c) => c.cmd === 'carlos' && c.argv[0] === 'protection');
    assert.ok(protect > create && protect < point, 'record-only before the name points here');
    assert.deepEqual(sched.map(([c]) => [c.argv[c.argv.indexOf('--name') + 1], c.argv[c.argv.indexOf('--every') + 1], c.argv[c.argv.indexOf('--path') + 1]]),
      [['reap', '6h', '/jobs/reap'], ['meter', '6h', '/jobs/meter'], ['demo', '1h', '/jobs/demo']]);
    assert.ok(sched.every(([c]) => c.argv[1] === 'set' && c.argv.includes('eleven-cloud')));
    assert.match(calls[create].argv.join(' '), /--host eleven-cloud\.bdr\.oncarlos\.com --environment cloud --channel edge --seed-file .*carloku-seed-cloud\.db/);
    assert.ok(calls.some((c) => c.cmd === 'curl' && !c.dns && c.argv.includes('-D') && c.argv.join(' ').includes('https://cloud.elevenmessenger.com/healthz')), 'the public path is checked');
    assert.match(res.stdout, /creation is PAUSED/);
    assert.match(res.stdout, /ops cloud carloku drill/);
    assert.match(readFileSync(join(r.home, 'secrets/carloku-service-cloud.facts'), 'utf8'), /^schedule demo$/m);

    const rb = r.run(['rollback', 'cloud']);
    assert.equal(rb.status, 0, rb.stderr);
    const out = rb.stdout;
    const disarm = out.indexOf('carlos secrets unset');
    assert.ok(out.indexOf('would run: carlos schedule rm') >= 0 && disarm > 0 && disarm < out.indexOf('enable\\ --now\\ lchat-cloud'), out);
    assert.match(out, /LCHAT_CARLOKU_TOKEN LCHAT_CARLOKU_PROVISION_TOKEN/);
    assert.match(out, /spaces created or reaped/);
  } finally { r.done(); }
});

test('cutover (cloud): a second instance and a bundle without the credentials are refused', () => {
  let r = rig('cloud', CLOUD_NOTE, { DNSIMPLE_TOKEN: DNSTOK, STUB_APP: 'eleven-cloud', STUB_SEALED: CLOUD_SEALED, STUB_OTHER_INSTANCE: '1' });
  try {
    const res = r.run(['cutover', 'cloud', '--to', '77.68.125.53', '--apply', '--host-suffix', '-2']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /must be the only one/);
    assert.ok(!r.calls().some((c) => c.cmd === 'ssh' && /stop|snapshot/.test(c.remote)), 'nothing touched');
  } finally { r.done(); }
  r = rig('cloud', CLOUD_NOTE, { DNSIMPLE_TOKEN: DNSTOK, STUB_APP: 'eleven-cloud', STUB_SEALED: 'LCHAT_ADMIN_TOKEN' });
  try {
    const res = r.run(['cutover', 'cloud', '--to', '77.68.125.53']);
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /no sealed LCHAT_CARLOKU_TOKEN/);
  } finally { r.done(); }
});

// 🤖 The operators' site never ran on a box, so nothing here may reach for one.
test('admin: operators sealed, cutover without a box, rollback only takes the name away', () => {
  const note = ['LCHAT_ADMIN_ORIGIN=https://admin.elevenmessenger.com', 'LCHAT_ADMIN_OPERATORS=Sam Byrne <sam@example.com>, Jo Park <jo@example.com>',
    'LCHAT_ADMIN_LINK_PUBLIC_KEY=PUBLICKEY=', 'LCHAT_ADMIN_CLOUD_TOKEN=REPORTsecret', 'LCHAT_ADMIN_INVITE_KEY=INVITEsecret'].join('\n');
  const r = rig('admin', note, { DNSIMPLE_TOKEN: DNSTOK, STUB_APP: 'eleven-admin', STUB_SEALED: 'LCHAT_ADMIN_OPERATORS LCHAT_ADMIN_CLOUD_TOKEN LCHAT_ADMIN_INVITE_KEY' });
  try {
    const app = r.run(['app', 'admin']);
    assert.equal(app.status, 0, app.stderr);
    assert.match(app.stdout, /deploy eleven-admin --no-instance-yet/);
    const env = r.run(['env', 'admin', '--apply']);
    assert.equal(env.status, 0, env.stderr);
    const argvs = () => r.calls().map((c) => c.argv.join(' ')).join('\n');
    for (const s of ['sam@example.com', 'REPORTsecret', 'INVITEsecret']) assert.ok(!argvs().includes(s) && !env.stdout.includes(s), s);
    assert.ok(r.calls().some((c) => c.argv.includes('LCHAT_SERVICE=admin') && c.argv.includes('LCHAT_ADMIN_LINK_PUBLIC_KEY=PUBLICKEY=')));
    assert.equal(r.calls().find((c) => c.argv.includes('LCHAT_ADMIN_OPERATORS')).stdin, 'Sam Byrne <sam@example.com>, Jo Park <jo@example.com>');

    const res = r.run(['cutover', 'admin', '--to', '77.68.125.53', '--apply']);
    assert.equal(res.status, 0, res.stderr + res.stdout);
    const at = (pred) => r.calls().findIndex(pred);
    const create = at((c) => c.argv[0] === 'instances' && c.argv[1] === 'create');
    const attach = at((c) => c.argv[0] === 'domains');
    const point = at((c) => c.cmd === 'curl' && c.dns && /"type":"A".*77\.68\.125\.53/.test(c.argv.join(' ')));
    assert.ok(create >= 0 && create < attach && attach < point, JSON.stringify({ create, attach, point }));
    assert.equal(r.run(['rollback', 'admin', '--apply']).status, 0);
    assert.notEqual(r.run(['retire', 'admin']).status, 0);
    assert.equal(r.run(['plan', 'admin']).status, 0);
    assert.ok(!r.calls().some((c) => c.cmd === 'ssh'), 'no box is ever reached');
  } finally { r.done(); }
});
