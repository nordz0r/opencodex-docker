// End-to-end OMP configuration, drift protection and restore against a loopback hub.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { ompModelsFromHub } from '../bin/ocx.mjs';

const CLI = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'bin', 'ocx.mjs');
const catalog = { models: [
  { slug: 'gpt-6-luna', display_name: 'Luna', supported_reasoning_levels: [{ effort: 'low' }, { effort: 'high' }] },
  { slug: 'gpt-6.1-sol', display_name: 'Sol' },
] };
let server;
let hub;

before(async () => {
  server = http.createServer((req, res) => {
    if (req.headers.authorization !== 'Bearer test-token') { res.writeHead(401).end(); return; }
    if (req.url.startsWith('/v1/catalog')) { res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify(catalog)); return; }
    if (req.url === '/v1/models') { res.writeHead(200, { 'content-type': 'application/json' }).end(JSON.stringify({ data: catalog.models.map((m) => ({ id: m.slug })) })); return; }
    res.writeHead(404).end();
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  hub = `http://127.0.0.1:${server.address().port}`;
});
after(() => server.close());

function sandbox() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'ocx-omp-'));
  // omp joins PI_CONFIG_DIR under HOME (even absolute values), so the sandbox
  // passes a RELATIVE dir: HOME=root + PI_CONFIG_DIR=.omp -> root/.omp/agent.
  const ompHome = path.join(root, '.omp');
  fs.mkdirSync(path.join(ompHome, 'agent'), { recursive: true });
  const env = {
    PATH: path.join(root, 'empty-bin'), HOME: root, USERPROFILE: root,
    OCX_HUB: hub, OCX_API_TOKEN: 'test-token', OCX_NONINTERACTIVE: '1',
    OCX_STATE_HOME: path.join(root, '.ocx-export'), PI_CONFIG_DIR: '.omp',
    GROK_HOME: path.join(root, '.grok'), CODEX_HOME: path.join(root, '.codex'),
    CLAUDE_CONFIG_DIR: path.join(root, '.claude'), OPENCODEX_HOME: path.join(root, '.opencodex'),
  };
  const config = path.join(ompHome, 'agent', 'config.yml');
  // Async spawn: the fake hub lives in this process, so the event loop must stay free.
  const run = (args, extra = {}) => new Promise((resolve) => {
    const child = spawn(process.execPath, [CLI, ...args], { env: { ...env, ...extra } });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (d) => { stdout += d; });
    child.stderr.on('data', (d) => { stderr += d; });
    child.on('close', (status) => resolve({ status, stdout, stderr }));
  });
  return { root, config, models: path.join(ompHome, 'agent', 'models.yml'), run };
}

test('apply preserves judge and other roles; restore returns original bytes', async () => {
  const { config, models, run } = sandbox();
  const original = 'modelRoles:\n  default: ocx/gpt-6.1-sol\n  judge: codiv/openjev-latest\nenabledProviders: [other]\n';
  fs.writeFileSync(config, original);
  const applied = await run(['apply', '--client', 'omp']);
  assert.equal(applied.status, 0, applied.stderr);
  const text = fs.readFileSync(config, 'utf8');
  assert.match(text, /judge: codiv\/openjev-latest/);
  assert.match(text, /default: ocx\/gpt-6\.1-sol/);
  assert.match(text, /enabledProviders: \[other, ocx\]/);
  assert.match(fs.readFileSync(models, 'utf8'), /api: openai-responses/);
  const restored = await run(['restore', '--client', 'omp']);
  assert.equal(restored.status, 0, restored.stderr);
  assert.equal(fs.readFileSync(config, 'utf8'), original);
  assert.equal(fs.existsSync(models), false);
});

test('configure saves the OMP API without touching clients and preserves it on hub change', async () => {
  const { root, config, models, run } = sandbox();
  let result = await run(['configure', '--omp-api', 'anthropic-messages']);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(fs.existsSync(config), false);
  assert.equal(fs.existsSync(models), false);
  result = await run(['configure', '--hub', hub]);
  assert.equal(result.status, 0, result.stderr);
  assert.equal(JSON.parse(fs.readFileSync(path.join(root, '.ocx-export', 'connection.json'))).ompApi, 'anthropic-messages');
  result = await run(['apply', '--client', 'omp']);
  assert.equal(result.status, 0, result.stderr);
  assert.match(fs.readFileSync(models, 'utf8'), /api: anthropic-messages/);
});

