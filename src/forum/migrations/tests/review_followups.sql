-- Who files a report does not decide on it, a note is for the team only, and who is invited
-- is told. Run with ON_ERROR_STOP.
\set ON_ERROR_STOP on
\o /dev/null
BEGIN;
\ir people.psql

-- Someone with the rights of a learner and nothing else, and people for one permission each.
INSERT INTO person SELECT 'only_' || replace(p, '.', '_'), pg_temp.id(119 + n::int), ARRAY[p], 'run', pg_temp.id(11)
  FROM unnest(ARRAY['note.create', 'note.read', 'run.write', 'post.moderate', 'report.handle', 'grievance.handle', 'infraction.record',
                    'post.read', 'post.create', 'content.read']) WITH ORDINALITY v (p, n);

-- Who was told of the invitation to 205. It runs as the owner, who may read the outbox.
CREATE FUNCTION pg_temp.told() RETURNS text LANGUAGE sql SECURITY DEFINER AS $$
  SELECT coalesce(string_agg(p.name, ' ' ORDER BY p.name), '-') FROM outbox o JOIN person p ON p.id = o.user_id
   WHERE o.kind = 'thread.invited' AND o.ref = (SELECT ref FROM thread WHERE id = pg_temp.id(205)) $$;

SET LOCAL ROLE forum_app;

-- 1. The moderator reports a post of Ann, and Bob another one. A moderator of the Course
--    decides on the first, and only the moderators on both.
SELECT pg_temp.is_same('make ' || n, r, 'ok') FROM (VALUES
  (1, pg_temp.thread(201, 'bob', 'discussion')), (2, pg_temp.reply(301, 'ann', 201)),
  (3, pg_temp.thread(202, 'mod', 'post_report', 11, jsonb_build_object('reason', 'abuse', 'reply', pg_temp.id(301)))),
  (4, pg_temp.thread(203, 'bob', 'post_report', 11, jsonb_build_object('reason', 'abuse', 'reply', pg_temp.id(301)))),
  (5, pg_temp.thread(204, 'author', 'content_report', 11)),
  (6, pg_temp.reply(302, 'mod_course', 202, true)),
  (7, pg_temp.thread(205, 'bob', 'grievance', 11))
) v (n, r);
SELECT pg_temp.is_same('see ' || n, pg_temp.who_can(format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(n))), want),
       pg_temp.is_same('take ' || n, pg_temp.who_can(format('UPDATE thread SET status = ''in_progress'' WHERE id = %L', pg_temp.id(n))), handlers) FROM (VALUES
  (202, 'mod mod_course only_report_handle', 'mod_course only_report_handle'),
  (203, 'bob mod mod_course only_report_handle', 'mod mod_course only_report_handle'),
  (204, 'author only_run_write', 'author only_run_write')
) v (n, want, handlers);
SELECT pg_temp.is_same('own report ' || n, r, want) FROM (VALUES
  (1, pg_temp.set_status('mod', 202, 'resolved', 'Mine'), 'forbidden'),
  (2, pg_temp.set_status('mod', 202, 'dismissed', 'Mine'), 'forbidden'),
  (3, pg_temp.try('mod', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(105), pg_temp.id(202))), 'forbidden'),
  (4, pg_temp.try('mod', format('UPDATE thread SET participants = %L WHERE id = %L', ARRAY[pg_temp.id(102)], pg_temp.id(202))), 'forbidden'),
  (5, pg_temp.try('mod', format('SELECT 1 FROM reply WHERE id = %L', pg_temp.id(302))), 'nothing'),
  (6, pg_temp.try('mod', format('SELECT 1 FROM reported_post WHERE report_id = %L', pg_temp.id(202))), 'nothing'),
  (7, pg_temp.try('mod_course', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(104), pg_temp.id(202))), 'thread_assignee_not_author'),
  (8, pg_temp.try('officer', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(102), pg_temp.id(205))), 'thread_assignee_not_author'),
  (9, pg_temp.try('author', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(107), pg_temp.id(204))), 'ok'),
  (10, pg_temp.reply(303, 'mod', 202), 'ok')
) v (n, r, want);
CREATE FUNCTION pg_temp.infraction(who text, report int) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.try(who, format('INSERT INTO infraction (user_id, report_id, reason, body, recorded_by) VALUES (%L, %L, ''abuse'', ''b'', %L)',
    pg_temp.id(101), pg_temp.id(report), (SELECT id FROM person WHERE name = who))) $$;
SELECT pg_temp.is_same('infraction ' || n, r, want) FROM (VALUES
  (1, pg_temp.infraction('mod', 202), 'forbidden'), (2, pg_temp.infraction('mod_course', 202), 'ok'), (3, pg_temp.infraction('mod', 203), 'ok'),
  (4, pg_temp.set_status('mod', 202, 'withdrawn'), 'ok')
) v (n, r, want);

