// 🤖 ops admin (deploy/ops-admin.sh) against stub bw / carlos / curl / dig /
// git / lchat and the two verbs it calls. Nothing real is touched. What this
// pins:
//   - without --apply nothing is written anywhere, and Bitwarden isn't opened;
//   - with it, the order: vault, app, the site's settings, cloud, home, and
//     the public name last;
//   - who holds what: home gets a hash and never the key, the private link key
//     stays in its own note, and no secret reaches a command line or the
//     output;
//   - running it again changes nothing, and --rotate changes all three keys;
//   - a cloud or home that doesn't come back is put back, and the site never
//     gets its name;
//   - the own-terminal guard, and the input checks, come before anything moves.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, rmSync, existsSync, readdirSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync, execFileSync } from 'node:child_process';
import { createHash } from 'node:crypto';

const OPS = 'Sam Byrne <sam@example.com>, Jo Park <jo@example.com>';
const which = (c) => execFileSync('sh', ['-c', `command -v ${c}`], { encoding: 'utf8' }).trim();
const real = { REAL_JQ: which('jq'), REAL_OPENSSL: which('openssl') };
const CLOUD_ENV = 'LCHAT_CLOUD_BASE_DOMAIN=11ch.at\nLCHAT_STRIPE_SECRET_KEY=sk_live_STRIPEsecret';
const HOME_ENV = 'LCHAT_HOME_ORIGIN=https://home.elevenmessenger.com\nLCHAT_HOME_SPACE_INVITE_KEY=SPACEINVITEsecret';

