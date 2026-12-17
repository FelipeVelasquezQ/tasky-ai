// Adds the Tasky hooks to the Claude Code user settings, keeping any hooks already there.
//   node bridge/install-hooks.mjs                  (~/.claude/settings.json, port 4317)
//   node bridge/install-hooks.mjs --port=5000      (when the bridge runs on another port)
//   node bridge/install-hooks.mjs --settings=PATH  (another settings file)
// Writes a backup next to the file before changing it. To undo: node bridge/uninstall-hooks.mjs
import { HOOK, EVENTS, REMIND_MATCHER, arg, settingsPath, read, backup, write, strip } from './hooks-common.mjs';

const file = settingsPath();
const port = arg('port');
let data, existed;
try { ({ data, existed } = read(file)); }
catch (e) { console.log('Nothing was changed: ' + file + ' could not be read as JSON (' + e.message + ').'); process.exit(1); }

const copy = existed ? backup(file) : null;
strip(data); // if they were already installed, they are replaced instead of duplicated
data.hooks = data.hooks && typeof data.hooks === 'object' ? data.hooks : {};
for (const ev of EVENTS) {
  const hook = {
    type: 'command',
    command: process.execPath,                         // the same Node that ran the installer
    args: [HOOK, ...(port ? ['--port=' + port] : [])],
    timeout: ev === 'SessionEnd' ? 2 : 5,              // seconds
  };
  if (ev !== 'SessionEnd') hook.async = true;          // in the background: never slows Claude Code down
  if (!Array.isArray(data.hooks[ev])) data.hooks[ev] = [];
  const group = { hooks: [hook] };
  // SessionStart also gets the short Tasky context. That hook waits (briefly) so it can deliver it; with no bridge, or
  // in a folder that is not linked, it prints nothing and the session starts as usual.
  if (ev === 'SessionStart') group.hooks.push({ type: 'command', command: process.execPath, args: [HOOK, '--context', ...(port ? ['--port=' + port] : [])], timeout: 3 });
  data.hooks[ev].push(group);
  // The "declare your task" reminder, in its own group (edit tools only).
  if (ev === 'PreToolUse') data.hooks[ev].push({ matcher: REMIND_MATCHER, hooks: [{ type: 'command', command: process.execPath, args: [HOOK, '--remind', ...(port ? ['--port=' + port] : [])], timeout: 3 }] });
}
write(file, data);

console.log('Tasky hooks installed in ' + file);
console.log('  Events: ' + EVENTS.join(', ') + '. Your other hooks were kept.');
console.log('  Tasky only gets a summary: the kind of tool and the file name inside the project. Never prompts, answers, file contents or command text.');
if (copy) console.log('  Backup of the previous file: ' + copy);
console.log('To undo: node bridge/uninstall-hooks.mjs' + (arg('settings') ? ' --settings=' + arg('settings') : '') + (copy ? '   (or copy the backup back over ' + file + ')' : ''));
console.log('New Claude Code sessions will use the hooks; restart the ones already open.');
