// Checks for the Store and the .tasky.md parser, which live inside the app: the parser runs its own self-test in Node,
// the sample shipped in examples/ must be the demo the app loads, a saved view that no longer exists opens the galaxy,
// and the List's quick action only takes steps that need nobody's answer or approval.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const html = readFileSync(new URL('../src/index.html', import.meta.url), 'utf8');
const code = html.slice(html.indexOf('/* ==================== Store'), html.indexOf('/* ==================== Actions'));
const memory = new Map();
const ctx = vm.createContext({
  localStorage: { getItem: (k) => memory.get(k) ?? null, setItem: (k, v) => memory.set(k, String(v)), removeItem: (k) => memory.delete(k) },
  addEventListener() {}, document: { addEventListener() {} }, location: { hash: '', protocol: 'file:' },
});
vm.runInContext(code + '\nthis.Handoff = Handoff; this.Store = Store;', ctx);

test('the handoff parser passes its own self-test', () => {
  const r = ctx.Handoff.selfTest();
  assert.equal(r.failed, 0, JSON.stringify(r));
});

test('examples/sample.tasky.md is the demo the app loads', () => {
  const file = readFileSync(new URL('../examples/sample.tasky.md', import.meta.url), 'utf8');
  assert.equal(file.replace(/\r\n/g, '\n'), ctx.Handoff.SAMPLE);
});

test('a saved view that no longer exists opens the galaxy', () => {
  const saved = (layoutId) => ({ version: 2, settings: { layoutId }, projects: [] });
  for (const old of ['orbit', 'garden', 'now', 'mywork', 'l_1', '', undefined]) {
    assert.equal(ctx.Store.normalize(saved(old)).settings.layoutId, 'universe', String(old));
  }
  assert.equal(ctx.Store.normalize(saved('list')).settings.layoutId, 'list');
  assert.equal(ctx.Store.migrate({ version: 1, settings: { layoutId: 'jardin' } }).settings.layoutId, 'universe');
  // Views uploaded with an older version are unused but kept, so going back to that version loses nothing.
  const kept = [{ id: 'l_1', name: 'Mine', html: '<p>' }];
  assert.deepEqual(JSON.parse(JSON.stringify(ctx.Store.normalize({ version: 2, projects: [], layouts: kept }).layouts)), kept);
  assert.equal('layouts' in ctx.Store.normalize({ version: 2, projects: [] }), false);
});

test('a quick action never skips a step that waits for a person', () => {
  const next = (status) => ctx.Store.nextStep({ status });
  assert.equal(next('todo'), 'doing');
  assert.equal(next('doing'), 'done');
  for (const waits of ['needs-you', 'blocked', 'review', 'done', 'unknown']) assert.equal(next(waits), null, waits);
  assert.equal(ctx.Store.nextStep(null), null);
});