const PRELUDE = `#!/usr/bin/env node
const fs=require('fs'),path=require('path'),crypto=require('crypto');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2),all=argv.join(' ');
const stdin=()=>{try{return fs.readFileSync(0,'utf8')}catch{return ''}};
const read=(f)=>{const p=path.join(D,f);return fs.existsSync(p)?fs.readFileSync(p,'utf8'):''};
const write=(f,v)=>fs.writeFileSync(path.join(D,f),v);
const log=(cmd)=>fs.appendFileSync(path.join(D,'argv.log'),JSON.stringify({cmd,argv})+'\\n');
const seq=(e)=>fs.appendFileSync(path.join(D,'seq.log'),e+'\\n');
const line=(f,k)=>(read(f).split('\\n').find(l=>l.startsWith(k+'='))||'').slice(k.length+1);
`;
const STUBS = {
  // The vault: one file per note, "note:<name>".
  bw: `log('bw');const [a,b,c]=argv;const names=()=>fs.readdirSync(D).filter(f=>f.startsWith('note:')).map(f=>f.slice(5));
if(a==='status')console.log(JSON.stringify({status:'unlocked'}));
else if(a==='sync'){}
else if(a==='list')console.log(JSON.stringify(names().filter(n=>n.includes(argv[3])).map(n=>({id:'id-'+n,name:n}))));
else if(a==='get'&&b==='template')console.log(JSON.stringify({type:1,name:'',notes:'',login:{}}));
else if(a==='get')console.log(JSON.stringify({id:c,name:c.slice(3),notes:read('note:'+c.slice(3))}));
else if(a==='encode')process.stdout.write(Buffer.from(stdin()).toString('base64'));
else if(a==='edit'||a==='create'){const i=JSON.parse(Buffer.from(stdin(),'base64').toString());write('note:'+i.name,i.notes);seq('note '+i.name)}
else process.exit(3);`,
  // ops carloku service <verb> <svc>: a bundle is a copy of its note.
  service: `log('service');const [verb,svc]=argv;if(!argv.includes('--apply'))process.exit(9);seq(verb+' '+svc);
if(verb==='env')write('bundle:'+svc,read('note:'+svc+'.env'));
if(verb==='app')write('app','1');
if(verb==='cutover'){write('instance','1');if(process.env.STUB_CUTOVER_FAILS)process.exit(1);write('up','1')}`,
  spaceinvite: `log('spaceinvite');seq('spaceinvite '+all);write('signs','1')`,
  carlos: `log('carlos');
if(all.startsWith('apps list')){console.log('APP STATE');console.log('eleven-home live');if(read('app'))console.log('eleven-admin live')}
else if(all.startsWith('instances list')){console.log('HOST');if(read('instance'))console.log('eleven-admin.bdr.oncarlos.com edge')}
else if(argv[0]==='restart'){const s=argv[argv.indexOf('--environment')+1];write('live:'+s,process.env.STUB_STUCK===s?'':read('bundle:'+s));seq('restart '+s)}
else if(argv[1]==='unset')seq('unset '+argv.at(-1));
else process.exit(4);`,
  curl: `log('curl');const url=argv.find(x=>x.startsWith('http'));const key=argv.includes('-H')?stdin().trim().replace('Authorization: Bearer ',''):'';
const out=(code,body)=>{if(argv.includes('-w'))process.stdout.write(String(code));else if(code===200)process.stdout.write(body);process.exit(code===200||!argv.includes('-fsS')?0:22)};
if(url.includes('admin.elevenmessenger.com'))read('up')?out(200,'ok abc1234\\n'):process.exit(6);
if(url.endsWith('/healthz'))out(200,'ok abc1234\\n');
if(url.endsWith('/api/report'))out(key&&key===line('live:cloud','LCHAT_CLOUD_REPORT_TOKEN')?200:401,'{}');
if(url.includes('/api/space-invites/'))out(200,JSON.stringify({ok:false,reason:read('signs')?'invalid':'unavailable'}));
if(url.includes('/api/operator/space-invites')){const h=line('live:home','LCHAT_HOME_INVITE_SEND_KEY_SHA256');
  out(!h?404:key&&crypto.createHash('sha256').update(key).digest('hex')===h?200:401,'{"used":[]}')}
process.exit(7);`,
  dig: `if(all.includes(' home.elevenmessenger.com')||(all.includes(' admin.')&&read('up')))console.log('192.0.2.7')`,
  git: `log('git');if(all.includes('status --porcelain')&&process.env.STUB_DIRTY)console.log(' M x');
if(all.includes('cat-file')&&all.includes(process.env.STUB_MISSING||'nothing'))process.exit(1)`,
  lchat: `log('lchat');if(argv[1]==='keygen'){const n=crypto.randomBytes(32).toString('base64');fs.writeFileSync(argv[3],n+'\\n',{flag:'wx'});console.log('LCHAT_ADMIN_LINK_PUBLIC_KEY=PUB'+n.slice(0,8))}
else if(argv[1]==='operator-link'){write('linkkey',process.env.LCHAT_ADMIN_LINK_PRIVATE_KEY);console.log('https://admin.example/join#code')}`,
  sleep: ``,
  openssl: `log('openssl');const r=require('child_process').spawnSync(process.env.REAL_OPENSSL,argv,{input:argv[0]==='rand'?'':stdin()});process.stdout.write(r.stdout)`,
  jq: `log('jq');const r=require('child_process').spawnSync(process.env.REAL_JQ,argv,{input:argv.includes('-n')?'':stdin(),env:process.env});process.stdout.write(r.stdout);process.stderr.write(r.stderr);process.exit(r.status)`,
};

function rig() {
  const dir = mkdtempSync(join(tmpdir(), 'ops-admin-'));
  const scratch = join(dir, 'scratch'); mkdirSync(scratch);
  for (const [n, body] of Object.entries(STUBS)) writeFileSync(join(dir, n), PRELUDE + body, { mode: 0o755 });
  const put = (f, v) => writeFileSync(join(dir, f), v);
  const get = (f) => (existsSync(join(dir, f)) ? readFileSync(join(dir, f), 'utf8') : '');
  put('note:cloud.env', CLOUD_ENV); put('note:home.env', HOME_ENV);
  put('bundle:cloud', CLOUD_ENV); put('live:cloud', CLOUD_ENV); put('live:home', HOME_ENV);
  const run = (args, env = {}) => spawnSync('sh', [resolve('deploy/ops-admin.sh'), ...args], {
    encoding: 'utf8',
    env: {
      PATH: `${dir}:${process.env.PATH}`, HOME: dir, TMPDIR: scratch, STUB_DIR: dir, ...real, LCHAT_OPS_ADMIN_TEST: '1',
      LCHAT_OPS_ADMIN_SERVICE_SH: join(dir, 'service'), LCHAT_OPS_ADMIN_SPACEINVITE_SH: join(dir, 'spaceinvite'),
      LCHAT_OPS_ADMIN_BIN: join(dir, 'lchat'), ...env,
    },
  });
  const val = (f, k) => (get(f).split('\n').find((l) => l.startsWith(k + '=')) || '').slice(k.length + 1);
  const seq = () => get('seq.log').trim().split('\n').filter(Boolean);
  return { dir, scratch, put, get, run, val, seq };
}
const withRig = (fn) => () => { const r = rig(); try { fn(r); } finally { rmSync(r.dir, { recursive: true, force: true }); } };
const secrets = (r) => [r.val('note:admin.env', 'LCHAT_ADMIN_CLOUD_TOKEN'), r.val('note:admin.env', 'LCHAT_ADMIN_INVITE_KEY'), r.get('note:admin-link.key').trim()];

