import { afterEach, it } from 'node:test';
import assert from 'node:assert/strict';
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';

const script = new URL('../scripts/release.sh', import.meta.url);
const dirs = [];
afterEach(() => { for (const dir of dirs.splice(0)) rmSync(dir, { recursive: true, force: true }); });

function run(mode = '', args = ['v0.1.0']) {
  const dir = mkdtempSync(join(tmpdir(), 'crosspoint-release-'));
  dirs.push(dir);
  mkdirSync(join(dir, 'scripts'));
  mkdirSync(join(dir, 'bin'));
  copyFileSync(script, join(dir, 'scripts/release.sh'));
  const fake = `#!/usr/bin/env node
const fs = require('node:fs');
const path = require('node:path');
const command = path.basename(process.argv[1]);
const args = process.argv.slice(2);
const mode = process.env.RELEASE_TEST_MODE;
const log = { command, args };
if (command === 'gh' && args[0] === 'release') log.notes = fs.readFileSync(args[args.indexOf('--notes-file') + 1], 'utf8');
fs.appendFileSync(process.env.RELEASE_TEST_LOG, JSON.stringify(log) + '\\n');
if (command === 'git') {
  if (args[0] === 'status' && mode === 'dirty') console.log(' M file');
  if (args[0] === 'show-ref') process.exit(mode === 'local-tag' ? 0 : 1);
  if (args[0] === 'rev-parse') console.log('a'.repeat(40));
  if (args[0] === 'ls-remote' && mode === 'remote-tag') console.log('a'.repeat(40) + ' refs/tags/v0.1.0');
}
if (command === 'gh') {
  if (args[0] === 'repo') console.log('owner/crosspoint-koreader-plugin');
  if (args[0] === 'api' && mode === 'unpushed') process.exit(1);
}
if (command === 'npm') {
  if ((mode === 'test-failed' && args[1] === 'test:lua') || (mode === 'build-failed' && args[1] === 'build')) process.exit(1);
  if (args[1] === 'build') { fs.mkdirSync('dist'); fs.writeFileSync('dist/crosspoint-koreader.zip', 'test fixture'); }
}
`;
  for (const name of ['git', 'npm', 'gh']) writeFileSync(join(dir, 'bin', name), fake, { mode: 0o755 });
  const log = join(dir, 'calls.jsonl');
  const result = spawnSync('bash', [join(dir, 'scripts/release.sh'), ...args], {
    encoding: 'utf8', env: { ...process.env, PATH: `${join(dir, 'bin')}:${process.env.PATH}`,
      RELEASE_TEST_MODE: mode, RELEASE_TEST_LOG: log },
  });
  let calls = [];
  try { calls = readFileSync(log, 'utf8').trim().split('\n').map(s => JSON.parse(s)); } catch { /* no commands for bad arguments */ }
  return { result, calls };
}

it('tests and packages before creating the exact tagged release with its ZIP and instructions', () => {
  const { result, calls } = run();
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(calls.filter(c => c.command === 'npm').map(c => c.args), [['run', 'test:lua'], ['run', 'build']]);
  const release = calls.at(-1);
  assert.equal(release.command, 'gh');
  assert.deepEqual(release.args.slice(0, 4), ['release', 'create', 'v0.1.0', 'dist/crosspoint-koreader.zip']);
  assert.ok(release.args.includes('--latest'));
  assert.equal(release.args[release.args.indexOf('--target') + 1], 'a'.repeat(40));
  assert.equal(release.args[release.args.indexOf('--repo') + 1], 'owner/crosspoint-koreader-plugin');
  assert.equal(release.args[release.args.indexOf('--title') + 1], 'CrossPoint Sync for KOReader 0.1.0');
  assert.ok(release.notes.includes('owner/crosspoint-koreader-plugin/blob/v0.1.0/crosspoint.koplugin/README.md'));
});

for (const mode of ['dirty', 'local-tag', 'remote-tag', 'unpushed', 'test-failed', 'build-failed']) {
  it(`never publishes when ${mode}`, () => {
    const { result, calls } = run(mode);
    assert.notEqual(result.status, 0);
    assert.equal(calls.some(c => c.command === 'gh' && c.args[0] === 'release'), false);
  });
}

for (const args of [[], ['koreader-v0.1.0'], ['v0.1.0', 'extra']]) {
  it(`rejects invalid tag arguments ${JSON.stringify(args)}`, () => {
    const { result, calls } = run('', args);
    assert.equal(result.status, 1);
    assert.ok(result.stderr.includes('Usage:'));
    assert.deepEqual(calls, []);
  });
}
