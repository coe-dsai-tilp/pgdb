# Changelog

All notable changes to this repository. The format is
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the versions follow
[Semantic Versioning](https://semver.org/). The newest version is first.

## [1.1.0] - 2026-12-27

The API can read other Users and serve the forum while the row-level policies of
`rbac` are on. One new migration in Core, and nothing changes in search.

**Run the migrations before an API that has its pull request 6.** Without them, these
calls of that API fail. A database made with 1.0.0 only needs `up`.

### Added

- Functions for the API, in `20261226233000`: `read_user()`, `lookup_users()` and
  `find_user_by_email()` for reading other Users, `forum_display_names()` and
  `notify_forum()` for the calls of the forum, and `notify_consent_change()` for a
  changed privacy notice. They follow the rules the API already had.

## [1.0.0] - 2026-12-26

The databases of Core and of content search, each in a folder of its own.

**A database made with v0.1.0 cannot be upgraded.** Make it again: Core's from
`src/core/migrations`, and the search one from `src/search/migrations`. A database
that has the API's five temporary migrations must be made again too.

### Added

- Core's database, in `src/core/`. The first ten migrations came from `commons`,
  and changes to Core's schema are now made here.
- For the API: the last sign-in, display name and guardian's email of a User, three
  paging settings, the Job kinds `guardian.notify` and `notice.fanout`, forum
  Notices, and six more audit actions.
- `access_check()`, the permission check, from the `rbac` repository, and the role
  `commons_worker`.
- Functions for the API to call once the row-level policies of `rbac` are on: sign-in,
  enrolling and withdrawing, adding and removing a learner, completing a course, the
  roles of the creator of a Run, and Notices.
- Search roles of its own, `search_app` and `search_worker`, and `search_run`, a copy
  of each Run's access settings.
- Checks for Core, and more checks of who finds what in search.
- `docs/architecture.md`, on how the services are kept apart, and a docs folder per
  service.
- `VERSION` and this file.

### Changed

- Search has its own database. It reads no table of Core, and its migrations were
  written again.
- One folder per service: `src/migrations/` is now `src/search/migrations/`, and
  `docs/data-model.md` is `docs/search/data-model.md`.
- Search shows nothing at all when Core is down, not even public content.

### Security

- The application could run code as the owner of Core's database, through
  `audit_event_ensure_partitions()`, and delete the audit log. It no longer can.

## [0.1.0] - 2026-12-21

First version. The tables and functions of content search, as a layer on Core's
database: the index of each Run revision, the text units, the chunks with their
vectors and keywords, and who may find what.

[1.1.0]: https://github.com/coe-dsai-tilp/pgdb/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/coe-dsai-tilp/pgdb/compare/v0.1.0...v1.0.0
[0.1.0]: https://github.com/coe-dsai-tilp/pgdb/releases/tag/v0.1.0
