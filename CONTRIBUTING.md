# Contributing

Thanks for your interest. Issues and pull requests are welcome.

## Before you start

- For anything larger than a small fix, open an issue first, so we can agree on the approach.
- Keep the project's constraints: no dependencies and no build step; security rules live in the database; everything
  is in English. [`CLAUDE.md`](CLAUDE.md) lists all of them.

## Making a change

1. Branch from `dev` and open the pull request into `main`.
2. Schema changes go in a new file in `db/migrations/` with the next number. Never edit an existing migration. Make it
   safe to run twice, and add a check in `tests/db/` that fails without it.
3. Before pushing, run:
   ```bash
   node scripts/lint.mjs
   node --test
   bash tests/db/run.sh   # if you touched db/
   ```
4. Open `src/index.html` and check your change with the browser console open.
5. In the pull request, say what changed, why, how you checked it, and anything that must be done by hand (for
   example, migrations to apply).

Commit messages explain why, in the imperative ("Cap agent time at the wall clock"), in English.
