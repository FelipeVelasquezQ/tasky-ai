// Claude Code hook for Tasky: tells the bridge WHAT each conversation is doing, as a summary, and exits.
// It never fails or slows Claude Code down: it runs in the background (async in the settings), and with no bridge,
// or on any error, it exits 0, quietly and fast.
//
// Privacy (required): the bridge receives ONLY a summary:
//   - the event and the session (id, folder, transcript path, source or reason);
//   - the KIND of tool (read, edit, write, command, search, web, agent, question, plan, mcp, other);
//   - when it applies, the file name as a path relative to the project folder (none outside it);
//   - for Notification only the notice type; for Subagent* only the agent type.
// Never file contents, prompt text, answers, command text (it may hold secrets: a command is just "command"), search
// patterns, web addresses or messages. tests/bridge.test.mjs fails if any of that leaves this file.
//
//   node bridge/tasky-hook.mjs [--port=4317]              (every event, in the background)
//   node bridge/tasky-hook.mjs --context [--port=4317]    (SessionStart: the short Tasky context)
//   node bridge/tasky-hook.mjs --remind [--port=4317]     (PreToolUse of the edit tools: if the agent edits in a linked
//                                                         folder without having declared a task, a short note; once per
//                                                         session, never blocking)
const arg = (name) => { const a = process.argv.find((x) => x.startsWith('--' + name + '=')); return a ? a.slice(name.length + 3) : null; };
const PORT = Number(arg('port') || process.env.TASKY_BRIDGE_PORT || 4317);
const BASE = 'http://127.0.0.1:' + PORT;

function readStdin(ms) {
  return new Promise((resolve) => {
    let data = '';
    const done = () => resolve(data);
    const timer = setTimeout(done, ms);
    try {
      process.stdin.setEncoding('utf8');
      process.stdin.on('data', (c) => { data += c; if (data.length > 4e6) { clearTimeout(timer); done(); } });
      process.stdin.on('end', () => { clearTimeout(timer); done(); });
      process.stdin.on('error', () => { clearTimeout(timer); done(); });
    } catch { clearTimeout(timer); done(); }
  });
}
async function call(path, init, ms) {
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), ms);
  try { return await fetch(BASE + path, { ...init, signal: ctrl.signal }); } catch { return null; } finally { clearTimeout(timer); }
}

