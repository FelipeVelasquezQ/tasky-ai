// Agent actions on Tasky: a Claude Code agent tells Tasky what it is doing instead of Tasky guessing.
// Path: this command → the local bridge → that person's open Tasky app → Actions, with that person's session.
// The bridge stores no credentials: if Tasky is not open, nothing is done and the command says so.
//
//   node bridge/tasky.mjs mine                        your open tasks in the project linked to this folder
//   node bridge/tasky.mjs task <id>                   one task: mission, planned files, deliverables, starting files
//   node bridge/tasky.mjs take <id>                   take it (it becomes yours and this agent's; To do → In progress)
//   node bridge/tasky.mjs status <id> <status>        todo | doing | blocked   (in Team mode never done: use review)
//   node bridge/tasky.mjs needs <id> "<reason>"       mark it Needs you, with what you need from the person
//   node bridge/tasky.mjs note <id> "<text>"          a note in the task thread (in Personal mode, in the history)
//   node bridge/tasky.mjs deliver <id> <file>         deliver a file as a new version (Team mode)
//   node bridge/tasky.mjs review <id> ["<note>"]      send it to review: this is how a task is finished
//   node bridge/tasky.mjs report [--today | --days=7 | --from=YYYY-MM-DD --to=YYYY-MM-DD] [--workflow=X] [--person=X] [--agent=X]
//   node bridge/tasky.mjs help
// Options: --session=<id> (otherwise the Claude Code session running it is looked up), --port=4317, --json.
import { readFileSync, statSync } from 'node:fs';
import { resolve, basename } from 'node:path';

const argv = process.argv.slice(2);
const opt = (n) => { const a = argv.find((x) => x.startsWith('--' + n + '=')); return a ? a.slice(n.length + 3) : null; };
const flag = (n) => argv.includes('--' + n);
const words = argv.filter((x) => !x.startsWith('--'));
const PORT = Number(opt('port') || process.env.TASKY_BRIDGE_PORT || 4317);
const BASE = 'http://127.0.0.1:' + PORT;
const [cmd, ...rest] = words;

const HELP = `Tasky actions for agents (talks to the Tasky bridge on this computer; Tasky must be open):
  node tasky.mjs mine                       your open tasks in the project linked to this folder
  node tasky.mjs task <id>                  mission, planned files, deliverables and starting files of a task
  node tasky.mjs take <id>                  take a task (it becomes yours and this agent's)
  node tasky.mjs status <id> <status>       todo | doing | blocked
  node tasky.mjs needs <id> "<reason>"      mark it Needs you, with what you need from the person
  node tasky.mjs note <id> "<text>"         add a note to the task thread
  node tasky.mjs deliver <id> <file>        deliver a file as a new version (Team mode)
  node tasky.mjs review <id> ["<note>"]     send it to review: this is how you finish a task
  node tasky.mjs report [--today | --days=7 | --from=YYYY-MM-DD --to=YYYY-MM-DD] [--workflow=X] [--person=X] [--agent=X]
You never approve or mark a task done, delete, invite or change roles.`;

function out(ok, message, data) {
  if (flag('json')) process.stdout.write(JSON.stringify({ ok, message, ...(data !== undefined ? { data } : {}) }) + '\n');
  else process.stdout.write(String(message || '').trim() + '\n');
  process.exit(ok ? 0 : 1);
}
const ACTIONS = new Set(['mine', 'task', 'take', 'status', 'needs', 'note', 'deliver', 'review', 'report']);
if (!cmd || cmd === 'help' || flag('help')) out(true, HELP);
if (!ACTIONS.has(cmd)) out(false, 'Unknown command "' + cmd + '".\n' + HELP);

const args = { id: rest[0] || null, value: rest.slice(1).join(' ') || null };
if (cmd === 'report') Object.assign(args, { today: flag('today'), days: opt('days') ? Number(opt('days')) : null, from: opt('from'), to: opt('to'), workflow: opt('workflow'), person: opt('person'), agent: opt('agent'), universe: opt('universe') });
if (['task', 'take', 'status', 'needs', 'note', 'deliver', 'review'].includes(cmd) && !args.id) out(false, 'Which task? Example: node tasky.mjs ' + cmd + ' A1' + (cmd === 'status' ? ' doing' : ''));
if (['status', 'needs', 'note', 'deliver'].includes(cmd) && !args.value) out(false, { status: 'Which status? todo, doing or blocked.', needs: 'What do you need from the person? Write it in quotes.', note: 'Write the note in quotes.', deliver: 'Which file? Give its path.' }[cmd]);

// Delivering a file: its content travels to this person's app, which uploads it with their session.
let file = null;
if (cmd === 'deliver') {
  const path = resolve(args.value);
  let st;
  try { st = statSync(path); } catch { out(false, 'The file ' + args.value + ' does not exist.'); }
  if (!st.isFile()) out(false, args.value + ' is not a file.');
  if (st.size > 25 * 1048576) out(false, args.value + ' is larger than 25 MB: Tasky does not take it.');
  file = { name: basename(path), size: st.size, data: readFileSync(path).toString('base64') };
}

// Which Claude Code session this is: --session, TASKY_SESSION, or the Claude Code process running this command.
let claude = null;
const session = opt('session') || process.env.TASKY_SESSION || null;
if (!session) {
  try { const { findClaude } = await import('./processes.mjs'); const found = await findClaude(process.pid); if (found && found.claude) claude = found.claude.pid; } catch {}
}

let res;
try {
  const ctrl = new AbortController();
  const t = setTimeout(() => ctrl.abort(), 40000);
  res = await fetch(BASE + '/action', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ action: cmd, args, session, claude_pid: claude, cwd: process.cwd(), file }), signal: ctrl.signal });
  clearTimeout(t);
} catch {
  out(false, 'The Tasky bridge is not running on this computer, so nothing was changed. Ask the user to open Tasky (its shortcut starts the bridge), then try again.');
}
let body = null;
try { body = await res.json(); } catch {}
if (!body) out(false, 'The Tasky bridge gave an unexpected answer (' + res.status + '). Nothing was changed.');
out(!!body.ok, body.message, body.data);
