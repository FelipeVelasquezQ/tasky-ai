// Opens Tasky as an app: leaves the current bridge running (hidden, no console window), waits until it answers and
// opens http://127.0.0.1:4317/ in an Edge or Chrome app window (--app: no tabs or address bar). If neither is found,
// it opens the default browser.
//
// The bridge left running is always the one in this folder, with this version and this team app address:
//   - if a bridge of another version (or one that accepts another app address) answers on the port, it is asked to
//     quit (/quit); if it does not, its process is ended (only if it is a Tasky bridge: node with tasky-bridge.mjs);
//   - if the port is held by a bridge that no longer answers, it is ended too; if another program holds it, it is
//     left alone and the launcher says so;
//   - the new bridge runs detached, with no window: it keeps running after everything else closes, until "Turn off"
//     in Tasky.
//
//   node bridge/start.mjs [--port=4317] [--bridge-only] [--app-origin=https://…] [--dry-run]
//     --bridge-only   only the bridge, no window (for the team app, which is opened at its own address)
//     --app-origin    the team app address the bridge accepts (default: appUrl in config/tasky-config.json)
//     --dry-run       gets the bridge ready but does not open the browser; prints what it did, as JSON
import { spawn } from 'node:child_process';
import net from 'node:net';
import { existsSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { join } from 'node:path';
import { bridgeVersion, teamOrigin } from './version.mjs';
import * as processes from './processes.mjs';

const arg = (name) => { const a = process.argv.find((x) => x.startsWith('--' + name + '=')); return a ? a.slice(name.length + 3) : null; };
const PORT = Number(arg('port') || process.env.TASKY_BRIDGE_PORT || 4317);
const BASE = 'http://127.0.0.1:' + PORT + '/';
const DRY = process.argv.includes('--dry-run');
const ONLY = process.argv.includes('--bridge-only');
const BRIDGE = fileURLToPath(new URL('./tasky-bridge.mjs', import.meta.url));
const VERSION = bridgeVersion();
const ORIGIN = teamOrigin();
const wait = (ms) => new Promise((r) => setTimeout(r, ms));

async function health() {
  try { const r = await fetch(BASE + 'health', { signal: AbortSignal.timeout(800) }); return r.ok ? await r.json() : null; } catch { return null; }
}
const current = (h) => !!h && h.version === VERSION && (h.appOrigin || null) === ORIGIN;
// The port is really free if this process can listen on it (a bridge that is quitting takes a moment to release it).
const portFree = () => new Promise((resolve) => { const srv = net.createServer(); srv.once('error', () => resolve(false)); srv.listen(PORT, '127.0.0.1', () => srv.close(() => resolve(true))); });
async function until(cond, ms) { const t0 = Date.now(); while (Date.now() - t0 < ms) { if (await cond()) return true; await wait(150); } return false; }

// Stops the bridge holding the port: first it asks (/quit, without Origin, like a program on this computer); if the
// bridge does not quit, its process is ended, but only if it is a Tasky bridge.
async function stopOld(h) {
  try { await fetch(BASE + 'quit', { method: 'POST', headers: { 'X-Tasky': '1' }, signal: AbortSignal.timeout(1500) }); } catch {}
  if (await until(portFree, 3000)) return { stopped: 'quit' };
  const pid = (h && h.pid) || await processes.portOwner(PORT);
  if (!pid) return { stopped: 'gone' };
  const p = await processes.describe(pid);
  if (!processes.isBridge(p)) return { stopped: false, blocker: p ? { pid, name: p.name } : { pid } };
  await processes.kill(pid);
  return (await until(portFree, 4000)) ? { stopped: 'killed', pid } : { stopped: false, blocker: { pid, name: p.name } };
}

const result = { url: BASE, version: VERSION, appOrigin: ORIGIN, bridge: 'running', replaced: null, bridgePid: null };
let h = await health();
if (!current(h)) {
  const occupied = h || await processes.portOwner(PORT);
  if (occupied) {
    const r = await stopOld(h);
    result.replaced = { version: (h && h.version) || 'unknown (old or not answering)', appOrigin: (h && h.appOrigin) || null, ...r };
    if (!r.stopped) {
      result.bridge = 'blocked';
      const msg = 'Tasky: the port ' + PORT + ' is used by another program (' + (r.blocker && r.blocker.name || 'PID ' + (r.blocker && r.blocker.pid)) + '). Close it, or start the bridge on another port with --port=.';
      if (DRY) console.log(JSON.stringify(result)); else console.log(msg);
      process.exit(1);
    }
  }
  // A separate process with no visible console that stays alive after this script ends. If the port has not been
  // released yet, it tries again.
  for (let attempt = 0; attempt < 3 && !current(h); attempt++) {
    await until(portFree, 3000);
    const child = spawn(process.execPath, [BRIDGE, '--port=' + PORT, ...(arg('app-origin') ? ['--app-origin=' + arg('app-origin')] : [])], { detached: true, stdio: 'ignore', windowsHide: true });
    child.unref();
    h = null;
    await until(async () => current(h = await health()), 4000);
  }
  result.bridge = 'started';
}
if (!current(h)) result.bridge = 'failed';
result.bridgePid = h ? h.pid : null;

const browser = ONLY ? null : findBrowser();
result.browser = browser;
result.args = browser ? ['--app=' + BASE] : [];
if (DRY) { console.log(JSON.stringify(result)); process.exit(result.bridge === 'failed' ? 1 : 0); }
if (ONLY) {
  console.log(result.bridge === 'failed' ? 'Tasky: the bridge did not start.' : 'Tasky bridge ' + VERSION + ' is on (' + BASE + (ORIGIN ? ', team app: ' + ORIGIN : '') + (result.replaced ? '; replaced an older bridge' : '') + '). It runs in the background: turn it off from Tasky (Agents → Turn off).');
  process.exit(result.bridge === 'failed' ? 1 : 0);
}
if (result.bridge === 'failed') {
  // No bridge: open the app from disk, in manual mode.
  const file = fileURLToPath(new URL('../src/index.html', import.meta.url));
  if (browser) spawn(browser, ['--app=file:///' + file.replace(/\\/g, '/')], { detached: true, stdio: 'ignore' }).unref();
  else spawn('cmd.exe', ['/c', 'start', '""', file], { detached: true, stdio: 'ignore', windowsHide: true }).unref();
  process.exit(1);
}
if (browser) spawn(browser, ['--app=' + BASE], { detached: true, stdio: 'ignore' }).unref();
else if (process.platform === 'win32') spawn('cmd.exe', ['/c', 'start', '""', BASE], { detached: true, stdio: 'ignore', windowsHide: true }).unref();
else spawn(process.platform === 'darwin' ? 'open' : 'xdg-open', [BASE], { detached: true, stdio: 'ignore' }).unref();

// Edge or Chrome: usual paths on Windows (and on macOS/Linux, just in case).
function findBrowser() {
  const env = process.env;
  const win = [
    [env['ProgramFiles(x86)'], 'Microsoft/Edge/Application/msedge.exe'], [env.ProgramFiles, 'Microsoft/Edge/Application/msedge.exe'], [env.LOCALAPPDATA, 'Microsoft/Edge/Application/msedge.exe'],
    [env.ProgramFiles, 'Google/Chrome/Application/chrome.exe'], [env['ProgramFiles(x86)'], 'Google/Chrome/Application/chrome.exe'], [env.LOCALAPPDATA, 'Google/Chrome/Application/chrome.exe'],
  ].filter(([base]) => base).map(([base, rel]) => join(base, rel));
  const other = ['/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge', '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', '/usr/bin/microsoft-edge', '/usr/bin/google-chrome', '/usr/bin/chromium'];
  return [...(process.platform === 'win32' ? win : other)].find((p) => existsSync(p)) || null;
}
