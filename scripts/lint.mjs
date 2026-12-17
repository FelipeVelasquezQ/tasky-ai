// Lint with no dependencies: `node scripts/lint.mjs`. Exits with 1 and lists every problem it finds.
//
// - JavaScript: every .mjs/.js file is checked with `node --check`, and every inline <script> in src/index.html
//   (the app and its layout templates) is compiled with node:vm. Nothing is executed.
// - JSON files parse.
// - Text files use LF line endings, have no trailing spaces or tabs, and end with a newline.
// - Migrations are named NNNN_lowercase_words.sql and numbered without gaps, because they are applied in order.
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { join, relative, extname, dirname } from 'node:path';
import { spawnSync } from 'node:child_process';
import { Script } from 'node:vm';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SKIP = new Set(['.git', 'web', 'node_modules']);
const TEXT = new Set(['.mjs', '.js', '.ts', '.html', '.sql', '.md', '.json', '.yml', '.yaml', '.sh', '.css']);
// Minified third-party code is checked for syntax only.
const VENDOR = 'src/vendor/';
const problems = [];
const report = (file, msg) => problems.push(relative(ROOT, file).replace(/\\/g, '/') + ': ' + msg);

function walk(dir, out = []) {
  for (const name of readdirSync(dir)) {
    if (SKIP.has(name)) continue;
    const p = join(dir, name);
    if (statSync(p).isDirectory()) walk(p, out); else out.push(p);
  }
  return out;
}
const files = walk(ROOT);
const rel = (f) => relative(ROOT, f).replace(/\\/g, '/');

for (const f of files.filter((x) => TEXT.has(extname(x)) && !rel(x).startsWith(VENDOR))) {
  const text = readFileSync(f, 'utf8');
  if (text.includes('\r')) report(f, 'CRLF line endings (use LF)');
  if (text.length && !text.endsWith('\n')) report(f, 'no newline at the end of the file');
  text.split('\n').forEach((line, i) => {
    if (/[ \t]+$/.test(line)) report(f, `line ${i + 1}: trailing whitespace`);
    if (line.includes('\t') && extname(f) !== '.md') report(f, `line ${i + 1}: tab character`);
  });
}

for (const f of files.filter((x) => ['.mjs', '.js'].includes(extname(x)))) {
  const r = spawnSync(process.execPath, ['--check', f], { encoding: 'utf8' });
  if (r.status !== 0) report(f, 'syntax error\n' + (r.stderr || '').trim());
}

// The app's inline scripts, including the ones inside the layout templates (written as <\/script> there).
const html = readFileSync(join(ROOT, 'src/index.html'), 'utf8');
let blocks = 0;
for (const m of html.matchAll(/<script>([\s\S]*?)<\\?\/script>/g)) {
  blocks++;
  const line = html.slice(0, m.index).split('\n').length;
  try { new Script(m[1], { filename: 'src/index.html:' + line }); } catch (e) { report(join(ROOT, 'src/index.html'), `script at line ${line}: ${e.message}`); }
}
if (blocks === 0) report(join(ROOT, 'src/index.html'), 'no inline scripts found (did the file change shape?)');

for (const f of files.filter((x) => extname(x) === '.json')) {
  try { JSON.parse(readFileSync(f, 'utf8')); } catch (e) { report(f, 'invalid JSON: ' + e.message); }
}

const migrations = readdirSync(join(ROOT, 'db/migrations')).filter((n) => n.endsWith('.sql')).sort();
migrations.forEach((n, i) => {
  const f = join(ROOT, 'db/migrations', n);
  if (!/^\d{4}_[a-z0-9]+(_[a-z0-9]+)*\.sql$/.test(n)) report(f, 'name must look like 0001_lowercase_words.sql');
  if (Number(n.slice(0, 4)) !== i + 1) report(f, `expected number ${String(i + 1).padStart(4, '0')} (migrations are numbered without gaps)`);
});

if (problems.length) {
  console.error(problems.join('\n'));
  console.error(`\nlint: ${problems.length} problem(s).`);
  process.exit(1);
}
console.log(`lint: ok · ${files.length} files, ${blocks} inline scripts, ${migrations.length} migrations`);
