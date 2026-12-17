// Bridge version: a hash of its code (this file, tasky-bridge.mjs and processes.mjs). Two bridges with the same version
// run the same code. The bridge reports it in /health and /agents; the launcher (start.mjs) replaces a bridge with a
// different version, and the Agents panel shows it.
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

export function bridgeVersion() {
  const h = createHash('sha256');
  for (const f of ['./version.mjs', './tasky-bridge.mjs', './processes.mjs']) {
    try { h.update(readFileSync(fileURLToPath(new URL(f, import.meta.url)))); } catch { h.update('-'); }
  }
  return h.digest('hex').slice(0, 12);
}

// The origin of the published team app: --app-origin=https://…, TASKY_APP_ORIGIN or appUrl in config/tasky-config.json.
// Scheme, host and port only. (Used by the bridge and the launcher.)
export function teamOrigin(argv = process.argv, env = process.env) {
  const a = argv.find((x) => x.startsWith('--app-origin='));
  let raw = (a ? a.slice('--app-origin='.length) : '') || env.TASKY_APP_ORIGIN || '';
  if (!raw) { try { raw = JSON.parse(readFileSync(fileURLToPath(new URL('../config/tasky-config.json', import.meta.url)), 'utf8')).appUrl || ''; } catch {} }
  try { const u = new URL(raw); return /^https?:$/.test(u.protocol) ? u.origin : null; } catch { return null; }
}
