# Handover

For the next person. Read [STATE_SUMMARY.md](STATE_SUMMARY.md) first, then
`docs/data-model.md`, `docs/conduct.md` and `docs/conduct-migrations.md`.

## Rules (keep them)

- **No trailers in commits.** Check with
  `git log -1 --format=%B | grep -c -i "co-authored"` (expect 0).
- Use git flow. Work on `feature/<name>`, and open a pull request into
  `develop`.
- Never edit a migration that has run anywhere shared. Add a new one.
- Doc style: plain, short sentences. No emojis. No em dashes. Mark a new default
  as `_(assumed)_`. Do not claim a decision that was not made.

## Pending in src/

The initial schema was brought in unchanged. It differs from the conventions in
`commons` on these points:

- The database time zone is not set to `Asia/Kolkata`.
- Ids are `text`, not `uuid`, and table names are plural.
- `updated_at` has no trigger. The application must set it.
- `audit_events` is not append-only. Rows can be changed and deleted.
- `visibility` accepts any text. It needs a `CHECK` once the values are decided.
- `vsus.status`, `visibility` and `owner_id` copy the content item, and nothing
  in the database keeps them in step.
- There is no application role and there are no grants.

It also differs from its own design on a few points. They are listed in
`docs/data-model.md`, "Differences from the design".

## Open decisions

1. Whether this schema shares a database with the Core schema in `commons`.
2. Whether `users` and `audit_events` give way to `app_user` and `audit_event`
   in Core.
3. Text or `uuid` ids. This follows from 1 and 2.
4. The values of `visibility`, for example `public` and `enrolled`.
5. The embedding model. The column is fixed at 1024 dimensions, so a model with
   another size needs a migration and a new index.

## First steps

1. `git status`, then `git pull` on `develop`.
2. Run `src/migrations/tests/run.sh`.
3. Settle decisions 1 and 2 before adding tables.

## Background

- The schema is by Rabeeh. The lock reason was added after it.
- It came as separate up and down files, and was changed to the dbmate format
  used in `commons`. The resulting schema was compared with the original and is
  identical.
- The design document it follows is not in this repository.
