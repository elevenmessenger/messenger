// 🤖 ops carloku ai (deploy/ops-carloku-ai.sh) against stub carlos / bw / go.
// Nothing real is touched. What this pins:
//   - a dry run writes nothing;
//   - --apply that needs a key refuses inside an agent shell;
//   - switch seals the key (stdin only) BEFORE it flips LCHAT_AI_PROVIDER,
//     and the key never reaches argv or the verb's output;
//   - rollback flips the provider alone: no Bitwarden, no key written;
//   - probe hands the key to the live test through its environment only.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync, mkdirSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

const KEY = 'tx-SECRET-key-0123456789';

const PRELUDE = `#!/usr/bin/env node
const fs=require('fs'),path=require('path');const D=process.env.STUB_DIR;
const argv=process.argv.slice(2);const all=argv.join(' ');
const stdin=()=>{try{return fs.readFileSync(0,'utf8')}catch{return ''}};
const log=(cmd,extra)=>fs.appendFileSync(path.join(D,'calls.log'),JSON.stringify({cmd,argv,...extra})+'\\n');
`;
const STUBS = {
  carlos: `
if(argv[0]==='secrets'&&argv[1]==='set'){log('carlos',{stdin:stdin()});process.exit(0)}
log('carlos');
if(all.startsWith('env list')){console.log('KEY VALUE');console.log('LCHAT_SPACE_DOMAIN 11ch.at');if(process.env.STUB_PROVIDER)console.log('LCHAT_AI_PROVIDER '+process.env.STUB_PROVIDER)}
else if(all.startsWith('secrets list')){console.log('KEY');for(const k of (process.env.STUB_SEALED||'').split(' ').filter(Boolean))console.log(k)}
else if(all.startsWith('sidecars ls')){console.log('NAME STATE');console.log('x9-k running')}
else if(all.startsWith('sidecars logs')){console.log('bot: model provider tensorx at https://api.tensorx.ai (model z-ai/glm-5.3, classifier deepseek/deepseek-v4-flash-0731)')}
`,
  bw: `log('bw');
if(argv[0]==='status')console.log(JSON.stringify({status:'unlocked'}));
else if(argv[0]==='sync'){}
else if(argv[0]==='list'){const q=argv[argv.indexOf('--search')+1];console.log(JSON.stringify([{id:'k1',name:q}]))}
else if(argv[0]==='get'&&argv[2]==='k1')console.log(JSON.stringify({login:{password:'${KEY}'}}));
else process.exit(4);
`,
  go: `log('go',{env:{key:process.env.TENSORX_API_KEY,provider:process.env.LCHAT_AI_PROVIDER,live:process.env.LCHAT_LIVE_AI_TEST}});console.log('--- PASS: TestLiveProvider')`,
};

function rig(extraEnv = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'ops-ai-'));
  const home = join(dir, 'home'); mkdirSync(home);
  for (const [n, body] of Object.entries(STUBS)) writeFileSync(join(dir, n), PRELUDE + body, { mode: 0o755 });
  const run = (args, extra = {}) => spawnSync('bash', [resolve('deploy/ops-carloku-ai.sh'), ...args], {
    encoding: 'utf8',
    env: { ...process.env, PATH: dir + ':' + process.env.PATH, STUB_DIR: dir, HOME: home,
      CARLOKU_AI_TEST: '1', CARLOKU_AI_GO: join(dir, 'go'), BW_SESSION: 'sess', CLAUDECODE: '', ...extraEnv, ...extra },
  });
  const calls = () => (existsSync(join(dir, 'calls.log')) ? readFileSync(join(dir, 'calls.log'), 'utf8') : '')
    .split('\n').filter(Boolean).map((l) => JSON.parse(l));
  return { run, calls, done: () => rmSync(dir, { recursive: true, force: true }) };
}
const writes = (calls) => calls.filter((c) => c.cmd === 'carlos' && (c.argv[0] === 'secrets' || c.argv[0] === 'env') && c.argv[1] === 'set');

