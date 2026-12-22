// Tasky local bridge: receives the Claude Code hook notices and shows them to the app.
// No dependencies. Listens on 127.0.0.1 only.
//   node bridge/tasky-bridge.mjs              (port 4317)
//   node bridge/tasky-bridge.mjs --port=5000  or  TASKY_BRIDGE_PORT=5000
// Routes:
//   POST /hook          body: the hook summary (hook_event_name, session_id, cwd; tool and file for tools;
//                       notification; agent_type; and on SessionStart the Claude Code process). See bridge/tasky-hook.mjs.
//   HEAD /agents        → 204 for the app's origins, 403 (readable) for any other; changes nothing (the app's probe
//                       when its poll fails, to tell "refused" from "off")
//   GET  /agents        with the header X-Tasky: 1 → { agents: [{ session, transcript, source, cwd, state, last, started, canEnd, pid, gone, activity }],
//                         bridge: { version, started, hooks, lastHook, lastEvent } }  (bridge: for the Agents panel diagnostics)
//                       state: working | waiting | ended. activity: { line { kind, file?, count? }, since, waiting
//                       (permission | answer | null), workingSince, subagents, tools { kind: n }, touched [paths], started, ended }
//   GET  /needpid       ?session=…  → { need }  (the hook asks whether the process of that session is missing)
//   POST /end           { session } with the header X-Tasky: 1 → ends that Claude Code session (see endSession)
//   POST /quit          with the header X-Tasky: 1 → stops the bridge ("Turn off" in the Agents panel)
//   GET  /              the app (src/index.html), so it opens as an app at http://127.0.0.1:4317/
//   POST /context       { folders: [{ cwd, text }], links, declared, remind } with the header X-Tasky: 1 → the app gives the
//                       bridge the short context of each linked folder and, for the "declare your task" reminder, the linked
//                       folders, the sessions that already declared a task and the text. Valid for 2 minutes: once the app
//                       closes, nothing is delivered.
//   GET  /context       ?cwd=…&session=… → { text }  (asked by the SessionStart hook; folder not linked: {})
//   GET  /remind        ?cwd=…&session=… → { text }  (the --remind hook, when editing in a linked folder without a declared
//                       task; once per session. When it does not apply: {})
//   POST /action        (from bridge/tasky.mjs, never from a web page) { action, args, session | claude_pid, cwd, file }
//                       → waits for the open app to answer (up to 25 s) → { ok, message, data }
//   POST /result        { id, ok, message, data } with the header X-Tasky: 1 → the app answers an action
//   GET  /version       { build }  (hash of src/index.html: the open app says when there is a new version)
//   GET  /health        { ok: true, port, pid, version, started, appOrigin }  (version: hash of the code, see version.mjs;
//                       the launcher replaces a bridge of another version or for another app address. Only for the
//                       launcher: no CORS header, so no web page can read it)
// Origins: the app served by this bridge and the published team app (appUrl in config/tasky-config.json, or
// --app-origin=https://… or TASKY_APP_ORIGIN). A page from any other origin can neither read nor send anything. The
// "null" origin does NOT count: any page can send it from a sandboxed iframe, so with it any website could talk to the
// bridge. The Host header must be 127.0.0.1 or localhost on this port (against DNS rebinding).
import http from 'node:http';
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync, mkdirSync, renameSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { homedir } from 'node:os';
import { fileURLToPath } from 'node:url';
import * as processes from './processes.mjs';
import { bridgeVersion, teamOrigin } from './version.mjs';

const VERSION = bridgeVersion();
const STARTED = new Date().toISOString();
// Hook notices received: how many and when the last one came (the Agents panel shows whether hooks arrive).
const hookStats = { count: 0, last: null, event: null };

// The app it serves (TASKY_BRIDGE_APP is only for tests, to serve a copy).
const APP = process.env.TASKY_BRIDGE_APP || fileURLToPath(new URL('../src/index.html', import.meta.url));
const ICON = fileURLToPath(new URL('./tasky.ico', import.meta.url));

