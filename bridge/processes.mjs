// Processes: find the Claude Code process that launched a hook, describe a PID and end a session.
// No dependencies. On Windows it uses PowerShell (Get-CimInstance Win32_Process); elsewhere, ps.
//
// Process chain seen on Windows (native Claude Code):
//   node.exe (hook) ← … ← claude.exe ("claude") ← cmd.exe (interactive terminal) ← explorer.exe
// When Claude Code runs on Node (npm install), the process is node.exe with "@anthropic-ai/claude-code" or
// "claude-code/cli.js" in its command line.
import { execFile } from 'node:child_process';

const WIN = process.platform === 'win32';
const run = (cmd, args, ms = 5000) => new Promise((resolve) => {
  execFile(cmd, args, { encoding: 'utf8', timeout: ms, maxBuffer: 64 * 1024 * 1024, windowsHide: true }, (err, out) => resolve(err ? null : out));
});

// Process list: [{ pid, ppid, name, cmd, created }]
export async function listProcesses() {
  if (WIN) {
    const out = await run('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command',
      'Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,Name,CommandLine,@{n="Created";e={if($_.CreationDate){$_.CreationDate.ToUniversalTime().ToString("o")}}} | ConvertTo-Json -Compress']);
    if (!out) return [];
    try {
      const raw = JSON.parse(out);
      return (Array.isArray(raw) ? raw : [raw]).map((p) => ({ pid: p.ProcessId, ppid: p.ParentProcessId, name: p.Name || '', cmd: p.CommandLine || '', created: p.Created || '' }));
    } catch { return []; }
  }
  const out = await run('ps', ['-A', '-o', 'pid=,ppid=,lstart=,comm=,args=']);
  if (!out) return [];
  return out.split('\n').filter(Boolean).map((l) => {
    const m = /^\s*(\d+)\s+(\d+)\s+(\w{3}\s+\w{3}\s+\d+\s+[\d:]+\s+\d{4})\s+(\S+)\s+(.*)$/.exec(l);
    return m ? { pid: +m[1], ppid: +m[2], created: m[3], name: m[4].split('/').pop(), cmd: m[5] } : null;
  }).filter(Boolean);
}

// Is it Claude Code? By executable name or by command line.
export function isClaude(p) {
  if (!p) return false;
  const name = String(p.name).toLowerCase();
  if (name === 'claude.exe' || name === 'claude') return true;
  return /@anthropic-ai[\\/]+claude-code|claude-code[\\/]+cli(\.m?js)?\b/i.test(p.cmd || '');
}

// A terminal is closed only when that is safe: a shell started just to run Claude Code ("cmd /c claude",
// "powershell -Command claude" without -NoExit). An interactive shell is left open.
export function closableTerminal(p) {
  if (!p) return false;
  const name = String(p.name).toLowerCase(), cmd = String(p.cmd || '');
  if (!/claude/i.test(cmd)) return false;
  if (name === 'cmd.exe') return /\s\/c\s/i.test(' ' + cmd + ' ');
  if (name === 'powershell.exe' || name === 'pwsh.exe' || name === 'pwsh') return /\s-(c|command)\s/i.test(' ' + cmd + ' ') && !/-noexit/i.test(cmd);
  if (['bash', 'sh', 'zsh', 'bash.exe'].includes(name)) return /\s-c\s/.test(' ' + cmd + ' ');
  return false;
}
const SHELLS = ['cmd.exe', 'powershell.exe', 'pwsh.exe', 'pwsh', 'bash', 'bash.exe', 'sh', 'zsh', 'wt.exe', 'windowsterminal.exe', 'conhost.exe'];

// Walks up the parents of pid until it finds Claude Code. Returns { claude, terminal } or null.
export async function findClaude(pid = process.pid) {
  const all = await listProcesses();
  const by = new Map(all.map((p) => [p.pid, p]));
  let cur = by.get(pid), n = 0;
  while (cur && n++ < 30) {
    if (isClaude(cur)) {
      const parent = by.get(cur.ppid);
      const terminal = parent && SHELLS.includes(String(parent.name).toLowerCase())
        ? { pid: parent.pid, name: parent.name, created: parent.created, closable: closableTerminal(parent) } : null;
      return { claude: { pid: cur.pid, name: cur.name, created: cur.created }, terminal };
    }
    cur = by.get(cur.ppid);
  }
  return null;
}

export async function describe(pid) {
  return (await listProcesses()).find((p) => p.pid === pid) || null;
}

// Ends a process and its children.
export async function kill(pid) {
  if (WIN) { const out = await run('taskkill.exe', ['/PID', String(pid), '/T', '/F']); return out !== null; }
  try { process.kill(pid, 'SIGTERM'); return true; } catch { return false; }
}

// The process listening on a local port (or null). The launcher uses it to find an old bridge that no longer answers
// (for example one of another version holding the port).
export async function portOwner(port) {
  if (WIN) {
    const out = await run('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', `(Get-NetTCPConnection -LocalPort ${Number(port)} -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1).OwningProcess`]);
    const pid = Number(String(out || '').trim());
    return Number.isInteger(pid) && pid > 0 ? pid : null;
  }
  const out = await run('lsof', ['-nP', '-t', '-iTCP:' + Number(port), '-sTCP:LISTEN']);
  const pid = Number(String(out || '').trim().split('\n')[0]);
  return Number.isInteger(pid) && pid > 0 ? pid : null;
}
// A Tasky bridge (any version): node with tasky-bridge.mjs in its command line. Only those are ever closed; any other
// program on the port is left alone.
export const isBridge = (p) => !!p && /node(\.exe)?$/i.test(String(p.name)) && /tasky-bridge\.mjs/i.test(p.cmd || '');
