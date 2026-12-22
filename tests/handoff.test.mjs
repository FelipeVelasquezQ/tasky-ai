// Checks for the Store and the .tasky.md parser, which live inside the app: the parser runs its own self-test in Node,
// the sample shipped in examples/ must be the demo the app loads, and a saved view that no longer exists opens the galaxy.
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
  assert.equal('layouts' in ctx.Store.normalize({ version: 2, projects: [], layouts: [{ id: 'l_1', html: '<p>' }] }), false);
});
