# Forum data model

The forum's database, its rules, and what the service has to know to use it. The SQL is
in [src/forum/migrations/](../../src/forum/migrations/), the dump in
[src/forum/schema.sql](../../src/forum/schema.sql).

It is written again from the draft in
[commons](https://github.com/coe-dsai-tilp/commons/tree/develop/docs/forum), which
explains the five thread types and their scenarios. What differs is listed
[below](#what-changed-from-the-draft). Items marked _(assumed)_ need confirmation.

## Tables

| Table | Holds |
|-------|-------|
| `thread_type` | The five types, with their statuses, edit window, deadlines and retention |
| `thread` | The first post of every type, its status, assignee, deadlines and resolution |
| `reply` | Answers. An `internal` one is for handlers only |
| `attachment` | Files of a thread or a reply. The file itself is somewhere else |
| `reported_post` | What a reported post said at the time of the report |
| `infraction` | A warning on record. Its User may appeal with a grievance |
| `thread_event` | History, written by triggers and never changed. Also of hidden and removed replies |
| `outbox` | Messages the worker still has to send |
| `forum_user` | Display names from Core. Never a legal name |
| `idempotency_key` | Answers to requests that make something, as in Core |

Ids of Users, Runs, Courses and Orgs belong to Core and have no foreign key.

## Who may do what

A permission counts at its scope and below, so one on a Course covers its Runs. A
**handler** works on a thread.

| Type | Creates with | Handler | Also reads it | Replies, while it is open |
|------|--------------|---------|---------------|---------------------------|
| `discussion` | `post.create` | `post.moderate` | `post.read`. Hidden and removed: only its author and handlers | `post.create` or `post.moderate` |
| `post_report` | `post.read` | `report.handle`, but never who filed it or the writer of the post | Its author, invited people | All who see it |
| `content_report` | `content.read` | `run.write` | Its author, invited people | All who see it |
| `grievance` | Anyone signed in, also when suspended | `grievance.handle`, but never who filed it, the User it is about, or who recorded the infraction | Its author, invited people | All who see it |
| `staff_note` | `note.create` | Its author, while in the team | The people its author picked, while in the team. `note.read`, for oversight. Never the User it is about | Its author and the people picked, while in the team |

- Statuses: a discussion is `open`, `locked`, `hidden` or `removed`. A note is `open` or
  `closed`. The others go from `open` to `in_progress` to `resolved` or `dismissed`, which
  need a `resolution`, and may be opened again. Only their author sets `withdrawn`.
- A hidden or locked discussion can be removed directly _(assumed; the draft of the API
  opens it first)_.
- Editing: a discussion and its replies while it is open. A note and its replies for 5
  minutes, by the clock of the database (`thread_type.edit_minutes`). Reports and
  grievances never. The writer needs the permission to post there still, so who is
  suspended or has left changes nothing.
- Files: added by the writer of a thread or a visible reply, while the thread is open, and
  with the same permission.
- **In the team** of a note is who holds one of these where the note belongs: `note.create`,
  `note.read`, `run.write`, `post.moderate`, `report.handle`, `grievance.handle` or
  `infraction.record`. For a note without a Run one of them anywhere is enough, because the
  forum cannot tell whose Run belongs to it _(assumed)_. Who leaves reads and writes nothing
  there any more, also in a note they wrote. That note stays open, because only its author
  closes it.
- A suspended User has no permissions, and that is all the database knows of it. It lets
  them go on with a grievance, but also withdraw or answer a report they filed. The service
  refuses that, and lets them go on with their grievances only.
- Whom a report or grievance is about, or who recorded the infraction, cannot be invited to
  it or assigned. Who filed a report on a post, or a grievance, cannot be assigned. Whom a note is about cannot be picked as a reader.
- An infraction needs `infraction.record`. From a report it can only be about the writer of
  that post, and is not recorded by who filed the report. It has one appeal at a time. Whoever handles the appeal may overturn it while
  the appeal is open.
- Only handlers read the history and `reported_post`.

## For the service

**Connect** as a login that is a member of `forum_app`, and set the caller first in every
transaction. Without it nothing is seen and nothing is written:

```sql
SELECT set_config('forum.user_id', '<user id>', true),
       set_config('forum.grants', '[{"permission": "post.read", "scope_type": "run", "scope_id": "<id>"}]', true);
```

`GET /users/me/permissions` of Core gives `{"permission", "scope": {"type", "id"}}`, so the
service turns each into the form above. The names to ask for: `post.read`, `post.create`,
`post.moderate`, `report.handle`, `run.write`, `content.read`, `grievance.handle`,
`infraction.record`, `note.create`, `note.read`.

**Idempotency keys** work as in Core. The service deletes the key of a request that failed,
and one that is expired, so that it can be used again. It can delete only the caller's own.

**Columns.** The application can write only those a caller may choose. The reference,
deadlines, times, `excluded_id` and history are set by the database. Send no value for them.

**Refusals.**

| SQLSTATE | Message | Meaning |
|----------|---------|---------|
| `23514` | `target-not-found` | The reported post, the infraction or the report is not there, or the caller cannot see it |
| `23514` | `invalid-transition` | This status cannot follow the present one |
| `23514` | `not-editable` | The text can no longer be changed |
| `23514` | `thread-closed` | The thread was closed at the same moment |
| `23514` | `run-required` | This type needs a Run |
| `23514` | `user-erased` | The User was erased |
| `23514` | the name of a constraint | A value is missing or wrong, for example `thread_resolution`. Check these before writing |
| `23514` | `thread_excluded` | This person cannot be invited or assigned, see above. Tell the handler |
| `23514` | `thread_assignee_not_author` | Who filed it cannot be assigned |
| `23514` | `thread_audience_subject` | The note is about one of the readers picked |
| `23505` | `thread_one_appeal_idx` | The infraction has an appeal |
| `42501` | `forbidden` | The caller sees it, but may not do this |
| `42501` | another message | A policy refused a new row, for example a reply or a file in a closed thread |

An update that changes no row means that the caller does not see it, or may not change it.

**Lists.** The policy looks at every row the query leaves, so narrow it by the caller first.
Newest 20 threads, 60,000 threads in 300 Runs, on one laptop:

| Query | Time |
|-------|------|
| In one Run | 2 ms |
| Words in one Run | 15 ms |
| My threads | under 1 ms |
| All I may see, not narrowed | 3,700 ms |
| The same, with `run_id = ANY (<my Runs>) OR author_id = <me> OR <me> = ANY (participants) OR <me> = ANY (audience)` | about 100 ms |

There is no index on `search`, because PostgreSQL does not use one there under row-level
security (tried).

**Erasure.** `POST /internal/erasures` calls `forum_erase_user(id)` with no User set. With
one it is refused.

## For the worker

It connects as a member of `forum_worker` and sets no caller.

1. `SELECT * FROM forum_outbox_take(50)` gives messages that are due. Two workers never get
   the same one at the same time. After a minute a message comes back, also when the first
   worker is still busy with it.
2. A message with a `user_id` is one Notice: send `ref`, and the `id` of the row as the
   `Idempotency-Key`. One with `payload.permission` is for everyone who holds it at
   `run_id`, `course_id` and `org_id`, except `excluded_id`: add a row for each, and end
   this one, in one transaction. Core lists them with
   `forum_permission_holders()`. The API has no call for it yet.
   `attachment.purge` has the `storage_key` of a file to delete.
3. `SELECT forum_outbox_done(id)`, or `forum_outbox_done(id, 'what went wrong')`. A third
   value `true` says that trying again is of no use, for example because the User was erased.
   If it returns `false`, another worker ended the message first: roll back. Otherwise
   everyone in step 2 gets the same Notice twice.

A message that failed, or that a worker lost, comes back after 1, 2, 4, ... minutes, at most
6 hours. After the tenth time it gets `failed_at` and stays for someone to look at.

Hourly: `SELECT forum_cleanup();`. It deletes closed threads past the retention of their
type, sent messages after 30 days, and old idempotency keys. No type has a retention yet, so
no thread is deleted.

Who is invited to a report or grievance gets a message of the kind `thread.invited`.

## What changed from the draft

Asked for in the review of the plan (api pull request 7):

- The author of a note picks who can read it. The draft had three fixed groups.
- 5 minutes to edit a note or a reply to it.
- A report on a post has a `reason`, and keeps a copy of the post.
- `infraction`, with an appeal that whoever recorded it cannot see or handle.
- History for hidden and removed replies.
- Retries for the outbox. It also has one row per person now.

Wrong in the draft (each was tried there):

- A learner could show their own reply again after a moderator hid it.
- The author of a grievance could change `acknowledged_at` and other times.
- An officer could set someone's grievance to `withdrawn`.
- After 999,999 threads the references were cut off, and then repeated.
- Clean-up failed when a deleted discussion had been reported.

Also new: the permission is `note.create`, as in the design, not `note.write`. The writer of
a reported post cannot handle the report (scenario F2). A reply no longer changes
`updated_at` of its thread. Erasure frees the threads the User worked on and drops their
waiting messages. Rights are given table by table and column by column.

## Not decided

What is built for each is easy to change now, and harder once there is data.

1. The deadlines of a grievance: 24 hours and 15 days, as in the draft _(assumed; legal)_.
2. How long each type is kept. Nothing is deleted.
3. Where files are stored. `storage_key` is only text here. Types and sizes are not checked.
4. Whether reading a grievance, or a note for oversight, is logged. It is not.
5. Whether the readers of a note are people or roles. People, at most 50 _(assumed)_. Someone
   who joins a team later does not see its earlier notes. Someone who left is still told
   that there is a new reply, because the database does not know what others hold.
6. Whether a wrong infraction can be taken back without an appeal. It cannot _(assumed)_.
7. Whether erasure also removes text and files. It does not _(assumed)_.
8. `POST /internal/notes`, for a rejected Run. Not built.

The permissions and the role `grievance_officer` are in `rbac`, so its migrations have to be
on Core's database.

## Checking a change

```sh
src/forum/migrations/tests/run.sh
```

It needs `initdb`, `pg_ctl`, `psql`, `pg_dump`, `pgbench` and `dbmate` on `PATH`. To refresh the dump in
the same run, set `SCHEMA_FILE=$PWD/src/forum/schema.sql`.

| File in `tests/` | Checks |
|------------------|--------|
| `access.sql` | Twelve people, one for each role and scope: who sees, creates, answers and handles each thread. The complete list of rights |
| `rules.sql` | Deadlines, allowed changes, the edit window, copies, history, and who is told what |
| `worker.sql` | Retries, clean-up and erasure |
| `replies.pgbench` | Many replies to one thread at the same moment |
