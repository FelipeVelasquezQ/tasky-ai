// Checks for the .tasky.md parser, which lives inside the app: runs its own self-test in Node, and checks that the
// sample shipped in examples/ is the same text as the demo the app loads.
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
vm.runInContext(code + '\nthis.Handoff = Handoff;', ctx);

test('the handoff parser passes its own self-test', () => {
  const r = ctx.Handoff.selfTest();
  assert.equal(r.failed, 0, JSON.stringify(r));
});

test('examples/sample.tasky.md is the demo the app loads', () => {
  const file = readFileSync(new URL('../examples/sample.tasky.md', import.meta.url), 'utf8');
  assert.equal(file.replace(/\r\n/g, '\n'), ctx.Handoff.SAMPLE);
});