const arg = (name) => { const a = process.argv.find((x) => x.startsWith('--' + name + '=')); return a ? a.slice(name.length + 3) : null; };
const PORT = Number(arg('port') || process.env.TASKY_BRIDGE_PORT || 4317);
const IDLE_MS = Number(process.env.TASKY_BRIDGE_IDLE_MS || 10 * 60 * 1000);     // no notices: goes to waiting
const FORGET_MS = Number(process.env.TASKY_BRIDGE_FORGET_MS || 60 * 60 * 1000); // ended: forgotten
const HOST = '127.0.0.1';
// Only sessions that are really open count: every ALIVE_MS the bridge checks that each session's Claude Code process is
// still alive (same PID and same start time). A session that disappears silently (window closed, crash) becomes ended.
const ALIVE_MS = Number(process.env.TASKY_BRIDGE_ALIVE_MS || 15000);
const NOPID_MS = Number(process.env.TASKY_BRIDGE_NOPID_MS || 12 * 60 * 60 * 1000); // no known process and no notices: treated as closed
// Open sessions are saved to disk: when the bridge restarts it restores them and drops those whose process is gone.
// Only the bridge on the default port uses the usual file; another port (tests) saves only when given a file.
const STATE_FILE = process.env.TASKY_BRIDGE_STATE || (PORT === 4317 ? join(process.env.LOCALAPPDATA || join(homedir(), '.config'), 'Tasky', 'sessions.json') : '');

const sessions = new Map(); // session_id → { session, transcript, source, cwd, state, last, started, ended, gone, claude, terminal }
// States: SessionStart → waiting (session open), UserPromptSubmit → working, Stop → waiting, SessionEnd → ended.
const STATE = { SessionStart: 'waiting', UserPromptSubmit: 'working', Stop: 'waiting', SessionEnd: 'ended' };
// What it is doing: the hook sends only the kind of tool and, when it applies, the file relative to the project.
const ACTIVITY = new Set(['PreToolUse', 'PostToolUse', 'PostToolUseFailure', 'PermissionRequest', 'Notification', 'SubagentStart', 'SubagentStop']);
const KINDS = new Set(['read', 'edit', 'write', 'command', 'search', 'web', 'agent', 'question', 'plan', 'mcp', 'other']);
const READ_WINDOW_MS = 30000; // consecutive reads are grouped: "Reading 4 files"
const freshActivity = (now) => ({ line: null, since: null, waiting: null, workingSince: null, subagents: 0, tools: {}, touched: [], reads: [], started: now });

