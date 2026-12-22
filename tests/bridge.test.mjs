// Checks for the local bridge, with Node's own test runner and no dependencies: `node --test tests/`.
//
// The bridge listens on this computer only, but any website open in the browser can still send it requests.
// These tests start a real bridge on a free port and check that such requests are refused, that the app and the
// hooks still get through, and that the hook never sends prompt text, commands or file contents to the bridge.
import { test, before, after } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { createServer, request } from 'node:http';
import { fileURLToPath } from 'node:url';
import { summary, taskIds } from '../bridge/tasky-hook.mjs';

const BRIDGE = fileURLToPath(new URL('../bridge/tasky-bridge.mjs', import.meta.url));
let port, child, app;

const freePort = () => new Promise((resolve) => { const s = createServer(); s.listen(0, '127.0.0.1', () => { const p = s.address().port; s.close(() => resolve(p)); }); });

// node:http, not fetch: fetch does not let a test set the Host header, which is what a DNS-rebinding page controls.
function call(method, path, { origin, host, headers = {}, body } = {}) {
  return new Promise((resolve, reject) => {
    const h = { Host: host || '127.0.0.1:' + port, ...headers };
    if (origin) h.Origin = origin;
    if (body !== undefined) h['Content-Type'] = 'application/json';
    const req = request({ host: '127.0.0.1', port, method, path, headers: h }, (res) => {
      let raw = '';
      res.setEncoding('utf8');
      res.on('data', (c) => { raw += c; });
      res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: raw }));
    });
    req.on('error', reject);
    req.end(body === undefined ? undefined : JSON.stringify(body));
  });
}

before(async () => {
  port = await freePort();
  app = 'http://127.0.0.1:' + port;
  // A port other than 4317 keeps no state file, so the test leaves nothing behind.
  child = spawn(process.execPath, [BRIDGE, '--port=' + port], { stdio: ['ignore', 'pipe', 'pipe'] });
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('the bridge did not start')), 5000);
    child.stdout.on('data', (c) => { if (/listening/.test(String(c))) { clearTimeout(timer); resolve(); } });
    child.on('exit', (code) => { clearTimeout(timer); reject(new Error('the bridge exited with ' + code)); });
  });
});
after(() => { if (child && child.exitCode === null) child.kill(); });

const WEB = 'https://example.com';
const SESSION = { hook_event_name: 'SessionStart', session_id: 'test-session', cwd: '/tmp/project', source: 'startup' };

test('a page cannot poll the agents without the X-Tasky header', async () => {
  // An <img> or a form from any site sends a GET with no Origin: it must not mark pending actions as delivered.
  const plain = await call('GET', '/agents');
  assert.equal(plain.status, 403);
  assert.doesNotMatch(plain.body, /test-session|\/tmp\/project/);
  assert.equal((await call('GET', '/agents', { headers: { 'X-Tasky': '1' } })).status, 200, 'the app served by the bridge (same origin: no Origin)');
});

test('the app\'s probe tells a refused address without touching the agents\' actions', async () => {
  const foreign = await call('HEAD', '/agents', { origin: WEB });
  assert.equal(foreign.status, 403);
  assert.equal(foreign.headers['access-control-allow-origin'], WEB, 'readable, so the app can say which address');
  assert.equal((await call('HEAD', '/agents', { origin: app })).status, 204);
});

test('the launcher check is not readable by web pages', async () => {
  const h = await call('GET', '/health');
  assert.equal(h.status, 200);
  assert.equal(h.headers['access-control-allow-origin'], undefined);
});

test('a website cannot read the agents', async () => {
  const r = await call('GET', '/agents', { origin: WEB });
  assert.equal(r.status, 403);
  assert.doesNotMatch(r.body, /test-session|\/tmp\/project/);
});

test('a sandboxed page or a file on disk cannot talk to the bridge (Origin "null" and "file://")', async () => {
  for (const origin of ['null', 'file://']) {
    assert.equal((await call('OPTIONS', '/context', { origin, headers: { 'Access-Control-Request-Method': 'POST' } })).status, 403, 'preflight ' + origin);
    assert.equal((await call('POST', '/context', { origin, headers: { 'X-Tasky': '1' }, body: { folders: [] } })).status, 403, 'context ' + origin);
    assert.equal((await call('GET', '/agents', { origin })).status, 403, 'agents ' + origin);
    assert.equal((await call('POST', '/quit', { origin, headers: { 'X-Tasky': '1' } })).status, 403, 'quit ' + origin);
    assert.equal((await call('POST', '/end', { origin, headers: { 'X-Tasky': '1' }, body: { session: 'x' } })).status, 403, 'end ' + origin);
    assert.equal((await call('POST', '/result', { origin, headers: { 'X-Tasky': '1' }, body: { id: 'x' } })).status, 403, 'result ' + origin);
  }
});