test('noninteractive apply previews but refuses manual drift without writes; restore remains strict', async () => {
  const { config, models, run } = sandbox();
  fs.writeFileSync(config, 'enabledProviders: [other]\nmanualSetting: keep\n');
  const applied = await run(['apply', '--client', 'omp']);
  assert.equal(applied.status, 0, applied.stderr);
  const originalConfig = fs.readFileSync(config, 'utf8');
  const edited = fs.readFileSync(models, 'utf8') + '# manual change\n';
  fs.writeFileSync(models, edited);
  const refused = await run(['apply', '--client', 'omp']);
  assert.notEqual(refused.status, 0);
  assert.match(refused.stdout, /Предпросмотр/);
  assert.match(refused.stderr, /no interactive confirmation available/);
  assert.equal(fs.readFileSync(config, 'utf8'), originalConfig);
  assert.equal(fs.readFileSync(models, 'utf8'), edited);
  const restored = await run(['restore', '--client', 'omp']);
  assert.notEqual(restored.status, 0);
  assert.equal(fs.readFileSync(config, 'utf8'), originalConfig);
  assert.equal(fs.readFileSync(models, 'utf8'), edited);
});

test('apply -y and --yes accept manual OMP drift after preview', async () => {
  for (const yes of ['-y', '--yes']) {
    const { config, models, run } = sandbox();
    fs.writeFileSync(config, 'enabledProviders: [other]\nmanualSetting: keep\n');
    const applied = await run(['apply', '--client', 'omp']);
    assert.equal(applied.status, 0, applied.stderr);
    fs.writeFileSync(models, fs.readFileSync(models, 'utf8') + '# manual change\n');
    fs.appendFileSync(config, 'modelRoles:\n  judge: codiv/openjev-latest\n');
    const accepted = await run(['apply', '--client', 'omp', yes]);
    assert.equal(accepted.status, 0, accepted.stderr);
    assert.match(accepted.stdout, /Предпросмотр/);
    assert.match(fs.readFileSync(config, 'utf8'), /manualSetting: keep/);
    assert.match(fs.readFileSync(config, 'utf8'), /judge: codiv\/openjev-latest/);
    assert.doesNotMatch(fs.readFileSync(models, 'utf8'), /# manual change/);
    const repeated = await run(['apply', '--client', 'omp']);
    assert.equal(repeated.status, 0, repeated.stderr);
  }
});

test('restore rejects -y/--yes as apply-only', async () => {
  const { config, run } = sandbox();
  fs.writeFileSync(config, 'enabledProviders: [other]\n');
  const applied = await run(['apply', '--client', 'omp']);
  assert.equal(applied.status, 0, applied.stderr);
  for (const yes of ['-y', '--yes']) {
    const result = await run(['restore', '--client', 'omp', yes]);
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, /-y\/--yes is apply-only/);
  }
});

test('unknown options are rejected', async () => {
  const { run } = sandbox();
  const result = await run(['apply', '--client', 'omp', '--yes', '--unknown']);
  assert.notEqual(result.status, 0);
  assert.match(result.stderr, /Unknown option or argument/);
});

test('unreadable explicit key never falls back to a saved key', async () => {
  const { root, config, run } = sandbox();
  const state = path.join(root, '.ocx-export');
  fs.mkdirSync(state, { recursive: true });
  fs.writeFileSync(path.join(state, 'api-key'), 'test-token\n');
  const result = await run(['apply', '--client', 'omp'], {
    OCX_API_TOKEN: '', OCX_API_TOKEN_FILE: path.join(root, 'missing-key'),
  });
  assert.notEqual(result.status, 0);
  assert.equal(fs.existsSync(config), false);
});

test('standalone dry-run shows changes and leaves files, journal and logs intact', async () => {
  const { root, config, models, run } = sandbox();
  const original = 'enabledProviders: [other]\n';
  fs.writeFileSync(config, original);
  const before = await run(['apply', '--client', 'omp', '--dry-run']);
  assert.equal(before.status, 0, before.stderr);
  assert.match(before.stdout, /Предпросмотр/);
  assert.match(before.stdout, /enabledProviders/);
  assert.match(before.stdout, /\[redacted\]/);
  assert.doesNotMatch(before.stdout, /test-token/);
  assert.equal(fs.existsSync(path.join(root, '.ocx-export')), false);
  assert.equal(fs.existsSync(models), false);
  assert.equal(fs.readFileSync(config, 'utf8'), original);
  const real = await run(['apply', '--client', 'omp']);
  assert.equal(real.status, 0, real.stderr);
  const files = [config, models, ...['integrations.json', 'ocx-export.log'].map(name => path.join(root, '.ocx-export', name))];
  const snapshot = () => files.map(file => fs.readFileSync(file, 'utf8'));
  const saved = snapshot();
  const undo = await run(['restore', '--client', 'omp', '--dry-run']);
  assert.equal(undo.status, 0, undo.stderr);
  assert.match(undo.stdout, /Восстановление/);
  assert.match(undo.stdout, /Файл будет удалён/);
  assert.doesNotMatch(undo.stdout, /test-token/);
  assert.deepEqual(snapshot(), saved);
});

