import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';

const cli = fileURLToPath(new URL('../bin/ocx.mjs', import.meta.url));

function fixture(t, withOmp = false) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'ocx native '));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const bin = path.join(root, 'bin');
  fs.mkdirSync(bin);
  const state = path.join(root, '.ocx-export');
  const catalog = path.join(root, '.codex', 'opencodex-catalog.json');
  fs.mkdirSync(path.dirname(catalog));
  fs.mkdirSync(path.join(root, '.claude'));
  fs.writeFileSync(path.join(root, '.claude', 'settings.json'), JSON.stringify({ env: { ANTHROPIC_AUTH_TOKEN: 'old-private-token' } }));
  fs.writeFileSync(path.join(root, '.codex', 'config.toml'), 'model = "old"');
  fs.writeFileSync(catalog, JSON.stringify({ models: [{ slug: 'old' }, { slug: 'same', limit: 1 }] }));
  const fake = `const fs = require('node:fs');
const args = process.argv.slice(2);
const mode = process.env.MODE;
fs.appendFileSync('calls', JSON.stringify(args) + '\\n');
if (args[0] === 'connect') {
  if (mode === 'bad-json') console.log('private-diagnostic');
  else if (mode === 'failed') process.exit(1);
  else console.log(JSON.stringify({
    state: ['invalid','disconnected'].includes(mode) ? mode : 'connected',
    selectedClients: mode === 'managed-omp' ? ['omp'] : ['codex', 'claude'], apiKeyId: 'private-id', serverUrl: 'https://hub.example',
    ...(mode === 'link' ? { transport: 'link', link: { linkId: 'lnk_0123456789abcdef' } } : {})
  }));
} else if (args[0] === 'capabilities') {
  console.log(JSON.stringify({ capabilities: mode === 'old' ? [] : [{ invocation: 'ocx sync',
    flags: [{ name: '--expect-hub-key' }, { name: '--expect-link' }] }] }));
} else if (args[0] === 'sync') {
  console.error('private-diagnostic');
  if (mode === 'mismatch') process.exit(5);
  if (mode === 'stale') console.log('stale');
  fs.writeFileSync('.claude/settings.json', JSON.stringify({ env: { ANTHROPIC_AUTH_TOKEN: 'new-private-token' } }));
  fs.writeFileSync('.codex/config.toml', 'model = "new"');
  fs.writeFileSync('.codex/opencodex-catalog.json', JSON.stringify({
    models: [{ slug: 'new' }, { slug: 'same', limit: 2 }]
  }));
} else process.exit(2);`;
  function install(name, script) {
    if (process.platform === 'win32') {
      fs.writeFileSync(path.join(bin, name + '.cjs'), script);
      fs.writeFileSync(path.join(bin, name + '.cmd'), '@"' + process.execPath + '" "%~dp0' + name + '.cjs" %*\r\n');
    } else fs.writeFileSync(path.join(bin, name), '#!' + process.execPath + '\n' + script, { mode: 0o755 });
  }
  install('ocx', fake);
  const ompHome = path.join(root, '.omp', 'agent');
  const files = { 'models.yml': 'providers:\n  custom:\n    apiKey: private-token\n', 'config.yml': 'modelRoles:\n  judge: custom/judge\n' };
  if (withOmp) {
    fs.mkdirSync(ompHome, { recursive: true });
    for (const [file, value] of Object.entries(files)) fs.writeFileSync(path.join(ompHome, file), value);
    install('omp', `const fs = require('node:fs');
const args = process.argv.slice(2);
fs.appendFileSync('calls', JSON.stringify(args) + '\\n');
if (process.env.MODE === 'omp-error') { console.error('private-token'); process.exit(1); }
const id = args[1] === 'ls' ? 'before' : 'after';
console.log(JSON.stringify({ models: [{ provider: 'custom', id }] }));`);
  }
  return (args, mode = 'hub') => {
    fs.rmSync(path.join(root, 'calls'), { force: true });
    const result = spawnSync(process.execPath, [cli, ...args], { cwd: root, encoding: 'utf8',
      env: { HOME: root, USERPROFILE: root, PATH: bin, SystemRoot: process.env.SystemRoot,
        OCX_STATE_HOME: state, OCX_NONINTERACTIVE: '1', MODE: mode } });
    const output = result.stdout + result.stderr;
    assert.doesNotMatch(output, /private-id|private-diagnostic|private-token/);
    const calls = fs.readFileSync(path.join(root, 'calls'), 'utf8').trim().split('\n').map(line => JSON.parse(line));
    assert.deepEqual(calls[0], ['connect', 'status', '--json']);
    assert.equal(fs.existsSync(path.join(state, 'integrations.json')), false);
    if (withOmp) for (const [file, value] of Object.entries(files)) assert.equal(fs.readFileSync(path.join(ompHome, file), 'utf8'), value);
    return { status: result.status, output, calls, state };
  };
}