test('switch dry run writes nothing', () => {
  const r = rig();
  try {
    const res = r.run(['switch', 'tensorx']);
    assert.equal(res.status, 0, res.stderr);
    assert.equal(writes(r.calls()).length, 0);
    assert.ok(!r.calls().some((c) => c.cmd === 'bw'), 'a dry run reads no key');
    assert.match(res.stdout, /would run: printf <key from Bitwarden> \| carlos secrets set .* TENSORX_API_KEY -/);
    assert.match(res.stdout, /LCHAT_AI_PROVIDER=tensorx/);
  } finally { r.done(); }
});

test('switch --apply refuses inside an agent shell', () => {
  const r = rig();
  try {
    const res = r.run(['switch', 'tensorx', '--apply'], { CARLOKU_AI_TEST: '', CLAUDECODE: '1' });
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, /own-terminal verb/);
    assert.equal(writes(r.calls()).length, 0);
    assert.ok(!r.calls().some((c) => c.cmd === 'bw'));
  } finally { r.done(); }
});

test('switch --apply seals the key by stdin, then flips the provider', () => {
  const r = rig({ STUB_SEALED: 'ANTHROPIC_API_KEY' });
  try {
    const res = r.run(['switch', 'tensorx', '--apply']);
    assert.equal(res.status, 0, res.stderr);
    const w = writes(r.calls());
    assert.equal(w.length, 2);
    assert.deepEqual(w[0].argv.slice(-2), ['TENSORX_API_KEY', '-']);
    assert.equal(w[0].stdin, KEY);
    assert.ok(w[0].argv.includes('eleven-bots') && w[0].argv.includes('eleven'));
    assert.deepEqual(w[1].argv.slice(0, 2), ['env', 'set']);
    assert.equal(w[1].argv.at(-1), 'LCHAT_AI_PROVIDER=tensorx');
    const argvs = r.calls().map((c) => c.argv.join(' ')).join('\n');
    assert.ok(!argvs.includes(KEY), 'key on argv');
    assert.ok(!res.stdout.includes(KEY) && !res.stderr.includes(KEY), 'key printed');
  } finally { r.done(); }
});

test('rollback flips the provider alone', () => {
  const r = rig({ STUB_PROVIDER: 'tensorx', STUB_SEALED: 'ANTHROPIC_API_KEY TENSORX_API_KEY' });
  try {
    const res = r.run(['rollback', '--apply'], { CARLOKU_AI_TEST: '', CLAUDECODE: '1' });
    assert.equal(res.status, 0, res.stderr);
    const w = writes(r.calls());
    assert.equal(w.length, 1);
    assert.equal(w[0].argv.at(-1), 'LCHAT_AI_PROVIDER=anthropic');
    assert.ok(!r.calls().some((c) => c.cmd === 'bw'), 'rollback needs no key');
  } finally { r.done(); }
});

test('probe passes the key through the environment only', () => {
  const r = rig();
  try {
    const res = r.run(['probe', 'tensorx']);
    assert.equal(res.status, 0, res.stderr);
    const go = r.calls().find((c) => c.cmd === 'go');
    assert.deepEqual(go.env, { key: KEY, provider: 'tensorx', live: '1' });
    assert.ok(go.argv.includes('^TestLiveProvider$') && go.argv.includes('./internal/bot'));
    assert.ok(!go.argv.join(' ').includes(KEY));
    assert.ok(!res.stdout.includes(KEY) && !res.stderr.includes(KEY));
    assert.equal(writes(r.calls()).length, 0, 'a probe changes nothing on Carloku');
  } finally { r.done(); }
});

test('status names the provider, key names and each sidecar line', () => {
  const r = rig({ STUB_PROVIDER: 'tensorx', STUB_SEALED: 'TENSORX_API_KEY' });
  try {
    const res = r.run(['status']);
    assert.equal(res.status, 0, res.stderr);
    assert.match(res.stdout, /LCHAT_AI_PROVIDER=tensorx/);
    assert.match(res.stdout, /TENSORX_API_KEY sealed/);
    assert.match(res.stdout, /ANTHROPIC_API_KEY not set/);
    assert.match(res.stdout, /x9-k: bot: model provider tensorx/);
  } finally { r.done(); }
});