const pid = (v) => Number.isInteger(v) && v > 0 ? v : null;
function setLine(a, line, now) {
  if (!a.line || a.line.kind !== line.kind || a.line.file !== line.file) a.since = now;
  a.line = line;
}
function onActivity(s, event, input, now) {
  const a = s.activity || (s.activity = freshActivity(s.started || now));
  const tool = KINDS.has(input.tool) ? input.tool : input.tool ? 'other' : null;
  const file = typeof input.file === 'string' && input.file ? input.file.slice(0, 200) : null;
  if (event === 'PreToolUse') {
    s.state = 'working';
    if (!a.workingSince) a.workingSince = now;
    a.waiting = tool === 'question' ? 'answer' : null; // AskUserQuestion: waits for an answer from its owner
    if (tool) a.tools[tool] = (a.tools[tool] || 0) + 1;
    if (tool === 'read') {
      a.reads = (a.reads || []).filter((r) => now - r.at < READ_WINDOW_MS && r.file !== file);
      a.reads.push({ file, at: now });
      setLine(a, { kind: 'read', count: a.reads.length, ...(a.reads.length === 1 && file ? { file } : {}) }, now);
    } else if (tool !== 'question') setLine(a, { kind: tool || 'other', ...(file ? { file } : {}) }, now);
  } else if (event === 'PostToolUse' || event === 'PostToolUseFailure') {
    if ((tool === 'edit' || tool === 'write') && file && !a.touched.includes(file)) { a.touched.push(file); if (a.touched.length > 200) a.touched.shift(); }
    if (a.waiting) a.waiting = null; // the tool ran: no longer waiting for permission
  } else if (event === 'PermissionRequest') {
    a.waiting = 'permission';
    if (tool) a.waitingTool = tool;
  } else if (event === 'Notification') {
    if (input.notification === 'permission_prompt') a.waiting = 'permission';
    else if (['elicitation_dialog', 'elicitation_url_dialog', 'agent_needs_input'].includes(input.notification)) a.waiting = 'answer';
  } else if (event === 'SubagentStart') a.subagents = (a.subagents || 0) + 1;
  else if (event === 'SubagentStop') a.subagents = Math.max(0, (a.subagents || 0) - 1);
}
function onHook(input) {
  if (!input || typeof input !== 'object') return false;
  const event = input.hook_event_name;
  const id = typeof input.session_id === 'string' ? input.session_id.slice(0, 200) : '';
  if (!id || !(event in STATE || ACTIVITY.has(event))) return false;
  const now = Date.now();
  hookStats.count++; hookStats.last = new Date(now).toISOString(); hookStats.event = event;
  const s = sessions.get(id) || { session: id, cwd: '', state: 'waiting', started: now };
  if (ACTIVITY.has(event)) {
    if (typeof input.cwd === 'string' && input.cwd && !s.cwd) s.cwd = input.cwd.slice(0, 1000);
    if (s.state === 'ended') { sessions.set(id, s); return true; }
    onActivity(s, event, input, now);
    s.last = now;
    sessions.set(id, s);
    saveSoon();
    return true;
  }
  if (typeof input.cwd === 'string' && input.cwd) s.cwd = input.cwd.slice(0, 1000);
  // The transcript identifies the conversation like the id does (it survives a resume): a fallback.
  if (typeof input.transcript_path === 'string' && input.transcript_path) s.transcript = input.transcript_path.slice(0, 1000);
  if (event === 'SessionStart' && typeof input.source === 'string') s.source = input.source.slice(0, 40);
  // The Claude Code process that launched the hook (reported by the hook itself).
  if (input.claude && pid(input.claude.pid)) s.claude = { pid: input.claude.pid, name: String(input.claude.name || '').slice(0, 100), created: String(input.claude.created || '').slice(0, 60) };
  if (input.terminal && pid(input.terminal.pid)) s.terminal = { pid: input.terminal.pid, name: String(input.terminal.name || '').slice(0, 100), created: String(input.terminal.created || '').slice(0, 60), closable: !!input.terminal.closable };
  // An ended session only comes back when it starts again.
  if (s.state === 'ended' && event !== 'SessionStart') { sessions.set(id, s); return true; }
  s.state = STATE[event];
  s.last = now;
  const a = s.activity || (s.activity = freshActivity(s.started || now));
  if (event === 'SessionStart') { s.activity = freshActivity(now); s.started = now; }
  else if (event === 'UserPromptSubmit') {
    a.waiting = null; a.workingSince = now; setLine(a, { kind: 'thinking' }, now);
    // The task ids the prompt mentions (ids only: the hook already dropped the text).
    const ids = Array.isArray(input.ids) ? input.ids.filter((x) => typeof x === 'string' && /^[A-Z]{1,4}\d{1,4}$/.test(x)).slice(0, 8) : [];
    if (ids.length) { s.promptIds = ids; s.promptAt = now; }
  }
  else if (event === 'Stop') { a.waiting = null; a.workingSince = null; a.line = null; a.since = now; a.subagents = 0; }
  if (event === 'SessionEnd') s.ended = now; else { delete s.ended; delete s.gone; }
  sessions.set(id, s);
  saveSoon();
  return true;
}