test('independent OMP refresh uses installed providers only, with or without a connected hub', t => {
  const run = fixture(t, true);
  const args = ['apply', '--client', 'omp'];
  const preview = run([...args, '--dry-run']);
  assert.equal(preview.status, 0, preview.output);
  assert.equal(preview.calls.length, 1);
  for (const mode of ['hub', 'disconnected']) {
    const r = run(args, mode);
    assert.equal(r.status, 0, r.output);
    assert.deepEqual(r.calls.slice(1), [['models', 'ls', '--json'], ['models', 'refresh', '--json']]);
    assert.match(r.output, /custom/);
    assert.match(r.output, /добавлены[^\n]*\s+after/);
    assert.match(r.output, /удалены[^\n]*\s+before/);
  }
  const failed = run(args, 'omp-error');
  assert.notEqual(failed.status, 0);
  assert.equal(failed.calls.length, 2);
  const managed = run(args, 'managed-omp');
  assert.equal(managed.status, 0, managed.output);
  assert.deepEqual(managed.calls.slice(1), [['capabilities', '--json'], ['sync', '--expect-hub-key', 'private-id']]);
});

test('mixed apply runs native sync once then refreshes independent OMP once', t => {
  const run = fixture(t, true);
  const args = ['apply', '--client', 'codex', '--client', 'claude', '--client', 'omp'];
  const r = run(args);
  assert.equal(r.status, 0, r.output);
  assert.deepEqual(r.calls.map(args => args[0]), ['connect', 'capabilities', 'sync', 'models', 'models']);
  const failed = run(args, 'mismatch');
  assert.notEqual(failed.status, 0);
  assert.equal(failed.calls.at(-1)[0], 'sync');
});

test('connected status and preview never sync or require a standalone key', t => {
  const run = fixture(t);
  for (const args of [[], ['status'], ['sync', '--dry-run'], ['apply', '--client', 'codex', '--dry-run']]) {
    const { status, output, calls, state } = run(args);
    assert.equal(status, 0, output);
    assert.match(output, /hub.example/);
    assert.match(output, /codex, claude/);
    assert.equal(calls.some(args => args[0] === 'sync'), false);
    assert.equal(fs.existsSync(state), false);
  }
});

test('apply delegates once with the hub identity and reports actual model changes', t => {
  const { status, output, calls } = fixture(t)(['apply', '--client', 'codex', '--client', 'claude-code']);
  assert.equal(status, 0, output);
  assert.deepEqual(calls.slice(1), [['capabilities', '--json'], ['sync', '--expect-hub-key', 'private-id']]);
  assert.match(output, /добавлены[^\n]*\s+new/);
  assert.match(output, /удалены[^\n]*\s+old/);
  assert.match(output, /изменены[^\n]*\s+same/);
  assert.match(output, /~ ANTHROPIC_AUTH_TOKEN/);
  assert.match(output, /~ model\b/);
});

test('remote links use link identity and stale catalogs are distinguished', t => {
  const run = fixture(t);
  const link = run(['sync'], 'link');
  assert.equal(link.status, 0, link.output);
  assert.deepEqual(link.calls.at(-1), ['sync', '--expect-link', 'lnk_0123456789abcdef']);
  const stale = run(['sync'], 'stale');
  assert.match(stale.output, /сохранённый каталог/);
  assert.doesNotMatch(stale.output, /завершена/);
});

test('ambiguous connection, wrong hub, drift in scope and outdated CLI refuse writes', t => {
  const run = fixture(t);
  for (const mode of ['invalid', 'bad-json', 'failed', 'old']) {
    const r = run(['apply', '--client', 'codex', '-y'], mode);
    assert.notEqual(r.status, 0);
    assert.equal(r.calls.some(args => args[0] === 'sync'), false);
    assert.doesNotMatch(r.output, /checking Hub|Supply a token/);
  }
  for (const args of [['sync', '--hub', 'https://other.example'], ['apply', '--client', 'omp', '-y'],
    ['apply', '--client', 'codex'], ['restore', '--client', 'codex']]) {
    const r = run(args);
    assert.notEqual(r.status, 0);
    assert.equal(r.calls.some(args => args[0] === 'sync'), false);
  }
  const mismatch = run(['apply', '--client', 'codex', '-y'], 'mismatch');
  assert.notEqual(mismatch.status, 0);
  assert.match(mismatch.output, /изменилось/);
  assert.equal(mismatch.calls.filter(args => args[0] === 'sync').length, 1);
});

test('disconnected status stays standalone and sync never falls back to local providers', t => {
  const run = fixture(t);
  const status = run(['status'], 'disconnected');
  assert.equal(status.status, 0, status.output);
  assert.match(status.output, /Автономный/);
  const sync = run(['sync'], 'disconnected');
  assert.notEqual(sync.status, 0);
  assert.equal(sync.calls.length, 1);
});
