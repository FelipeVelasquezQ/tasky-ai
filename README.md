# Tasky

[![CI](https://github.com/FelipeVelasquezQ/tasky-ai/actions/workflows/test.yml/badge.svg)](https://github.com/FelipeVelasquezQ/tasky-ai/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![Node.js 20+](https://img.shields.io/badge/node-%E2%89%A520-339933.svg)

**Your team's work, as a universe.**

Tasky is a visual project tracker. Every workflow is a galaxy, every task is a planet, and every teammate is a ship
that flies to the task they pick up. You open it and see right away who is on what, what is free and what is done.

Every task has clear steps and a "Done when" sentence before anyone can take it, so each person stays focused and new
teammates can jump in fast. Claude Code agents show up live on the planet they are working on.

Live at **[tasky.live](https://tasky.live)**.

![Tasky showing a project as a universe of workflows and tasks](docs/screenshot.jpg)

## Quick start

**Try it without installing anything.** Download `tasky-<version>.html` from the
[latest release](https://github.com/FelipeVelasquezQ/tasky-ai/releases/latest) and open it in your browser. This is
Personal mode: your projects stay in this browser, with no account. Click **Drop handoff** to load a `.tasky.md` file,
or **Template for your agent** to get the format.

**From source.** Clone the repo and open the app:

| System | Command |
|---|---|
| Windows (PowerShell) | `git clone https://github.com/FelipeVelasquezQ/tasky-ai.git; cd tasky-ai; start src\index.html` |
| macOS | `git clone https://github.com/FelipeVelasquezQ/tasky-ai.git && cd tasky-ai && open src/index.html` |
| Linux | `git clone https://github.com/FelipeVelasquezQ/tasky-ai.git && cd tasky-ai && xdg-open src/index.html` |

**With Claude Code agents** (Node.js 20 or newer, any system):

```bash
node bridge/install-hooks.mjs   # once: adds the Tasky hooks to ~/.claude/settings.json (keeps a backup)
node bridge/start.mjs           # starts the bridge and opens Tasky at http://127.0.0.1:4317/
```

Each Claude Code session now appears in the Agents panel and lands on the task it works on. To remove the hooks:
`node bridge/uninstall-hooks.mjs`. The bridge only listens on this computer and only answers the app; see
[Engineering notes](#engineering-notes).

## Team mode

Team mode is the same app backed by your own [Supabase](https://supabase.com) project: accounts, roles (team lead,
member, viewer), shared tasks, files, chat and live presence.

1. Create a Supabase project. In the SQL Editor, run every file in `db/migrations/` in order, then
   `NOTIFY pgrst, 'reload schema';`.
2. Create the team once: `select * from private.bootstrap_team('My team', 'you@example.com');`. It returns the
   invitation code the team lead uses to sign up.
3. In Authentication → Hooks, enable the **Before user created** hook with `public.tasky_before_user_created`, so only
   invited people can sign up.
4. Copy `config/tasky-config.example.json` to `config/tasky-config.json` and fill in the project URL and its public
   (anon or publishable) key. Never the secret key: the build refuses it.
5. `node scripts/build-web.mjs` writes the site to `web/`. Serve it from any static host.
6. Optional emails: deploy `supabase/functions/tasky-email` with the secrets `RESEND_API_KEY`, `TASKY_EMAIL_FROM` and
   `TASKY_APP_URL`, and schedule it every few minutes (it sends the instant emails and each team lead's daily digest).

The **Build and deploy** workflow does steps 4 and 5 in GitHub Actions from the repository variables
`TASKY_SUPABASE_URL`, `TASKY_SUPABASE_ANON_KEY` and `TASKY_APP_URL`, and publishes `web/` to the `deploy` branch.

## Tests

```bash
node scripts/lint.mjs   # syntax of every script (including the app's inline ones), JSON, whitespace, migration names
node --test             # the bridge: what it refuses, what it accepts, and what the hooks never send
bash tests/db/run.sh    # the database rules, on a local PostgreSQL 15+ (uses the usual PG* variables)
```

`tests/db/run.sh` builds a throwaway database, adds a small stub of the Supabase schemas, applies every migration (the
newest one twice, to prove it is safe to re-run) and runs each `tests/db/*.test.sql` as a real signed-in user, so
row-level security is exercised for real. CI runs the lint and the bridge tests on Linux and Windows with Node 20 and
22, and the database tests on PostgreSQL 16.

## Architecture

```mermaid
flowchart LR
  subgraph Computer["Your computer"]
    CC["Claude Code"] -- "hooks: session id, tool kind,<br/>task ids, project-relative paths" --> Bridge["Bridge<br/>127.0.0.1:4317"]
    App["Tasky app<br/>src/index.html"] -- "polls agents,<br/>sends context" --> Bridge
    App --- Local[("Browser storage<br/>Personal mode")]
  end
  subgraph Supabase["Supabase (Team mode)"]
    Auth["Auth"]
    DB[("Postgres<br/>RLS + SQL functions")]
    RT["Realtime"]
    Files["Storage"]
    Mail["Edge function<br/>tasky-email"]
  end
  App -- "HTTPS, public key" --> Auth & DB & Files
  RT -- "changes, presence" --> App
  DB -- "email outbox" --> Mail
```

| Path | What it is |
|---|---|
| `src/index.html` | The whole app in one file: data store, handoff parser, layouts and the canvas universe. |
| `src/vendor/supabase.js` | The Supabase client, vendored. The only third-party code. |
| `bridge/` | The local bridge, the Claude Code hooks, the `tasky.mjs` agent commands and the launcher. |
| `db/migrations/` | The schema, one numbered SQL file per change, applied in order. |
| `supabase/functions/tasky-email/` | The edge function that sends the team emails. |
| `scripts/` | `build-web.mjs` (the Team-mode site) and `lint.mjs`. |
| `tests/` | Bridge tests (`node:test`) and database tests (SQL on a local PostgreSQL). |

## Engineering notes

- **No dependencies, no build step.** The app is one HTML file that runs from disk. The 3D universe is drawn by hand on
  a 2D canvas. Node's standard library is enough for the bridge, the build, the lint and the tests.
- **Security lives in the database.** Every permission is enforced by row-level security and `SECURITY DEFINER`
  functions with an empty `search_path`, never only by hiding buttons. Viewers get a stripped universe with opaque ids:
  no task text, names, files or agent data ever reach them.
- **The bridge trusts only this computer.** It checks the `Host` header (against DNS rebinding), accepts only the app's
  own origins (never `null` or `file://`, which any website can send). The app's state-changing requests carry a custom
  header, which forces a CORS preflight; hook and agent-command requests must arrive with no `Origin` at all, which a
  browser never does. Hooks send ids, tool kinds and project-relative paths, never prompts, commands or file contents.
- **Migrations are append-only and idempotent.** Each one is safe to run on a live project and safe to run twice.
  `tasky_schema()` reports which ones are missing, so the app tells the team lead exactly what to apply.
- **Counters follow the server clock.** Time spent in the app and by agents, duel reaction times and rewards are
  checked by the database, so a modified client cannot inflate them.
- **Tests prove the fix.** Each security or rules fix comes with a test that fails on the previous code.

## How this project was built

Tasky is built with [Claude Code](https://claude.com/claude-code) under my direction. I define the scope and approve
each plan; the agent writes the code and the tests; I review and merge every pull request as the change and quality
gate. Specialized reviewer agents and periodic code audits back that review. The rules the agent follows are in
[`CLAUDE.md`](CLAUDE.md).

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md). To report a vulnerability, follow [SECURITY.md](SECURITY.md) instead of
opening a public issue.

## License

[MIT](LICENSE) © 2026 FelipeVelasquezQ. Third-party components and their licenses are listed in
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