// ---- Context when a session starts ----
// The app sends the text of each linked folder; the SessionStart hook asks for it with the session's folder. A subfolder
// uses the text of its closest linked folder. {{tasky}} is replaced with this bridge's command.
const CONTEXT_TTL_MS = Number(process.env.TASKY_BRIDGE_CONTEXT_MS || 2 * 60 * 1000);
const TASKY_CLI = fileURLToPath(new URL('./tasky.mjs', import.meta.url));
const contexts = new Map(); // normalized folder → { text, at }
const normDir = (d) => { let x = String(d || '').replace(/\\/g, '/').replace(/\/+$/, ''); if (/^[A-Za-z]:\//.test(x) || process.platform === 'win32') x = x.toLowerCase(); return x; };
function setContexts(list) {
  if (!Array.isArray(list)) return false;
  contexts.clear();
  const now = Date.now();
  for (const f of list.slice(0, 200)) if (f && typeof f.cwd === 'string' && f.cwd && typeof f.text === 'string' && f.text) contexts.set(normDir(f.cwd), { text: f.text.slice(0, 6000), at: now });
  contextsAt = now;
  return true;
}
let contextsAt = 0;
function contextFor(cwd, session) {
  if (Date.now() - contextsAt > CONTEXT_TTL_MS) return null; // the app is not open: nothing
  const c = normDir(cwd);
  let best = null;
  for (const [dir, v] of contexts) if (c === dir || c.startsWith(dir + '/')) { if (!best || dir.length > best.dir.length) best = { dir, ...v }; }
  if (!best) return null;
  return best.text.split('{{tasky}}').join('node "' + TASKY_CLI + '"').split('{{session}}').join(String(session || '').slice(0, 80));
}

// ---- "Declare your task" reminder ----
// An agent that starts editing in a linked folder without saying which task it works on gets a short note (the
// synchronous --remind hook, edit tools only). Once per session; never blocks; nothing when the app is not open.
const links = new Set(), declared = new Set(), reminded = new Set();
let remindText = '';
function setRemind(input) {
  links.clear(); declared.clear();
  for (const d of (Array.isArray(input.links) ? input.links : []).slice(0, 200)) if (typeof d === 'string' && d) links.add(normDir(d));
  for (const x of (Array.isArray(input.declared) ? input.declared : []).slice(0, 500)) if (typeof x === 'string' && x) declared.add(x.slice(0, 200));
  remindText = typeof input.remind === 'string' ? input.remind.slice(0, 2000) : '';
}
function remindFor(cwd, session) {
  if (!session || !remindText || reminded.has(session) || declared.has(session)) return null;
  if (Date.now() - contextsAt > CONTEXT_TTL_MS) return null; // the app is not open: nothing
  const c = normDir(cwd);
  if (![...links].some((d) => c === d || c.startsWith(d + '/'))) return null;
  reminded.add(session);
  if (reminded.size > 2000) reminded.delete(reminded.values().next().value);
  return remindText.split('{{tasky}}').join('node "' + TASKY_CLI + '"');
}

// ---- Agent actions on Tasky ----
// bridge/tasky.mjs sends the action; the bridge holds it until the open app picks it up (it comes with GET /agents) and
// answers (POST /result). If the app is not open, the command is told right away and nothing is kept: nothing is
// silently lost.
const ACTION_MS = Number(process.env.TASKY_BRIDGE_ACTION_MS || 25000);
const APP_SEEN_MS = 10000;
const actions = new Map(); // id → { id, session, cwd, action, args, file, delivered, res, timer }
let appSeen = 0;
function sessionForAction(input) {
  const open = [...sessions.values()].filter((x) => x.state !== 'ended');
  if (typeof input.session === 'string' && input.session) return sessions.get(input.session) || null;
  const c = normDir(input.cwd);
  const inHere = (x) => x.cwd && (c === normDir(x.cwd) || c.startsWith(normDir(x.cwd) + '/'));
  // The Claude Code process running the command; if several sessions share it, the one in this folder.
  if (pid(input.claude_pid)) {
    const same = open.filter((x) => x.claude && x.claude.pid === input.claude_pid);
    if (same.length === 1) return same[0];
    const sameHere = same.filter(inHere);
    if (sameHere.length === 1) return sameHere[0];
  }
  // No known process: the only open session whose folder contains the folder the command ran from.
  const here = open.filter(inHere);
  return here.length === 1 ? here[0] : here.length > 1 ? 'many' : null;
}
function finishAction(a, code, body) {
  if (!actions.has(a.id)) return;
  actions.delete(a.id);
  clearTimeout(a.timer);
  try { send(a.res, code, body); } catch {}
}

// ---- Saving and restoring open sessions ----
let saveTimer = null;
function saveSoon() {
  clearTimeout(saveTimer);
  if (!STATE_FILE) return;
  saveTimer = setTimeout(() => {
    try {
      const open = [...sessions.values()].filter((x) => x.state !== 'ended');
      mkdirSync(dirname(STATE_FILE), { recursive: true });
      writeFileSync(STATE_FILE + '.tmp', JSON.stringify({ version: 1, sessions: open }));
      renameSync(STATE_FILE + '.tmp', STATE_FILE);
    } catch {}
  }, 200);
  saveTimer.unref?.();
}
// On start only sessions whose Claude Code is still alive come back. Those without a known process come back if they
// had a notice recently (their next notice confirms it).
async function restore() {
  let saved = [];
  try { if (STATE_FILE) saved = JSON.parse(readFileSync(STATE_FILE, 'utf8')).sessions || []; } catch {}
  if (!saved.length) return;
  const all = saved.some((x) => x.claude) ? await processes.listProcesses() : [];
  const now = Date.now();
  for (const x of saved) {
    if (!x || typeof x.session !== 'string' || x.state === 'ended') continue;
    if (x.claude) { if (!aliveIn(all, x.claude)) continue; }
    else if (now - (x.last || 0) > 30 * 60 * 1000) continue;
    sessions.set(x.session, x);
  }
  saveSoon();
}
const aliveIn = (all, c) => { const p = all.find((q) => q.pid === c.pid); return !!p && processes.isClaude(p) && (!c.created || !p.created || p.created === c.created); };

// ---- Sessions that close without notice ----
let checking = false;
async function checkAlive(now = Date.now()) {
  const open = [...sessions.values()].filter((x) => x.state !== 'ended');
  if (checking || !open.length) return;
  checking = true;
  try {
    const all = open.some((x) => x.claude) ? await processes.listProcesses() : [];
    let changed = false;
    for (const x of open) {
      const gone = x.claude ? (all.length && !aliveIn(all, x.claude)) : now - (x.last || 0) > NOPID_MS;
      if (gone) { x.state = 'ended'; x.ended = Date.now(); x.gone = true; changed = true; }
    }
    if (changed) saveSoon();
  } finally { checking = false; }
}

function sweep(now = Date.now()) {
  for (const [id, s] of sessions) {
    if (s.state === 'ended') { if (now - s.ended >= FORGET_MS) sessions.delete(id); }
    else if (s.state === 'working' && now - s.last >= IDLE_MS) s.state = 'waiting';
  }
}

function list() {
  sweep();
  return [...sessions.values()].map((s) => ({ session: s.session, transcript: s.transcript || null, source: s.source || null, cwd: s.cwd, state: s.state, last: new Date(s.last).toISOString(), started: new Date(s.started).toISOString(), canEnd: !!s.claude && s.state !== 'ended', pid: s.claude ? s.claude.pid : null, gone: !!s.gone, activity: publicActivity(s), ...(s.promptIds ? { promptIds: s.promptIds, promptAt: new Date(s.promptAt).toISOString() } : {}) }));
}
// What each conversation is doing, already summarized (without the internal list of reads).
function publicActivity(s) {
  const a = s.activity;
  if (!a) return null;
  return { line: a.line, since: a.since, waiting: a.waiting, waitingTool: a.waiting === 'permission' ? a.waitingTool || null : null, workingSince: a.workingSince, subagents: a.subagents || 0, tools: a.tools, touched: a.touched, started: a.started || s.started, ended: s.ended || null };
}

// Ending a session. Only processes the bridge registered through a hook, and only while they are still Claude Code
// (same Claude Code name or command line and same start time, so a reused PID is never touched).
async function endSession(id) {
  const s = sessions.get(id);
  if (!s) return { code: 404, body: { ok: false, ended: false, reason: 'unknown session' } };
  if (!s.claude) return { code: 409, body: { ok: false, ended: false, reason: 'the bridge does not know the Claude Code process of this session' } };
  const now = await processes.describe(s.claude.pid);
  if (!now) { s.state = 'ended'; s.ended = Date.now(); return { code: 200, body: { ok: true, ended: true, already: true, terminal: 'none', reason: 'the session had already ended' } }; }
  if (!processes.isClaude(now) || (s.claude.created && now.created && now.created !== s.claude.created)) return { code: 409, body: { ok: false, ended: false, reason: 'that process is no longer Claude Code' } };
  const ok = await processes.kill(s.claude.pid);
  if (!ok) return { code: 500, body: { ok: false, ended: false, reason: 'the process could not be ended' } };
  s.state = 'ended'; s.ended = Date.now(); s.last = s.ended; saveSoon();
  // The terminal is closed only if it was a shell started just for Claude Code and is still the same process.
  let terminal = 'none';
  if (s.terminal) {
    await new Promise((r) => setTimeout(r, 300)); // "cmd /c" closes by itself when Claude Code ends
    const t = await processes.describe(s.terminal.pid);
    const same = t && (!s.terminal.created || t.created === s.terminal.created);
    if (!same) terminal = s.terminal.closable ? 'closed' : 'none';
    else if (s.terminal.closable && processes.closableTerminal(t)) terminal = (await processes.kill(s.terminal.pid)) ? 'closed' : 'left-open';
    else terminal = 'left-open';
  }
  return { code: 200, body: { ok: true, ended: true, terminal } };
}

// CORS: /agents, /end, /quit, /context and /result require the X-Tasky header, which makes the browser ask first
// (preflight). A plain cross-site GET (an <img>, a form) sends no Origin, so without the header any page could poll
// /agents and mark the agents' pending actions as delivered before the app sees them.
// Only the app gets an answer (served by this bridge, or the team app), so no other web page can end sessions or give
// context to agents. The app opened from disk ("null" origin) does not connect: for agents it is opened at
// http://127.0.0.1:4317/ (node bridge/start.mjs).
const APP_ORIGINS = ['http://127.0.0.1:' + PORT, 'http://localhost:' + PORT];
const HOSTS = ['127.0.0.1:' + PORT, 'localhost:' + PORT];
// The origin of the team app (Team mode, published over https): scheme, host and port only.
const TEAM_ORIGIN = teamOrigin();
if (TEAM_ORIGIN) APP_ORIGINS.push(TEAM_ORIGIN);
const allowedOrigin = (origin) => !origin || APP_ORIGINS.includes(origin);
const BASE_HEADERS = { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', 'Access-Control-Allow-Private-Network': 'true' };
// origin false: no CORS headers at all, for answers meant only for programs on this computer.
function send(res, code, body, origin = '*') {
  const cors = origin === false ? {} : { 'Access-Control-Allow-Origin': origin, 'Access-Control-Allow-Methods': 'GET, POST, OPTIONS', 'Access-Control-Allow-Headers': 'Content-Type, X-Tasky', Vary: 'Origin' };
  res.writeHead(code, { ...BASE_HEADERS, ...cors });
  res.end(body == null ? '' : JSON.stringify(body));
}
const local = (req) => ['127.0.0.1', '::1', '::ffff:127.0.0.1'].includes(req.socket.remoteAddress);
function readJson(req, max = 1e6) {
  return new Promise((resolve) => {
    let raw = '';
    req.setEncoding('utf8');
    req.on('data', (c) => { raw += c; if (raw.length > max) req.destroy(); });
    req.on('end', () => { try { resolve(JSON.parse(raw)); } catch { resolve(null); } });
  });
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://' + HOST);
  const origin = req.headers.origin;
  if (!local(req)) return send(res, 403, { error: 'only from this computer' });
  if (!HOSTS.includes(String(req.headers.host || '').toLowerCase())) return send(res, 403, { error: 'only from this computer' }, 'null');
  if (req.method === 'OPTIONS') {
    if (!allowedOrigin(origin)) return send(res, 403, { error: 'origin not allowed' }, 'null');
    return send(res, 204, null, ['/agents', '/end', '/quit', '/context', '/action', '/actions', '/result'].includes(url.pathname) ? (origin || 'null') : '*');
  }
  // The app itself: http://127.0.0.1:4317/ serves src/index.html (read on every request, so it is always the latest).
  if (req.method === 'GET' && (url.pathname === '/' || url.pathname === '/index.html')) {
    try {
      const html = readFileSync(APP, 'utf8');
      res.writeHead(200, { 'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' });
      return res.end(html);
    } catch { return send(res, 500, { error: 'src/index.html could not be read' }); }
  }
  if (req.method === 'GET' && url.pathname === '/favicon.ico') {
    try { res.writeHead(200, { 'Content-Type': 'image/x-icon', 'Cache-Control': 'max-age=86400' }); return res.end(readFileSync(ICON)); }
    catch { return send(res, 404, { error: 'not found' }); }
  }
  // The app's probe after a failed poll: same origin answer as GET /agents, but it never touches the agents' actions.
  if (req.method === 'HEAD' && url.pathname === '/agents') return send(res, allowedOrigin(origin) ? 204 : 403, null, origin || '*');
  if (req.method === 'GET' && url.pathname === '/agents') {
    // Another origin gets nothing, but it can read the refusal, so the app can say "the bridge does not accept this
    // address" instead of a plain "off". It reveals no sessions or folders.
    if (!allowedOrigin(origin)) return send(res, 403, { error: 'origin not allowed', version: VERSION }, origin || 'null');
    if (req.headers['x-tasky'] !== '1') return send(res, 403, { error: 'missing X-Tasky header' }, 'null');
    // The open app polls here: that is how the bridge knows it is open, and it hands over the agents' pending actions.
    appSeen = Date.now();
    const pending = [...actions.values()].filter((a) => !a.delivered);
    for (const a of pending) a.delivered = true;
    return send(res, 200, { agents: list(), actions: pending.map((a) => ({ id: a.id, session: a.session, cwd: a.cwd, action: a.action, args: a.args, file: a.file })), bridge: { version: VERSION, started: STARTED, hooks: hookStats.count, lastHook: hookStats.last, lastEvent: hookStats.event, cli: TASKY_CLI } }, origin || '*');
  }
  if (req.method === 'POST' && url.pathname === '/action') {
    // Only from a program on this computer (bridge/tasky.mjs): a browser always sends Origin on a POST.
    if (origin) return send(res, 403, { ok: false, message: 'Not allowed from a web page.' }, 'null');
    const input = await readJson(req, 40e6);
    if (!input || typeof input.action !== 'string') return send(res, 400, { ok: false, message: 'Bad request.' });
    const s = sessionForAction(input);
    if (s === 'many') return send(res, 409, { ok: false, message: 'There are several Claude Code sessions in this folder. Run the command with --session=<your session id>. Nothing was changed.' });
    if (!s) return send(res, 404, { ok: false, message: 'Tasky does not know this Claude Code session (are the Tasky hooks installed? Run: node bridge/install-hooks.mjs). Nothing was changed.' });
    if (Date.now() - appSeen > APP_SEEN_MS) return send(res, 409, { ok: false, message: 'Tasky is not open on this computer, so nothing was changed. Ask the user to open Tasky, then try again.' });
    const a = { id: 'act_' + Date.now().toString(36) + Math.random().toString(36).slice(2, 8), session: s.session, cwd: s.cwd || input.cwd || '', action: input.action.slice(0, 20), args: input.args && typeof input.args === 'object' ? input.args : {}, file: input.file || null, delivered: false, res };
    a.timer = setTimeout(() => finishAction(a, 504, { ok: false, message: a.delivered ? 'Tasky received this but did not answer in time. Check Tasky before trying again: it may have been done.' : 'Tasky did not pick this up (is it still open?). Nothing was changed.' }), ACTION_MS);
    actions.set(a.id, a);
    return;
  }
  if (req.method === 'POST' && url.pathname === '/result') {
    if (req.headers['x-tasky'] !== '1' || (origin && !APP_ORIGINS.includes(origin))) return send(res, 403, { ok: false, reason: 'not allowed' }, 'null');
    const input = await readJson(req);
    const a = input && actions.get(input.id);
    if (a) finishAction(a, 200, { ok: !!input.ok, message: String(input.message || '').slice(0, 20000), ...(input.data !== undefined ? { data: input.data } : {}) });
    return send(res, 200, { ok: true }, origin || 'null');
  }
  // The version of the app this bridge serves (hash of src/index.html): the open app says when it changed.
  if (req.method === 'GET' && url.pathname === '/version') {
    if (!allowedOrigin(origin)) return send(res, 403, { error: 'origin not allowed' }, 'null');
    try { return send(res, 200, { build: createHash('sha256').update(readFileSync(APP)).digest('hex').slice(0, 12) }, origin || '*'); }
    catch { return send(res, 500, { error: 'src/index.html could not be read' }); }
  }
  if (req.method === 'GET' && url.pathname === '/context') {
    if (!allowedOrigin(origin)) return send(res, 403, { error: 'origin not allowed' }, 'null');
    const text = contextFor(url.searchParams.get('cwd') || '', url.searchParams.get('session') || '');
    return send(res, 200, text ? { text } : {}, origin || '*');
  }
  if (req.method === 'GET' && url.pathname === '/remind') {
    if (origin) return send(res, 403, { error: 'only from this computer' }, 'null'); // only the hook (no Origin)
    const text = remindFor(url.searchParams.get('cwd') || '', url.searchParams.get('session') || '');
    return send(res, 200, text ? { text } : {});
  }
  if (req.method === 'POST' && url.pathname === '/context') {
    if (req.headers['x-tasky'] !== '1' || (origin && !APP_ORIGINS.includes(origin))) return send(res, 403, { ok: false, reason: 'not allowed' }, 'null');
    const input = await readJson(req);
    const ok = setContexts(input && input.folders);
    if (ok) setRemind(input);
    return send(res, ok ? 200 : 400, { ok: true }, origin || 'null');
  }
  if (req.method === 'GET' && url.pathname === '/health') return send(res, 200, { ok: true, port: PORT, pid: process.pid, version: VERSION, started: STARTED, appOrigin: TEAM_ORIGIN }, false);
  if (req.method === 'GET' && url.pathname === '/needpid') { const s = sessions.get(url.searchParams.get('session') || ''); return send(res, 200, { need: !s || !s.claude }); }
  if (req.method === 'POST' && url.pathname === '/hook') {
    if (origin) return send(res, 403, { ok: false, reason: 'only from this computer' }, 'null'); // only the hooks (no Origin)
    const input = await readJson(req);
    return send(res, onHook(input) ? 200 : 400, { ok: true });
  }
  // Stopping the bridge from the app (Agents panel). Same guards as /end.
  if (req.method === 'POST' && url.pathname === '/quit') {
    if (req.headers['x-tasky'] !== '1' || (origin && !APP_ORIGINS.includes(origin))) return send(res, 403, { ok: false, reason: 'not allowed' }, 'null');
    send(res, 200, { ok: true }, origin || 'null');
    clearTimeout(saveTimer);
    if (STATE_FILE) try { const open = [...sessions.values()].filter((x) => x.state !== 'ended'); mkdirSync(dirname(STATE_FILE), { recursive: true }); writeFileSync(STATE_FILE, JSON.stringify({ version: 1, sessions: open })); } catch {}
    setTimeout(() => { server.close(); process.exit(0); }, 150);
    return;
  }
  if (req.method === 'POST' && url.pathname === '/end') {
    if (req.headers['x-tasky'] !== '1' || (origin && !APP_ORIGINS.includes(origin))) return send(res, 403, { ok: false, reason: 'not allowed' }, 'null');
    const input = await readJson(req);
    const r = await endSession(input && typeof input.session === 'string' ? input.session : '');
    return send(res, r.code, r.body, origin || 'null');
  }
  send(res, 404, { error: 'not found' });
});

setInterval(sweep, Math.min(30000, Math.max(250, Math.floor(IDLE_MS / 4)))).unref();
setInterval(() => { checkAlive().catch(() => {}); }, ALIVE_MS).unref();
server.on('error', (e) => {
  if (e.code === 'EADDRINUSE') console.log('Tasky bridge: the port ' + PORT + ' is already in use (is the bridge already running?).');
  else console.log('Tasky bridge: ' + e.message);
  process.exit(1);
});
await restore().catch(() => {});
server.listen(PORT, HOST, () => console.log('Tasky bridge ' + VERSION + ' listening on http://' + HOST + ':' + PORT + (TEAM_ORIGIN ? ' (team app: ' + TEAM_ORIGIN + ')' : '') + '. To turn it off: "Turn off" in Tasky (Agents), or close this window.'));