test('without --apply it prints every step and does none, even in an agent shell', withRig((r) => {
  const res = r.run(['setup', '--operators', OPS], { LCHAT_OPS_ADMIN_TEST: '', CLAUDECODE: '1' });
  assert.equal(res.status, 0, res.stderr);
  assert.match(res.stdout, /^DRY RUN/);
  for (const want of ['create eleven-admin on', 'admin.elevenmessenger.com → 192.0.2.7', 'LCHAT_CLOUD_REPORT_TOKEN',
    'LCHAT_HOME_INVITE_SEND_KEY_SHA256', 'team@elevenmessenger.com', 'first: ops spaceinvite configure', '2 operator(s) given']) {
    assert.ok(res.stdout.includes(want), want);
  }
  assert.ok(!res.stdout.includes('sam@example.com'), 'no operator address in the output');
  assert.deepEqual(r.seq(), [], 'nothing written');
  const log = r.get('argv.log');
  assert.ok(!log.includes('"cmd":"bw"') && !log.includes('"cmd":"service"'), 'no vault and no verbs');
}));

test('setup --apply: the order, and who ends up holding what', withRig((r) => {
  const res = r.run(['setup', '--operators', OPS, '--apply']);
  assert.equal(res.status, 0, res.stderr + res.stdout);
  assert.deepEqual(r.seq(), ['note admin-link.key', 'note admin.env', 'app admin', 'env admin',
    'note cloud.env', 'env cloud', 'restart cloud', 'spaceinvite configure', 'note home.env', 'env home', 'restart home', 'cutover admin']);
  const [token, invite, link] = secrets(r);
  assert.ok(token.length >= 40 && invite.length >= 40 && link.length >= 40 && token !== invite);
  assert.equal(r.val('note:admin.env', 'LCHAT_ADMIN_OPERATORS'), OPS);
  assert.equal(r.val('note:cloud.env', 'LCHAT_CLOUD_REPORT_TOKEN'), token);
  assert.equal(r.val('note:home.env', 'LCHAT_HOME_INVITE_SEND_KEY_SHA256'), createHash('sha256').update(invite).digest('hex'));
  assert.equal(r.val('note:home.env', 'LCHAT_HOME_INVITE_REPLY_TO'), 'team@elevenmessenger.com');
  assert.ok(!r.get('note:home.env').includes(invite), 'home never gets the key');
  for (const f of ['note:admin.env', 'note:cloud.env', 'note:home.env']) assert.ok(!r.get(f).includes(link), 'the link key stays in its own note');
  assert.ok(r.get('note:cloud.env').startsWith(CLOUD_ENV) && r.get('note:home.env').startsWith(HOME_ENV), 'the rest of each note survives');
  for (const s of [token, invite, link, 'sk_live_STRIPEsecret', 'SPACEINVITEsecret']) {
    assert.ok(!r.get('argv.log').includes(s), 'secret on a command line');
    assert.ok(!(res.stdout + res.stderr).includes(s), 'secret printed');
  }
  assert.deepEqual(readdirSync(r.scratch), [], 'no key left on disk');
}));

test('again: nothing changes but a restart; --rotate replaces all three keys', withRig((r) => {
  assert.equal(r.run(['setup', '--operators', OPS, '--reply-to', 'hello@example.com', '--apply']).status, 0);
  const before = secrets(r); const vault = r.get('note:admin.env');
  r.put('seq.log', '');
  let res = r.run(['setup', '--apply']);
  assert.equal(res.status, 0, res.stderr);
  assert.deepEqual(r.seq(), ['env admin', 'restart admin']);
  assert.equal(r.get('note:admin.env'), vault);
  assert.equal(r.val('note:home.env', 'LCHAT_HOME_INVITE_REPLY_TO'), 'hello@example.com', 'the kept address wins over the default');
  res = r.run(['setup', '--rotate', '--apply']);
  assert.equal(res.status, 0, res.stderr);
  secrets(r).forEach((s, i) => assert.ok(s && s !== before[i], 'key ' + i));
  assert.equal(r.val('note:admin.env', 'LCHAT_ADMIN_OPERATORS'), OPS, 'the list is kept');
}));

