# Security policy

## Reporting a vulnerability

Please do not open a public issue. Report it privately through GitHub:
**Security → Report a vulnerability** on this repository
(https://github.com/FelipeVelasquezQ/tasky-ai/security/advisories/new).

Include what an attacker can do, the steps to reproduce it and the version or commit. You will get an answer within a
week. Fixes are released as a new version, and the advisory is published once users have had time to update.

## Scope

- The app (`src/index.html`) and the database rules in `db/migrations/`: anything that lets someone read or change data
  their role should not reach (for example, a viewer receiving task text).
- The local bridge (`bridge/`): anything that lets a website or another program read sessions or trigger actions.
- The email function (`supabase/functions/tasky-email/`).

Only the latest release is supported.