test('a website cannot pose as a hook or end sessions', async () => {
  assert.equal((await call('POST', '/hook', { origin: WEB, body: SESSION })).status, 403);
  assert.equal((await call('POST', '/hook', { origin: app, body: SESSION })).status, 403, 'not even the app: hooks send no Origin');
  assert.equal((await call('POST', '/end', { origin: WEB, headers: { 'X-Tasky': '1' }, body: { session: 'test-session' } })).status, 403);
  assert.equal((await call('GET', '/remind?cwd=/tmp', { origin: app })).status, 403);
});

test('a page reached through another host name (DNS rebinding) is refused', async () => {
  assert.equal((await call('GET', '/agents', { host: 'attacker.example:' + port })).status, 403);
  assert.equal((await call('POST', '/hook', { host: 'attacker.example:' + port, body: SESSION })).status, 403);
});

test('the hooks and the app still work', async () => {
  assert.equal((await call('POST', '/hook', { body: SESSION })).status, 200, 'a hook (no Origin)');
  const agents = await call('GET', '/agents', { origin: app, headers: { 'X-Tasky': '1' } });
  assert.equal(agents.status, 200);
  assert.equal(agents.headers['access-control-allow-origin'], app);
  assert.match(agents.body, /test-session/);
  assert.equal((await call('GET', '/agents', { origin: 'http://localhost:' + port, host: 'localhost:' + port, headers: { 'X-Tasky': '1' } })).status, 200, 'localhost works too');
  assert.equal((await call('POST', '/context', { origin: app, headers: { 'X-Tasky': '1' }, body: { folders: [{ cwd: '/tmp/project', text: 'linked to Website' }] } })).status, 200);
  const ctx = await call('GET', '/context?cwd=' + encodeURIComponent('/tmp/project') + '&session=test-session');
  assert.equal(ctx.status, 200);
  assert.match(ctx.body, /linked to Website/, 'the SessionStart hook gets the context the app set');
  const page = await call('GET', '/');
  assert.equal(page.status, 200);
  assert.match(page.body, /<title>/, 'the bridge serves the app');
});

test('the hook sends only what it must: no prompt text, no commands, no file contents', () => {
  const prompt = summary({ hook_event_name: 'UserPromptSubmit', session_id: 's', cwd: '/w', prompt: 'Do S3 and AB-12 with the password hunter2' });
  assert.deepEqual(prompt.ids, ['S3', 'AB12']);
  assert.doesNotMatch(JSON.stringify(prompt), /hunter2|password|Do S3/);

  const bash = summary({ hook_event_name: 'PreToolUse', session_id: 's', cwd: '/w', tool_name: 'Bash', tool_input: { command: 'curl https://secret.example -H "token: abc"' } });
  assert.doesNotMatch(JSON.stringify(bash), /curl|secret|abc/);

  const edit = summary({ hook_event_name: 'PostToolUse', session_id: 's', cwd: '/w', tool_name: 'Edit', tool_input: { file_path: '/w/src/a.js', old_string: 'OLD SECRET', new_string: 'NEW SECRET' }, tool_response: { content: 'FILE BODY' } });
  assert.equal(edit.file, 'src/a.js', 'the path inside the project, relative');
  assert.doesNotMatch(JSON.stringify(edit), /SECRET|FILE BODY/);

  const outside = summary({ hook_event_name: 'PreToolUse', session_id: 's', cwd: '/w', tool_name: 'Read', tool_input: { file_path: '/home/me/.ssh/id_rsa' } });
  assert.equal(outside.outside, true);
  assert.doesNotMatch(JSON.stringify(outside), /ssh|id_rsa/, 'a path outside the project is not sent');

  const sub = summary({ hook_event_name: 'SubagentStart', session_id: 's', cwd: '/w', agent_type: '<script>alert(1)</script>' });
  assert.equal(sub.agent_type, 'agent');
});

test('task ids: at most eight, no duplicates, no ids inside words', () => {
  assert.deepEqual(taskIds('S1 s1 S-1'), ['S1']);
  assert.deepEqual(taskIds('version-2 abc12def'), []);
  assert.equal(taskIds(Array.from({ length: 20 }, (_, i) => 'T' + i).join(' ')).length, 8);
});

test('neither the app\'s probe nor a plain GET hands over an agent\'s pending action', async () => {
  assert.equal((await call('POST', '/hook', { body: SESSION })).status, 200);
  await call('GET', '/agents', { origin: app, headers: { 'X-Tasky': '1' } }); // the app is open
  const waiting = call('POST', '/action', { body: { action: 'note', session: SESSION.session_id, cwd: '/tmp/project' } });
  await new Promise((r) => setTimeout(r, 100));
  await call('HEAD', '/agents', { origin: app });
  await call('GET', '/agents');
  const poll = JSON.parse((await call('GET', '/agents', { origin: app, headers: { 'X-Tasky': '1' } })).body);
  assert.equal(poll.actions.length, 1, 'still pending for the real poll');
  await call('POST', '/result', { origin: app, headers: { 'X-Tasky': '1' }, body: { id: poll.actions[0].id, ok: true, message: 'done' } });
  assert.equal((await waiting).status, 200);
});