test('OMP preview matches model IDs, shows every removal, role risk and manual field changes', async () => {
  const { config, models, run } = sandbox();
  fs.writeFileSync(config, 'modelRoles:\n  judge: ocx/clab/old-19\n  default: ocx/gpt-6-luna\n');
  const first = await run(['apply', '--client', 'omp']);
  assert.equal(first.status, 0, first.stderr);
  const header = fs.readFileSync(models, 'utf8').split('    models:')[0];
  const old = header.replace('test-token', 'private-old-value') + '    models:\n'
    + Array.from({ length: 20 }, (_, i) => '      - id: "clab/old-' + i + '"\n        name: "Old"\n').join('')
    + '      - id: "gpt-6-luna"\n        name: "Luna"\n        contextWindow: 872000\n        maxTokens: 64000\n';
  fs.writeFileSync(models, old);
  const preview = await run(['apply', '--client', 'omp', '--dry-run']);
  assert.equal(preview.status, 0, preview.stderr);
  const text = preview.stdout;
  assert.match(text, /Модели: 21 → 2/);
  assert.match(text, /Удаление \(20\)[\s\S]+clab\/old-19/);
  assert.match(text, /Добавление \(1\)[ ─]*\s+gpt-6\.1-sol/);
  assert.match(text, /Параметры моделей \(1\)[ ─]*\s+gpt-6-luna/);
  assert.doesNotMatch(text, /Лимит ответа:/);
  assert.doesNotMatch(text, /Уровни усилий:/);
  assert.match(text, /Роль judge .*ocx\/clab\/old-19/);
  assert.match(text, /Ключ API: будет заменён \[redacted\]/);
  assert.doesNotMatch(text, /private-old-value|test-token|more entry|Was\s+Now|Роль default/);
  assert.match(text, /\* Ручная правка будет перезаписана/);
  const grid = output => output.split('\n').filter(line => /^    clab\/old-/.test(line));
  const narrow = await run(['apply', '--client', 'omp', '--dry-run'], { COLUMNS: '40' });
  const wide = await run(['apply', '--client', 'omp', '--dry-run'], { COLUMNS: '120' });
  assert.ok(grid(wide.stdout).length < grid(narrow.stdout).length);
  for (const [result, width] of [[narrow, 40], [wide, 120]]) {
    assert.equal(result.status, 0, result.stderr);
    assert.doesNotMatch(result.stdout, /\x1b/);
    const lines = grid(result.stdout);
    assert.ok(lines.every(line => line.length <= width));
    assert.deepEqual(lines.join(' ').match(/clab\/old-\d+/g), Array.from({ length: 20 }, (_, i) => 'clab/old-' + i));
  }
  assert.equal(fs.readFileSync(models, 'utf8'), old);
});

test('OMP preview keeps other providers out of the comparison and handles reordered models', async () => {
  const { models, run } = sandbox();
  const first = await run(['apply', '--client', 'omp']);
  assert.equal(first.status, 0, first.stderr);
  const [head, one, two] = fs.readFileSync(models, 'utf8').split('      - id: ');
  fs.writeFileSync(models, head + '      - id: ' + two + '      - id: ' + one
    + '  other:\n    apiKey: private-other\n    models:\n      - id: other-only\n');
  const preview = await run(['apply', '--client', 'omp', '--dry-run']);
  assert.equal(preview.status, 0, preview.stderr);
  assert.match(preview.stdout, /Модели: 2 → 2 .*без изменений: 2/);
  assert.doesNotMatch(preview.stdout, /Удаление|Добавление|Параметры моделей|private-other|other-only/);
});