for (const stuck of ['cloud', 'home']) {
  test(`${stuck} that doesn't come back is put back, and the site gets no name`, withRig((r) => {
    r.put('signs', '1');
    const was = r.get(`note:${stuck}.env`);
    const res = r.run(['setup', '--operators', OPS, '--apply'], { STUB_STUCK: stuck });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, new RegExp(`putting ${stuck} back`));
    assert.equal(r.get(`note:${stuck}.env`), was);
    assert.ok(r.seq().some((s) => s.startsWith('unset LCHAT_')), 'the new setting is taken out of the bundle');
    assert.ok(!r.seq().includes('cutover admin'));
  }));
}

test('a stopped cutover is picked up, not started over', withRig((r) => {
  assert.notEqual(r.run(['setup', '--operators', OPS, '--apply'], { STUB_CUTOVER_FAILS: '1' }).status, 0);
  const keys = secrets(r);
  const res = r.run(['setup', '--apply']);
  assert.equal(res.status, 0, res.stderr);
  assert.deepEqual(secrets(r), keys);
  const cut = r.get('argv.log').split('\n').filter((l) => l.includes('"cutover"'));
  assert.ok(!cut[0].includes('--resume') && cut[1].includes('--resume'));
}));

test('link: for someone on the list only, key in the environment, link on stdout', withRig((r) => {
  assert.equal(r.run(['setup', '--operators', OPS, '--apply']).status, 0);
  let res = r.run(['link', 'stranger@example.com']);
  assert.notEqual(res.status, 0);
  assert.match(res.stderr, /isn't on the operator list/);
  res = r.run(['link', 'Sam@example.com', '--replace']);
  assert.equal(res.status, 0, res.stderr);
  assert.equal(res.stdout, 'https://admin.example/join#code\n');
  assert.equal(r.get('linkkey').trim(), r.get('note:admin-link.key').trim());
  assert.ok(!r.get('argv.log').includes(secrets(r)[2]), 'the key never reaches a command line');
  assert.match(r.get('argv.log'), /"operator-link","--origin","https:\/\/admin\.elevenmessenger\.com","--email","Sam@example\.com","--replace"/);
}));

test('refusals, all before anything moves', withRig((r) => {
  const no = (args, env, why) => {
    const res = r.run(args, env);
    assert.notEqual(res.status, 0, args.join(' '));
    assert.match(res.stderr, why);
    assert.deepEqual(r.seq(), [], args.join(' '));
  };
  const agent = { LCHAT_OPS_ADMIN_TEST: '', CLAUDECODE: '1' };
  no(['setup', '--operators', OPS, '--apply'], agent, /refusing inside an agent shell/);
  no(['link', 'sam@example.com'], agent, /refusing inside an agent shell/);
  no(['setup', '--operators', OPS, '--apply'], { LCHAT_OPS_ADMIN_TEST: '' }, /needs a terminal/);
  assert.ok(!r.get('argv.log').includes('"cmd":"bw"'), 'the vault was never opened');
  no(['setup', '--apply'], {}, /first setup needs --operators/);
  no(['setup', '--operators', 'sam@example.com', '--apply'], {}, /must be a list like/);
  no(['setup', '--operators', 'Sam "S" <sam@example.com>', '--apply'], {}, /must be a list like/);
  no(['setup', '--operators', OPS, '--reply-to', 'nobody', '--apply'], {}, /must be an email address/);
  no(['setup', '--operators', OPS, '--apply'], { STUB_DIRTY: '1' }, /clean checkout of main/);
  no(['setup', '--operators', OPS, '--apply'], { STUB_MISSING: ':home/invitesend.go' }, /home isn't on a build/);
  r.put('note:admin.env', '');
  no(['setup', '--operators', OPS, '--apply'], {}, /reads as empty/);
}));
