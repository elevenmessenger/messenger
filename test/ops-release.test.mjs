// 🤖 ops publish / promote / ship (deploy/ops-release.sh) and the script under
// them (deploy/release-server.sh): asking for help, or a flag they don't know,
// prints the usage line and does nothing. `ops publish --help` once published
// a real release. Every tool that could touch anything is a stub that only
// writes down that it was called, so nothing real can happen here either.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync, readFileSync, existsSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { spawnSync } from 'node:child_process';

const OPS = resolve('deploy/ops');
const SERVER = resolve('deploy/release-server.sh');
const TOOLS = ['git', 'gh', 'go', 'ssh', 'bw', 'aws', 'security', 'jq', 'curl', 'mktemp'];

function run(cmd, args) {
  const dir = mkdtempSync(join(tmpdir(), 'ops-release-'));
  try {
    for (const t of TOOLS) {
      writeFileSync(join(dir, t), `#!/bin/sh\necho "${t} $*" >> "${dir}/calls"\nexit 1\n`, { mode: 0o755 });
    }
    const r = spawnSync(cmd, args, {
      encoding: 'utf8',
      timeout: 20000,
      env: { HOME: dir, PATH: `${dir}:/usr/bin:/bin`, LCHAT_BOXES: 'stub-box', LCHAT_BOX: 'stub-box' },
    });
    const calls = existsSync(join(dir, 'calls')) ? readFileSync(join(dir, 'calls'), 'utf8') : '';
    return { ...r, calls };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

for (const [name, cmd] of [['ops', OPS], ['release-server.sh', SERVER]]) {
  for (const verb of ['publish', 'promote', 'ship']) {
    test(`${name} ${verb}: help prints usage and does nothing`, () => {
      for (const args of [['--help'], ['-h'], ['notes', '--help'], ['0842dea2', 'edge', '-h']]) {
        const r = run(cmd, [verb, ...args]);
        assert.equal(r.status, 0, r.stderr);
        assert.match(r.stdout, /^usage: .*publish \[notes/);
        assert.equal(r.calls, '', `${verb} ${args.join(' ')} ran something`);
      }
    });
    test(`${name} ${verb}: an unknown flag stops it`, () => {
      for (const args of [['--dry-run'], ['-n'], ['0842dea2', 'edge', '--force'], ['--expedit']]) {
        const r = run(cmd, [verb, ...args]);
        assert.equal(r.status, 2);
        assert.match(r.stderr, /unknown flag -/);
        assert.match(r.stderr, /usage: /);
        assert.equal(r.calls, '', `${verb} ${args.join(' ')} ran something`);
      }
    });
  }
}

test('ordinary words and --expedite still get through', () => {
  assert.match(run(OPS, ['publish', 'Fix sign-in - at last (#1)']).calls, /^git /);
  assert.match(run(OPS, ['promote', '0842dea2', 'edge']).calls, /mktemp|security|gh|go/);
  assert.match(run(OPS, ['ship', '--expedite']).calls, /ssh stub-box .*--ignore-bake|mktemp/);
  assert.match(run(OPS, ['publish', '--expedite']).stderr, /unknown flag --expedite/);
});
