# Tasky · context for coding agents

Tasky is a visual project tracker for teams. Work is planned in `.tasky.md` handoff files and shown as a 3D universe:
every workflow is a galaxy, every task is a planet, every teammate is a ship. Claude Code agents show up live on the
task they are working on.

- **Personal mode**: `src/index.html` opened from disk, data in the browser, no account. With agents, it is opened at
  `http://127.0.0.1:4317/` by `node bridge/start.mjs`.
- **Team mode**: the same file plus Supabase (auth, Postgres with row-level security, storage, realtime).

## Map of the repo

| Path | What it is |
|---|---|
| `src/index.html` | The whole app, one file. |
| `src/vendor/supabase.js` | Supabase client, vendored. The only third-party code. |
| `bridge/` | Local bridge for Claude Code: the server (`tasky-bridge.mjs`), the hooks (`install-hooks.mjs`, `tasky-hook.mjs`), the agent commands (`tasky.mjs`) and the launcher (`start.mjs`). Optional: without it the app works in manual mode. |
| `scripts/` | `build-web.mjs` builds the deployable site into `web/`; `setup-sql.mjs` joins the migrations into one setup file; `lint.mjs` is the lint. |
| `config/tasky-config.example.json` | Template for the Team-mode settings. The real `config/tasky-config.json` is not committed. |
| `assets/icons/` | App icons, favicons, the email mark and the link-preview image. |
| `db/migrations/` | Supabase schema, one numbered SQL file per change, applied in order. |
| `supabase/functions/tasky-email/` | Edge function that sends the team emails. |
| `tests/` | Zero-dependency checks: the bridge (`node --test`) and the database rules (`tests/db/run.sh`). |

## Rules

- **Everything is in English.** UI, code, comments, file names, docs and commit messages. The role is called "team
  lead" in the UI (the stored value is `owner`). People are shown by first name only.
- **Keep it dependency-free.** No frameworks, no build tools, no npm packages. The universe is drawn by hand on a canvas.
- **Security lives in the database.** Permissions and visibility are enforced with RLS and SQL functions, never only by
  hiding things in the UI. Viewers never receive task text, names, files or agent data.
- **Migrations are append-only.** Never change the SQL of an existing migration: a deployed database already ran it.
  Every schema change is a new file with the next number, safe to run on a live project without losing data, and safe
  to run twice. When a migration changes what the app needs, update `tasky_schema()` and `SCHEMA_NEEDED` too.
- **The bridge only trusts this computer.** It answers only to `127.0.0.1`/`localhost` hosts and to the app's own
  origins; never accept the `null` or `file://` origins (any website can send them).
- **No secrets in the repo.** The Supabase secret / service-role key never goes in a file, a commit or a log. Real
  deployment settings live in repository variables, not in files.
- **`web/` is generated.** Never edit or commit it. Change `src/` and run `node scripts/build-web.mjs`.
- **Comments say why** and stay current. No history notes, no references to documents outside the repo.

## Verify before calling anything done

1. `node scripts/lint.mjs` and `node --test`; for anything in `db/`, also `bash tests/db/run.sh` (local PostgreSQL).
2. Open `src/index.html` (Personal mode) and check the change works with no console errors.
3. For Team mode: build with `node scripts/build-web.mjs`, serve `web/` locally and check it as team lead, member and
   viewer.
4. For anything touching permissions or the schema, explain which rules changed and how they were checked, with a test
   in `tests/db/` that fails without the change.
5. Say plainly what was tested for real and what was not.

## Branches and releases

- Work on `dev` and open a pull request into `main`. The maintainer reviews and merges every pull request.
- A pull request that adds migrations lists, in its description, the SQL files to apply in order, followed by
  `NOTIFY pgrst, 'reload schema';`. Merge only after they are applied.
- `deploy` holds only the built `web/`; the "Build and deploy" workflow replaces it. Never put source files in it.
- Releases: bump `version` in `package.json`, then push a tag `vX.Y.Z`. The Release workflow tests and publishes it.
