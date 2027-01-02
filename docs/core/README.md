# Core

The database of Core: Users, Orgs, roles and grants, Courses, Runs, uploads,
Jobs, enrolments, certificates, audit events and platform settings.

The migrations came from [commons](https://github.com/coe-dsai-tilp/commons)
(`src/migrations`, at `71a7eb0`) on 2026-12-23. Migrations have one source of
truth, and it is this repository _(decided 2026-12-23)_. `commons` still has
its copy, so change Core's schema only here.

What the tables mean stays in `commons`:

| To learn | Read in commons |
|----------|-----------------|
| The tables and their rules | [docs/data-model.md](https://github.com/coe-dsai-tilp/commons/blob/develop/docs/data-model.md) |
| Retention, cleanup and the first platform admin | [docs/conduct-migrations.md](https://github.com/coe-dsai-tilp/commons/blob/develop/docs/conduct-migrations.md) |
| The API, the Job kinds and the audit actions | [docs/api.md](https://github.com/coe-dsai-tilp/commons/blob/develop/docs/api.md) |

A `docs/...` path in a comment of Core's SQL is a path in `commons`.

## The files

In [src/core/](../../src/core/):

| File | Content |
|------|---------|
| `migrations/20261211*` | The ten files from `commons` |
| `migrations/20261223120000_app_user_last_auth_time` | The last sign-in of a User, for the `user.login` event (API audit, M16) |
| `migrations/20261223120100_job_kind_guardian_notify` | The Job kinds `guardian.notify` (M18) and `notice.fanout` |
| `migrations/20261223120200_seed_paging_settings` | Three paging limits as platform settings (M22) |
| `migrations/20261223150000_app_user_display_name` | The name shown to others. It has a default, so that writers that do not know the column keep working _(assumed)_ |
| `migrations/20261223150100_app_user_guardian_email` | Where to tell the guardian of a minor |
| `migrations/20261223150200_notice_forum` | Notices of kind `forum`, with `ref` and `idempotency_key` |
| `migrations/20261223150300_audit_actions` | Six more audit actions |
| `migrations/20261223190000_access_check` | The permission check, `access_check()`, with its helpers, and the role `commons_worker`. From `rbac` |
| `migrations/20261223200000_audit_partitions_search_path` | Closes a way for the application to run code as the owner, through `audit_event_ensure_partitions()`. At most 24 months at a time |
| `migrations/20261225170000_resolve_user_at_sign_in` | Finds the User of a sign-in, and makes them the first time, with their first role. For the API, once the row-level policies of `rbac` are on |
| `migrations/20261225180000_enrolment_functions` | Enrolling, withdrawing, and staff adding or removing a learner. The Enrolment, the learner grant and the audit events are written together |
| `migrations/20261225180100_run_creator_roles` | Gives the creator of a new Run `author` and `course_moderator` on it, once |
| `migrations/20261225180200_notice_functions` | Marks a Notice as read, and writes the Notices for one account or for the authors of a Run |
| `migrations/20261225220000_notify_run_learners` | Writes the Notice for the learners of a Run that is suspended or back |
| `migrations/20261226140000_complete_self` | A learner completes their own Enrolment. Writes the audit event with it |
| `migrations/20261226233000_user_reads_and_service_calls` | Reading, looking up and finding other Users by the rules of `docs/api.md`, the Notice of a changed privacy notice, and the two calls of the forum |
| `migrations/20261227010000_move_due_runs` | Moves the Runs whose dates have come to their next status, for the worker. Writes the audit events, and the Job for the repository of a Run that closed |
| `migrations/20261227120000_owner_rights` | Lets the cleanup and the revision check see every row while the policies of `rbac` are on, and closes the audit partitions to the application, which reads `audit_event` |
| `migrations/20261227130000_lapsed_enrolments` | Ends the Enrolment of a learner whose end date has passed, for the worker. From that date the seat is free, and the learner can be added or enrol again. Who completed the Run stays completed |
| `migrations/20261227140000_refresh_is_minor` | Refreshes `is_minor` of the Users who have turned 18, for the worker |
| `migrations/20261228150000_forum_permission_holders` | Who handles a report or grievance at a place, so that the forum can tell them. The third call of the forum |
| `migrations/20261230180000_forum_staff_permission_holders` | The forum can ask who holds any of the seven staff permissions, for the warnings on staff notes |
| `migrations/20261230190000_job_queue` | The worker takes queued Jobs, says that it is still at them, and ends them. A Job that failed for a passing reason, or whose worker went silent, is tried at most three times |
| `migrations/20261231180000_publish_revision` | The worker reads what a build of a course works on, and publishes the result as a new revision. A Job that fails for good leaves the audit event `job.fail` and a Notice |
| `migrations/20270102150000_rejection_note_job` | The Job `run.rejection_note`: the forum tells the authors of a rejected Run why. It is tried up to 50 times |
| `bootstrap/platform_admin.sql` | Makes the first platform admin, after the migrations. Safe to run again |
| `schema.sql` | Dump of the whole database |

**Do not edit the ten files, not even a comment.** The API's migration tool stores
a checksum of each file it applies, and stops if the file has changed.

## Where Core differs from the other services

- Its roles are `commons_app` and `commons_worker`, not `core_app` and `core_worker`.
  The `rbac` repository and the infrastructure code use both names, and the `api`
  repository uses `commons_app`. `commons_worker` is for the background jobs.
  It can call the permission functions, `move_due_runs()`, `end_lapsed_enrolments()`,
  `cleanup_expired()`, `refresh_is_minor()`, the functions of the Job queue and the two
  for building a course, and has no rights on tables yet.
- Only `app_user`, `course` and `run` have `meta`. Adding it is pending in the `commons` handover.
- Its checks need no pgvector.
- The database needs UTF-8 and a locale other than `C`. In `C`, a display name in
  Hindi has no letters, and is refused.

## The Job queue

The API writes a `job` row, and a worker takes it with these functions:

| Function | What it does |
|----------|--------------|
| `take_job(kinds)` | Takes the oldest Job that is due, of the kinds this worker can do. Two workers never get the same one. A Job with `not_before` in its `params`, such as an erasure, waits until then |
| `keep_job(job, attempt)` | Says that the worker is still at it, at least every few minutes. `false` means that it must stop |
| `finish_job(job, attempt, result, warnings)` | The work is done. Call it in the transaction that saves the work, so that both or neither are there |
| `fail_job(job, attempt, problem, again)` | The try failed. With `again`, the Job is due once more 1 minute later, and the second time 2 |
| `requeue_lost_jobs(problem, silent)` | Gives up on workers that have been silent, by default for 5 minutes |

Call `take_job()` and `keep_job()` in a transaction of their own. `attempt` is the number
that `take_job()` returned. A worker that was given up cannot end
a Job that another one has taken since. After the third try a Job is `failed`. Only
`run.rejection_note` has more tries, see below. `job_tries(kind)` has the numbers.

`docs/api.md` in `commons` sends the Jobs through SQS as well. This does not need it: a
worker asks the database, which has the truth about each Job. A queue in front can be
added later without changing these functions _(assumed)_.

When the status of a Job becomes `failed`, a trigger writes the audit event `job.fail` and
a Notice of kind `incident`. The Notice goes to the starter of a build, who can upload
again. For the other kinds, or if the starter may no longer do that, it goes to the admins of the
Org, or to the platform admins if there is no Org or it has no active admin. If there are
none either, only the audit event is left. What the starter reads is the `detail` of the
problem, or else its `title`: write it for them. The audit event holds the problem, cut
to its text if it is over 10,000 characters. It has no trace, which stays in the log of the
worker. An audit event cannot be changed, so put no personal data into the problem.

## The note about a rejected Run

`queue_rejection_note(run, reason)` queues the Job `run.rejection_note`, in the transaction
that rejects the Run. The worker sends it to the forum, which makes a `staff_note` from
`created_by` to the `audience`.

- `params` has `run_short`, `run_name`, `reason` and `audience`. They are fixed when the Run
  is rejected, so a later rejection, or a new author, does not change them. The worker must
  send the same bytes at every try, with the id of the Job as `Idempotency-Key`. Then the forum
  makes one thread, also if its answer was lost.
- The audience has the active authors, without the User who rejected. One Job has at most
  50, as a note of the forum does, so 60 authors get two notes. With no author there is no Job.
- The Job is tried up to 50 times, for about 20 hours: a minute after the first try, 2 after
  the second, and so on. The forum forgets a key after 24 hours, and could then make the note
  twice _(assumed: better none than two, as the Notice has the reason)_. When it fails for
  good, the admins get the Notice above.
- Before an operator queues a failed one again, they check that the forum does not have the note.
- The reason can be about a person. It is in the Job, which goes 30 days after its end, and never
  in the event `job.fail`.

## Building a course

For a Job of kind `revision.build`:

1. `build_input(job, attempt)` returns the Run, its revisions so far, the upload, and
   `s3_prefix`, the folder for the files.
2. The worker checks the upload and writes the files. If the public may see any of them,
   it also writes those to `public/` and `s3_prefix`, before the next step.
3. `publish_revision(job, attempt, base, build)` adds the revision, makes it the current
   one and writes the audit event. Then `finish_job()`, in the same transaction, so that
   all of it is there, or nothing.
   `base` is the number of revisions that step 1 returned. `build` is an object with
   `item_ids`, `manifest` and `schedule`. The rest comes from the Job and its upload.

It refuses with one of these messages:

| Message | Meaning |
|---------|---------|
| `revision-moved` | There is a new revision since step 1. Begin again from there |
| `item ids in use` | The build drops items that learners have used. `DETAIL` has their ids |
| `newer-published` | An upload that was sent later is published already. Fail the Job for good. The Notice says it |
| `already-published` | This Job has a revision, and `finish_job()` was not called |
| `needs-read-committed` | The transaction has another isolation level, and could miss what a learner did just now |
| `bad-build` | The build is not whole, or a date cannot be read. `DETAIL` says what. An error of the worker |
| `no-upload` | The Job has no complete upload of this Run. So builds from a commit of the forge are refused for now |
| `job-not-yours` | The Job was given up, or has ended |

- The folder is `runs/<run>/<job>-<attempt>/`, not `runs/<run>/<rev_no>/` as in
  `docs/data-model.md`. The number is only known at the end, and a worker that was given
  up must not write over files that are published _(assumed)_.
- Publishing always queues the Job `run.rebuild_public`, and so does a build that fails
  for good, or goes back to the queue. Who may see the Run can have changed during the build, or the Run was taken
  down. So that Job must look at the Run as it is then, and remove everything else under
  `public/runs/<run>/`: also the copies of older revisions and of tries that were given up.
  It must leave the folder of a build that is still `processing`, which may be about to
  publish. `public_copy_input(job, attempt)` returns both: the Run with its current
  revision, and the folders of the builds that are in work. It answers for
  `run.rebuild_public` and `run.purge`. List the public files before calling it, and call
  it again after the last change, until it returns the same. Otherwise a build that began
  in between loses its files, or a Run that was taken down keeps some.
- The database keeps no list of the files of failed tries under `runs/<run>/`, so the worker has
  to remove them. They are not public.
- The API checks the rights of the author when the build is asked for. If they end during
  the build, it is still published, in the name of that author _(assumed)_.
- If a Run is opened to the public during the build, its public address has no files until
  that Job has run.
- A Run in any status takes a new revision, as with the dates. commons has no rule _(assumed)_.
- `docs/data-model.md` wants `source_repo` and `source_commit` in the revision of a ZIP as
  well. They are missing, as nothing commits an upload to the forge yet.
- An item can have the fields that `api` knows today, and no others. A new one needs a
  migration first.
- The form of the item ids is not checked, because it is a setting. The worker makes them.

## Set up and check

Make a database with the migrations, not from `schema.sql`. The dump has no rights
in it, so in a database made from it anyone can call the permission functions.

```sh
export DATABASE_URL="postgres://USER:PASSWORD@localhost:5432/core_dev?sslmode=disable"
export DBMATE_MIGRATIONS_DIR=src/core/migrations

dbmate --no-dump-schema up
```

To check a change, on a throwaway PostgreSQL:

```sh
src/core/migrations/tests/run.sh
```