// ---- The summary ----
const TOOL = {
  Read: 'read', NotebookRead: 'read', Edit: 'edit', MultiEdit: 'edit', NotebookEdit: 'edit', Write: 'write',
  Bash: 'command', PowerShell: 'command', BashOutput: 'command', KillShell: 'command',
  Grep: 'search', Glob: 'search', LS: 'search', WebFetch: 'web', WebSearch: 'web',
  Agent: 'agent', Task: 'agent', AskUserQuestion: 'question', TodoWrite: 'plan', TaskCreate: 'plan', TaskUpdate: 'plan', ExitPlanMode: 'plan', EnterPlanMode: 'plan',
};
export const toolKind = (name) => { const n = String(name || ''); return TOOL[n] || (n.startsWith('mcp__') ? 'mcp' : 'other'); };
// Path relative to the project folder, only when the file is inside it (otherwise none).
export function relative(file, cwd) {
  if (typeof file !== 'string' || !file || typeof cwd !== 'string' || !cwd) return null;
  const norm = (p) => p.replace(/\\/g, '/').replace(/\/+$/, '');
  const f = norm(file), c = norm(cwd);
  const win = /^[A-Za-z]:\//.test(f) || /^[A-Za-z]:\//.test(c);
  const inside = win ? f.toLowerCase().startsWith(c.toLowerCase() + '/') : f.startsWith(c + '/');
  if (!inside) {
    if (/^(\/|[A-Za-z]:\/)/.test(f) || f.startsWith('..')) return null;
    return f.replace(/^\.\//, '').slice(0, 200) || null; // it was already relative
  }
  return f.slice(c.length + 1).slice(0, 200) || null;
}
const FILE_TOOLS = new Set(['read', 'edit', 'write']);
const NOTICE = new Set(['permission_prompt', 'idle_prompt', 'elicitation_dialog', 'elicitation_url_dialog', 'agent_needs_input']);
const clip = (v, n) => (typeof v === 'string' ? v.slice(0, n) : undefined);
// From a prompt's text only what looks like a task id ("S3", "AB12", "E-4") leaves, at most 8.
// The text never leaves this process; the app decides whether any id is an open task of the linked project.
export function taskIds(text) {
  const out = [];
  for (const m of String(text || '').slice(0, 20000).matchAll(/(?<![\w-])([A-Za-z]{1,4})-?(\d{1,4})(?![\w-])/g)) {
    const id = (m[1] + m[2]).toUpperCase();
    if (!out.includes(id)) out.push(id);
    if (out.length >= 8) break;
  }
  return out;
}
export function summary(input) {
  const ev = input.hook_event_name;
  // The transcript identifies the conversation (a fallback for the id): only its path, never its content.
  const out = { hook_event_name: ev, session_id: clip(input.session_id, 200), transcript_path: input.transcript_path, cwd: clip(input.cwd, 1000) };
  out.transcript_path = clip(out.transcript_path, 1000);
  if (ev === 'SessionStart') out.source = clip(input.source, 40);
  if (ev === 'UserPromptSubmit') { const ids = taskIds(input.prompt); if (ids.length) out.ids = ids; }
  if (ev === 'SessionEnd') out.reason = clip(input.reason, 40);
  if (ev === 'PreToolUse' || ev === 'PostToolUse' || ev === 'PostToolUseFailure' || ev === 'PermissionRequest') {
    out.tool = toolKind(input.tool_name);
    if (FILE_TOOLS.has(out.tool)) {
      const ti = input.tool_input && typeof input.tool_input === 'object' ? input.tool_input : {};
      const file = relative(ti.file_path || ti.notebook_path || ti.path, input.cwd);
      if (file) out.file = file; else if (ti.file_path || ti.notebook_path || ti.path) out.outside = true;
    }
  }
  if (ev === 'Notification') out.notification = NOTICE.has(input.notification_type) ? input.notification_type : 'other';
  if (ev === 'SubagentStart' || ev === 'SubagentStop') out.agent_type = /^[\w .-]{1,40}$/.test(String(input.agent_type || '')) ? input.agent_type : 'agent';
  for (const k of Object.keys(out)) if (out[k] === undefined) delete out[k];
  return out;
}

// ---- Run ----
const main = process.argv[1] && /tasky-hook\.mjs$/i.test(process.argv[1].replace(/\\/g, '/'));
if (main) {
  try {
    const raw = await readStdin(1000);
    const input = JSON.parse(raw);
    const event = input.hook_event_name;
    if (process.argv.includes('--context')) {
      // When a session starts in a linked folder, Tasky gives the agent a short context. If the bridge or the app is
      // not open, or the folder is not linked, nothing is printed and the session starts as usual.
      if (event === 'SessionStart') {
        const r = await call('/context?cwd=' + encodeURIComponent(input.cwd || '') + '&session=' + encodeURIComponent(input.session_id || ''), {}, 800);
        const data = r && r.ok ? await r.json().catch(() => null) : null;
        if (data && typeof data.text === 'string' && data.text) process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: 'SessionStart', additionalContext: data.text } }));
      }
    } else if (process.argv.includes('--remind')) {
      // The note reaches Claude as additional context; it never decides permissions (it neither blocks nor approves).
      if (event === 'PreToolUse') {
        const r = await call('/remind?cwd=' + encodeURIComponent(input.cwd || '') + '&session=' + encodeURIComponent(input.session_id || ''), {}, 800);
        const data = r && r.ok ? await r.json().catch(() => null) : null;
        if (data && typeof data.text === 'string' && data.text) process.stdout.write(JSON.stringify({ hookSpecificOutput: { hookEventName: 'PreToolUse', additionalContext: data.text } }));
      }
    } else {
      const body = summary(input);
      let wantProcess = event === 'SessionStart';
      if (event === 'UserPromptSubmit') {
        const r = await call('/needpid?session=' + encodeURIComponent(input.session_id || ''), {}, 500);
        wantProcess = !!(r && r.ok && (await r.json().catch(() => ({}))).need);
      }
      if (wantProcess) {
        try {
          const { findClaude } = await import('./processes.mjs');
          const found = await findClaude(process.pid);
          if (found) Object.assign(body, found);
        } catch {}
      }
      await call('/hook', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body) }, 700);
    }
  } catch {}
  process.exit(0);
}
