// Removes the Tasky hooks from the Claude Code user settings. Other hooks are kept.
//   node bridge/uninstall-hooks.mjs                  (~/.claude/settings.json)
//   node bridge/uninstall-hooks.mjs --settings=PATH
// Writes a backup next to the file before changing it.
import { existsSync } from 'node:fs';
import { settingsPath, read, backup, write, strip } from './hooks-common.mjs';

const file = settingsPath();
if (!existsSync(file)) { console.log('Nothing to do: ' + file + ' does not exist.'); process.exit(0); }
let data;
try { ({ data } = read(file)); }
catch (e) { console.log('Nothing was changed: ' + file + ' could not be read as JSON (' + e.message + ').'); process.exit(1); }
const removed = strip(data);
if (!removed) { console.log('Nothing to do: there were no Tasky hooks in ' + file + '.'); process.exit(0); }
const copy = backup(file);
write(file, data);
console.log('Tasky hooks removed from ' + file + ' (' + removed + ' entries). Your other hooks were kept.');
console.log('  Backup of the previous file: ' + copy);
