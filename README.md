<p align="center">
  <img src="assets/icons/icon-192.png" width="96" alt="Tasky logo">
</p>

<h1 align="center">Tasky</h1>

<p align="center">
  <b>Your team's work, as a universe.</b><br>
  A visual project tracker where Claude Code agents show up live on the task they are working on.
</p>

<p align="center">
  <a href="https://github.com/FelipeVelasquezQ/tasky-ai/actions/workflows/test.yml"><img src="https://github.com/FelipeVelasquezQ/tasky-ai/actions/workflows/test.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/FelipeVelasquezQ/tasky-ai/releases/latest"><img src="https://img.shields.io/github/v/release/FelipeVelasquezQ/tasky-ai" alt="Latest release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License: MIT"></a>
  <img src="https://img.shields.io/badge/node-%E2%89%A520-339933.svg" alt="Node.js 20+">
  <a href="https://tasky.live"><img src="https://img.shields.io/badge/live-tasky.live-FFD43B.svg" alt="Website: tasky.live"></a>
</p>

<p align="center">
  <a href="https://tasky.live/demo/#demo">Live demo</a> ·
  <a href="https://github.com/FelipeVelasquezQ/tasky-ai/releases/latest">Download</a> ·
  <a href="#-quick-start">Quick start</a> ·
  <a href="#architecture">Architecture</a>
</p>

![Tasky in 37 seconds: a team universe with ships and AI agents, the Orbit and Garden views, a task card, agents joining live, Waiting on you, then the team lead, member and viewer roles and a report](docs/demo.webp)

<sub>Team mode with a made-up team and synthetic data. Viewers see only shapes and progress, never task text.</sub>

> **Try it in one minute.** Open the [live demo](https://tasky.live/demo/#demo): no account, no install, and your data
> stays in your browser. Offline, download `tasky-<version>.html` from the
> [latest release](https://github.com/FelipeVelasquezQ/tasky-ai/releases/latest), open it and click
> **Try the demo project**.

## Why it exists

Task boards show lists, not the shape of a project. Tasky draws every workflow as a galaxy and every task as a planet,
so you see who is on what, what is free and what is done at a glance. Every task has clear steps and a "Done when"
sentence before anyone can take it, so people stay focused and new teammates can jump in fast.

## ✨ Features

- 🪐 **A universe, not a board**: workflows are galaxies, tasks are planets, teammates are ships that fly to their task.
- 🤖 **Live Claude Code agents**: each session lands on the planet it works on, through a bridge on your own computer.
- 📄 **Plans as files**: write the plan in a `.tasky.md` handoff, drop it in, and export it back without losing anything.
- 🧭 **Two views, one dataset**: the Galaxy (one galaxy per workflow, one planet per task) or a List that is quick to scan, with a one-click next step wherever the rules allow one.
- 🔒 **Security in the database**: roles (team lead, member, viewer) enforced by row-level security, not by the UI.
- ⚡ **One HTML file**: no framework, no build step, no install; it runs straight from disk.

## 🚀 Quick start

**Try it without installing anything:** the live demo or the release file, as above. This is Personal mode: your
projects stay in this browser, with no account. Click **Drop handoff** to load a `.tasky.md` file, or **Template for
your agent** to get the format.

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

<details>
<summary>Set up Team mode on your own Supabase project, in 5 steps</summary>

1. **Database.** Create a Supabase project. Run `node scripts/setup-sql.mjs`, open the `tasky-setup.sql` it writes,
   paste it into the SQL Editor and click Run. It is every migration in `db/migrations/`, in order, in one file.
2. **Team.** In the SQL Editor, run `select * from private.bootstrap_team('My team', 'you@example.com');`. It returns
   the invitation code you, the team lead, use to sign up.
3. **Invite-only sign-up.** In Authentication → Hooks, turn on **Before user created** with
   `public.tasky_before_user_created`.
4. **Config.** Copy `config/tasky-config.example.json` to `config/tasky-config.json` and fill in the project URL and
   its public (anon or publishable) key. Never the secret key: the build refuses it.
5. **Publish.** `node scripts/build-web.mjs` writes the site to `web/`. Upload it to any static host and sign up with
   your invitation code.

Optional emails: deploy `supabase/functions/tasky-email` with the secrets `RESEND_API_KEY`, `TASKY_EMAIL_FROM` and
`TASKY_APP_URL`, and schedule it every few minutes (it sends the instant emails and each team lead's daily digest).

Already running Tasky? Apply only the files in `db/migrations/` that your project is missing, in order, then
`NOTIFY pgrst, 'reload schema';`. The app tells the team lead which ones they are.

The **Build and deploy** workflow does steps 4 and 5 in GitHub Actions from the repository variables
`TASKY_SUPABASE_URL`, `TASKY_SUPABASE_ANON_KEY` and `TASKY_APP_URL`, and publishes `web/` to the `deploy` branch. The
site also serves the demo at `demo/`, linked from the sign-in screen. To leave it out, set `"demo": false` in the config,
or the repository variable `TASKY_DEMO` to `false` for the workflow.

</details>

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

The app runs in the browser; the bridge and Supabase are optional and each adds one capability.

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
| `src/index.html` | The whole app in one file: data store, handoff parser, the List view and the canvas galaxy. |
| `src/vendor/supabase.js` | The Supabase client, vendored. The only third-party code. |
| `bridge/` | The local bridge, the Claude Code hooks, the `tasky.mjs` agent commands and the launcher. |
| `db/migrations/` | The schema, one numbered SQL file per change, applied in order. |
| `supabase/functions/tasky-email/` | The edge function that sends the team emails. |
| `scripts/` | `build-web.mjs` (the Team-mode site), `setup-sql.mjs` (the one-file database setup) and `lint.mjs`. |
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
- **Migrations are append-only.** New ones are safe to run on a live project and safe to run twice; the first ones are
  not, so a new project runs the setup file once.
  `tasky_schema()` reports which ones are missing, so the app tells the team lead exactly what to apply.
- **Counters follow the server clock.** Time spent in the app and by agents, duel reaction times and rewards are
  checked by the database, so a modified client cannot inflate them.
- **Tests prove the fix.** Each security or rules fix comes with a test that fails on the previous code.

## Tech stack

Vanilla JavaScript and HTML5 Canvas · Node.js 20+ (standard library only) · Supabase: PostgreSQL with row-level
security, Auth, Storage, Realtime and an edge function · GitHub Actions.

## Project status

Version 1.1.0, running live at [tasky.live](https://tasky.live). Development continues on the `dev` branch through
reviewed pull requests.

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

<p align="center">Built by <a href="https://github.com/FelipeVelasquezQ">FelipeVelasquezQ</a></p>