-- 2. A note in Run 11 for everyone here, and one without a Run.
SELECT pg_temp.is_same('note ' || n, r, 'ok') FROM (VALUES
  (1, pg_temp.thread(210, 'author', 'staff_note', 11, jsonb_build_object('audience', (SELECT array_agg(id) FROM person WHERE name <> 'author')::text))),
  (2, pg_temp.thread(211, 'admin', 'staff_note', NULL, jsonb_build_object('audience', (SELECT array_agg(id) FROM person WHERE name <> 'admin')::text))),
  (3, pg_temp.reply(310, 'mod', 210)),
  (4, pg_temp.reply(311, 'author', 210))
) v (n, r);
SELECT pg_temp.is_same('read note ' || n, pg_temp.who_can(format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(n))), want),
       pg_temp.is_same('replies of note ' || n, pg_temp.who_can(format('SELECT 1 FROM reply WHERE thread_id = %L', pg_temp.id(n))), CASE n WHEN 210 THEN want ELSE '' END),
       pg_temp.is_same('answer note ' || n, (SELECT string_agg(p.name, ' ' ORDER BY p.name) FROM person p
         WHERE pg_temp.reply(n * 1000 + right(p.id::text, 3)::int, p.name, n) = 'ok'), want) FROM (VALUES
  (210, 'admin author mod mod_course officer officer_all only_grievance_handle only_infraction_record only_note_create only_note_read '
        'only_post_moderate only_report_handle only_run_write'),
  (211, 'admin author mod mod_course mod_other officer officer_33 officer_all only_grievance_handle only_infraction_record only_note_create '
        'only_note_read only_post_moderate only_report_handle only_run_write')
) v (n, want);

-- The moderator and the author leave: first for another Run, then altogether.
CREATE FUNCTION pg_temp.after_leaving(what text) RETURNS void LANGUAGE sql AS $$
  SELECT pg_temp.is_same(what || ', ' || n, r, want) FROM (VALUES
    (1, pg_temp.try('mod', format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(210))), 'nothing'),
    (2, pg_temp.try('mod', format('SELECT 1 FROM reply WHERE id = %L', pg_temp.id(310))), 'nothing'),
    (3, pg_temp.try('mod', format('UPDATE reply SET body = ''x'' WHERE id = %L', pg_temp.id(310))), 'nothing'),
    (4, pg_temp.reply(320, 'mod', 210), 'policy'),
    (5, pg_temp.try('author', format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(210))), 'nothing'),
    (6, pg_temp.try('author', format('SELECT 1 FROM thread_event WHERE thread_id = %L', pg_temp.id(210))), 'nothing'),
    (7, pg_temp.set_status('author', 210, 'closed'), 'nothing'),
    (8, pg_temp.reply(321, 'author', 210), 'policy')
  ) v (n, r, want) $$;
RESET ROLE;
CREATE TEMP TABLE kept AS SELECT * FROM person WHERE name IN ('mod', 'author');
UPDATE person SET scope_id = pg_temp.id(12) WHERE name IN ('mod', 'author');
SET LOCAL ROLE forum_app;
SELECT pg_temp.after_leaving('in another Run');
SELECT pg_temp.is_same('the note without a Run', pg_temp.try('mod', format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(211))), 'ok');
RESET ROLE;
UPDATE person SET perms = '{post.read,post.create,content.read}', scope_id = pg_temp.id(11) WHERE name IN ('mod', 'author');
SET LOCAL ROLE forum_app;
SELECT pg_temp.after_leaving('as a learner');
SELECT pg_temp.is_same('the note without a Run, as a learner', pg_temp.try('mod', format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(211))), 'nothing');
RESET ROLE;
UPDATE person p SET perms = k.perms, scope_id = k.scope_id FROM kept k WHERE k.name = p.name;
SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('back in the team', pg_temp.set_status('author', 210, 'closed'), 'ok');

-- 3. Who is invited is told, once. Not again when someone else is, and not who left the
--    list, who invites themselves, or who was erased.
SELECT pg_temp.be('nobody');
SELECT forum_erase_user(pg_temp.id(103));
CREATE FUNCTION pg_temp.invite(who text, VARIADIC people int[]) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.try(who, format('UPDATE thread SET participants = %L WHERE id = %L', ARRAY(SELECT pg_temp.id(n) FROM unnest(people) n), pg_temp.id(205))) $$;
SELECT pg_temp.is_same('invite 1', pg_temp.invite('officer', 101, 103, 108), 'ok');
SELECT pg_temp.is_same('told 1', pg_temp.told(), 'ann');
SELECT pg_temp.is_same('invite 2', pg_temp.invite('officer', 107, 101), 'ok');
SELECT pg_temp.is_same('told 2', pg_temp.told(), 'ann author');
SELECT pg_temp.is_same('invite 3', pg_temp.invite('officer', 101), 'ok');
SELECT pg_temp.is_same('told 3', pg_temp.told(), 'ann author');

ROLLBACK;
