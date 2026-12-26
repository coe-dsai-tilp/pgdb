# Conduct

Rules that apply to this repository and to how we work on it. They follow the
conduct documents in [commons](https://github.com/coe-dsai-tilp/commons).

## Universal rules

1. **Time zone is always IST.** All databases use `Asia/Kolkata` (+05:30), as
   decided in `commons`. Use `timestamptz`. Never store naive local times. The
   first migration sets the time zone of the database.

## Working rules

- Commits carry no trailers (no `Co-Authored-By` or similar).
- Use git flow. Feature branches are `feature/<name>`, started from `develop`.
- A feature reaches `develop` through a pull request, reviewed and merged by a
  second maintainer. The first set-up on 2026-12-21 (the schema, its move onto
  Core, and these documents) was merged directly, as an exception.
- `master` changes only at a release _(assumed)_. A release sets `VERSION` and adds its
  changes to `CHANGELOG.md`.