test('catalog retries interrupted transfers and distinguishes HTML, empty and malformed responses', async t => {
  const { run } = sandbox();
  let requests;
  let mode;
  const proxy = http.createServer((req, res) => {
    requests++;
    if (mode === 'abort' && requests === 1) {
      res.writeHead(200, { 'Content-Length': 2000 });
      res.write('{"models":');
      setTimeout(() => res.destroy(), 25);
      return;
    }
    if (mode === 'html') return res.end('<html>private-diagnostic</html>');
    if (mode === 'malformed') return res.end('private-diagnostic');
    if (mode === 'empty') return res.end('');
    if (mode === 'truncated' && requests === 1) return res.end('{"models":[');
    if (mode === 'auth') return res.writeHead(401).end('private-diagnostic');
    res.end(JSON.stringify(catalog));
  });
  await new Promise(resolve => proxy.listen(0, '127.0.0.1', resolve));
  t.after(() => proxy.close());
  for (const [kind, expected, count, ok] of [
    ['abort', /загрузка ответа прервана/, 2, true],
    ['truncated', /неполный JSON/, 2, true],
    ['html', /HTML вместо JSON/, 1, false],
    ['empty', /пустой ответ/, 2, false],
    ['malformed', /некорректный JSON/, 1, false],
    ['auth', /HTTP 401/, 1, false],
  ]) {
    mode = kind;
    requests = 0;
    const r = await run(['models'], { OCX_HUB: 'http://127.0.0.1:' + proxy.address().port });
    assert.equal(r.status === 0, ok, r.stderr);
    assert.equal(requests, count, kind);
    assert.match(r.stderr, expected);
    assert.doesNotMatch(r.stdout + r.stderr, /private-diagnostic|test-token/);
    if (ok) assert.match(r.stdout, /catalog: 2 visible/);
  }
});

test('catalog timeout tracks inactivity and retries a stalled body only once', async t => {
  const { root, run } = sandbox();
  // Scale the 45-second clock only inside this fixture's CLI process.
  const preload = path.join(root, 'short-clock.cjs');
  fs.writeFileSync(preload, `
    const original = global.setTimeout;
    global.setTimeout = (fn, ms, ...args) => original(fn, ms === 45000 ? 600 : ms, ...args);
  `);
  let requests = 0;
  let stall = false;
  const proxy = http.createServer((req, res) => {
    requests++;
    res.write('{"models":[');
    if (stall) return;
    let ticks = 0;
    const interval = setInterval(() => {
      if (++ticks < 9) res.write(' ');
      else res.end('{"slug":"slow-model"}]}');
    }, 100);
    res.on('close', () => clearInterval(interval));
  });
  await new Promise(resolve => proxy.listen(0, '127.0.0.1', resolve));
  t.after(() => proxy.close());
  const env = { OCX_HUB: 'http://127.0.0.1:' + proxy.address().port, NODE_OPTIONS: '--require="' + preload + '"' };
  const slow = await run(['models'], env);
  assert.equal(slow.status, 0, slow.stderr);
  assert.match(slow.stdout, /slow-model/);
  assert.equal(requests, 1);
  stall = true;
  const stopped = await run(['models'], env);
  assert.notEqual(stopped.status, 0);
  assert.match(stopped.stderr, /нет данных 45 с, получено 11 байт/);
  assert.equal(requests, 3);
});


test('OMP merges missing model capabilities with catalog while respecting explicit values', () => {
  const modelCatalog = { models: [
    { slug: 'example/model', context_window: 128000, input_modalities: ['text', 'image', 'audio'], supported_reasoning_levels: [{ effort: 'low' }, { effort: 'high' }, { effort: 'ultra' }] },
    { slug: 'example/no-reasoning', supported_reasoning_levels: [{ effort: 'high' }] },
  ] };
  const rows = { data: [
    { id: 'example/model', capabilities: { supports_tool_use: true, supports_reasoning: true } },
    { id: 'example/no-reasoning', capabilities: { supports_reasoning: false }, reasoning_efforts: [] },
  ] };
  const merged = ompModelsFromHub(rows, modelCatalog);
  assert.deepEqual(merged[0].reasoningEfforts, ['low', 'high']);
  assert.equal(merged[0].input, null);
  assert.equal(merged[0].reasoning, true);
  assert.equal(merged[0].contextWindow, 128000);
  assert.equal(merged[1].reasoning, false);
  assert.deepEqual(merged[1].reasoningEfforts, []);
});


test('OMP keeps existing capabilities when hub returns no model metadata', async () => {
  const { models, run } = sandbox();
  fs.writeFileSync(models, 'providers:\n  ocx:\n    baseUrl: "' + hub + '/v1"\n    apiKey: "test-token"\n    api: openai-responses\n    auth: apiKey\n    models:\n      - id: "gpt-6-luna"\n        name: "Luna"\n        reasoning: true\n        input: [text, image]\n        maxTokens: 16384\n        thinking:\n          mode: effort\n          efforts: [low, medium, high, xhigh, max]\n');
  const result = await run(['apply', '--client', 'omp']);
  assert.equal(result.status, 0, result.stderr);
  const text = fs.readFileSync(models, 'utf8');
  assert.match(text, /reasoning: true/);
  assert.match(text, /input: \[text, image\]/);
  assert.match(text, /maxTokens: 16384/);
  assert.match(text, /efforts: \[low, medium, high, xhigh, max\]/);
  assert.doesNotMatch(result.stdout, /Лимит ответа:|Уровни усилий:/);
});
