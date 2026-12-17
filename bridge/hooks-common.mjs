// Shared parts of the Tasky hook installer and uninstaller.
import { existsSync, readFileSync, writeFileSync, copyFileSync, mkdirSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

export const HOOK = resolve(dirname(fileURLToPath(import.meta.url)), 'tasky-hook.mjs');
// Conversation state, plus what the agent is doing: tools (before and after), permission requests and notices (it is
// waiting for its owner) and subagents. All run in the background except SessionEnd and the context hook.
export const EVENTS = ['SessionStart', 'UserPromptSubmit', 'Stop', 'SessionEnd', 'PreToolUse', 'PostToolUse', 'PermissionRequest', 'Notification', 'SubagentStart', 'SubagentStop'];
// Also a short synchronous PreToolUse hook for the edit tools only: the "declare your task" reminder. With no bridge,
// or when it does not apply, it prints nothing.
export const REMIND_MATCHER = 'Edit|MultiEdit|Write|NotebookEdit';
export const arg = (name) => { const a = process.argv.find((x) => x.startsWith('--' + name + '=')); return a ? a.slice(name.length + 3) : null; };

// The Claude Code user settings file (~/.claude/settings.json), or the one given with --settings=.
export function settingsPath() {
  const base = process.env.CLAUDE_CONFIG_DIR || join(homedir(), '.claude');
  return resolve(arg('settings') || join(base, 'settings.json'));
}

// A hook group belongs to Tasky when one of its commands runs tasky-hook.mjs.
export const isTasky = (group) => !!group && Array.isArray(group.hooks) &&
  group.hooks.some((h) => [h.command, ...(Array.isArray(h.args) ? h.args : [])].some((x) => typeof x === 'string' && x.includes('tasky-hook.mjs')));

export function read(file) {
  if (!existsSync(file)) return { data: {}, existed: false };
  const text = readFileSync(file, 'utf8');
  if (!text.trim()) return { data: {}, existed: true };
  const data = JSON.parse(text); // invalid JSON: the caller stops without changing anything
  if (!data || typeof data !== 'object' || Array.isArray(data)) throw new Error('the file is not a JSON object');
  return { data, existed: true };
}

export function backup(file) {
  const d = new Date(), p = (n) => String(n).padStart(2, '0');
  const stamp = d.getFullYear() + p(d.getMonth() + 1) + p(d.getDate()) + '-' + p(d.getHours()) + p(d.getMinutes()) + p(d.getSeconds());
  const to = file + '.tasky-backup-' + stamp;
  copyFileSync(file, to);
  return to;
}

export function write(file, data) {
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, JSON.stringify(data, null, 2) + '\n');
}

// Removes the Tasky groups from every event and drops events left empty. Returns how many groups were removed.
export function strip(data) {
  let removed = 0;
  if (!data.hooks || typeof data.hooks !== 'object') return 0;
  for (const ev of Object.keys(data.hooks)) {
    if (!Array.isArray(data.hooks[ev])) continue;
    const before = data.hooks[ev].length;
    data.hooks[ev] = data.hooks[ev].filter((g) => !isTasky(g));
    removed += before - data.hooks[ev].length;
    if (!data.hooks[ev].length) delete data.hooks[ev];
  }
  if (!Object.keys(data.hooks).length) delete data.hooks;
  return removed;
}
