-- What the database does itself: references, deadlines, allowed changes, the edit window,
-- the copy of a reported post, the history and the outbox. Run with ON_ERROR_STOP.
\set ON_ERROR_STOP on
\o /dev/null
BEGIN;
\ir people.psql

SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('make ' || n, r, 'ok') FROM (VALUES
  (1, pg_temp.thread(201, 'bob', 'discussion')), (2, pg_temp.reply(301, 'ann', 201)),
  (3, pg_temp.thread(202, 'bob', 'post_report', 11, jsonb_build_object('reason', 'abuse', 'reply', pg_temp.id(301))))
) v (n, r);

-- What a new thread must have.
SELECT pg_temp.is_same('new ' || n, r, want) FROM (VALUES
  (1, pg_temp.thread(210, 'bob', 'discussion', NULL), 'run-required'),
  (2, pg_temp.thread(210, 'bob', 'post_report', 11, '{"reason": "abuse"}'), 'target-not-found'),
  (3, pg_temp.thread(210, 'cat', 'post_report', 12, jsonb_build_object('reason', 'abuse', 'thread', pg_temp.id(201))), 'target-not-found'),
  (11, pg_temp.thread(210, 'mod_course', 'post_report', 12, jsonb_build_object('reason', 'abuse', 'thread', pg_temp.id(201))), 'target-not-found'),
  (4, pg_temp.thread(210, 'mod_course', 'post_report', 11, jsonb_build_object('reason', 'abuse', 'thread', pg_temp.id(202))), 'target-not-found'),
  (5, pg_temp.thread(210, 'bob', 'post_report', 11, jsonb_build_object('thread', pg_temp.id(201))), 'thread_reason'),
  (6, pg_temp.thread(210, 'bob', 'post_report', 11, jsonb_build_object('reason', 'abuse', 'thread', pg_temp.id(201), 'reply', pg_temp.id(301))), 'thread_target'),
  (7, pg_temp.thread(210, 'bob', 'grievance', 11, '{"reason": "abuse"}'), 'thread_reason'),
  (8, pg_temp.thread(210, 'author', 'staff_note', 11), 'thread_audience'),
  (9, pg_temp.thread(210, 'bob', 'discussion', 11, jsonb_build_object('audience', '{' || pg_temp.id(101) || '}')), 'thread_audience'),
  (10, pg_temp.thread(210, 'bob', 'grievance', 11, '{"subject_type": "user", "subject_ref": "me"}'), 'thread_subject_user'),
  (12, pg_temp.thread(210, 'author', 'staff_note', 11, jsonb_build_object('audience', '{' || pg_temp.id(104) || ',' || pg_temp.id(101) || '}',
        'subject_type', 'user', 'subject_ref', pg_temp.id(101))), 'thread_audience_subject')
) v (n, r, want);
SELECT pg_temp.is_same('columns that are not the caller''s', pg_temp.try('bob', format(
  'INSERT INTO thread (type, author_id, title, body, %s) VALUES (''grievance'', %L, ''t'', ''b'', DEFAULT)', c, pg_temp.id(102))), 'denied')
  FROM unnest(ARRAY['ref', 'status', 'assignee_id', 'participants', 'excluded_id', 'due_at', 'acknowledged_at', 'created_at', 'meta']) c;
SELECT pg_temp.is_same('change ' || c, pg_temp.try('bob', format('UPDATE thread SET %s = DEFAULT', c)), 'denied')
  FROM unnest(ARRAY['ref', 'type', 'run_id', 'org_id', 'author_id', 'audience', 'reason', 'target_reply_id', 'infraction_id', 'excluded_id',
                    'ack_due_at', 'due_at', 'acknowledged_at', 'resolved_by', 'closed_at', 'edited_at', 'last_activity_at', 'created_at', 'meta']) c;
SELECT pg_temp.is_same('change reply ' || c, pg_temp.try('ann', format('UPDATE reply SET %s = DEFAULT', c)), 'denied')
  FROM unnest(ARRAY['thread_id', 'author_id', 'internal', 'edited_at', 'created_at', 'meta']) c;

-- A grievance: deadlines, reference, and its way to the end.
SELECT pg_temp.is_same('grievance', pg_temp.thread(204, 'bob', 'grievance', 11), 'ok');
SELECT pg_temp.is_same('deadlines', (SELECT (ack_due_at - created_at) || ' ' || (due_at - created_at) || ' ' || (ref ~ '^GRV-\d{4}-\d{6}$')
  FROM thread WHERE id = pg_temp.id(204)), '1 day 15 days true');
SELECT pg_temp.is_same('step ' || n, r, want) FROM (VALUES
  (1, pg_temp.set_status('officer', 204, 'resolved'), 'thread_resolution'),
  (2, pg_temp.set_status('officer', 204, 'hidden'), 'invalid-transition'),
  (3, pg_temp.set_status('officer', 204, 'withdrawn'), 'forbidden'),
  (4, pg_temp.set_status('bob', 204, 'in_progress'), 'forbidden'),
  (5, pg_temp.set_status('bob', 204, 'resolved', 'mine'), 'forbidden'),
  (6, pg_temp.set_status('officer', 204, 'in_progress'), 'ok'),
  (7, pg_temp.set_status('officer', 204, 'open'), 'invalid-transition'),
  (8, pg_temp.try('officer', format('UPDATE thread SET resolution = ''x'' WHERE id = %L', pg_temp.id(204))), 'not-editable'),
  (9, pg_temp.try('bob', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(102), pg_temp.id(204))), 'forbidden'),
  (10, pg_temp.try('bob', format('UPDATE thread SET participants = %L WHERE id = %L', ARRAY[pg_temp.id(101)], pg_temp.id(204))), 'forbidden'),
  (11, pg_temp.try('officer', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(108), pg_temp.id(204))), 'ok'),
  (12, pg_temp.try('bob', format('UPDATE thread SET body = ''x'' WHERE id = %L', pg_temp.id(204))), 'not-editable'),
  (13, pg_temp.set_status('officer', 204, 'resolved', 'Reissued'), 'ok'),
  (14, pg_temp.set_status('officer', 204, 'dismissed', 'No'), 'invalid-transition'),
  (15, pg_temp.set_status('bob', 204, 'withdrawn'), 'invalid-transition'),
  (16, pg_temp.reply(310, 'bob', 204), 'policy')
) v (n, r, want);
SELECT pg_temp.be('officer');
SELECT pg_temp.is_same('resolved', (SELECT concat_ws(' ', status, resolved_by = pg_temp.id(108), closed_at IS NOT NULL, acknowledged_at IS NOT NULL)
  FROM thread WHERE id = pg_temp.id(204)), 'resolved t t t');
SELECT pg_temp.is_same('open it again', pg_temp.set_status('officer', 204, 'open'), 'ok');
SELECT pg_temp.is_same('open again', (SELECT concat_ws(' ', status, num_nulls(resolution, resolved_by, resolved_at, closed_at), acknowledged_at IS NOT NULL)
  FROM thread WHERE id = pg_temp.id(204)), 'open 4 t');
SELECT pg_temp.is_same('history', (SELECT string_agg(concat_ws(' ', action, detail->>'to', detail->>'resolution'), ', ' ORDER BY at)
  FROM thread_event WHERE thread_id = pg_temp.id(204)), 'create, status in_progress, assign ' || pg_temp.id(108) || ', status resolved Reissued, status open');

-- Whom a report is about is neither invited to it nor assigned.
SELECT pg_temp.is_same('about them ' || n, r, want) FROM (VALUES
  (1, pg_temp.try('mod', format('UPDATE thread SET participants = %L WHERE id = %L', ARRAY[pg_temp.id(107), pg_temp.id(101)], pg_temp.id(202))), 'thread_excluded'),
  (2, pg_temp.try('mod', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(101), pg_temp.id(202))), 'thread_excluded')
) v (n, r, want);

-- A discussion.
SELECT pg_temp.is_same('step ' || n, r, want) FROM (VALUES
  (1, pg_temp.set_status('bob', 201, 'locked'), 'forbidden'),
  (2, pg_temp.set_status('mod', 201, 'closed'), 'invalid-transition'),
  (3, pg_temp.try('mod', format('UPDATE thread SET body = ''x'' WHERE id = %L', pg_temp.id(201))), 'forbidden'),
  (4, pg_temp.try('bob', format('UPDATE thread SET body = ''Better'' WHERE id = %L', pg_temp.id(201))), 'ok'),
  (5, pg_temp.set_status('mod', 201, 'locked'), 'ok'),
  (6, pg_temp.try('bob', format('UPDATE thread SET body = ''x'' WHERE id = %L', pg_temp.id(201))), 'not-editable'),
  (7, pg_temp.reply(311, 'ann', 201), 'policy'),
  (10, pg_temp.try('mod', format('UPDATE thread SET body = ''x'' WHERE id = %L', pg_temp.id(201))), 'forbidden'),
  (8, pg_temp.set_status('mod', 201, 'open'), 'ok'),
  (9, pg_temp.try('mod', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(104), pg_temp.id(201))), 'thread_worked')
) v (n, r, want);

-- The copy of a reported reply stays when the writer changes it. Nobody shows their own
-- hidden reply again. The history has it.
SELECT pg_temp.is_same('reply ' || n, r, want) FROM (VALUES
  (1, pg_temp.try('ann', format('UPDATE reply SET body = ''Nice'' WHERE id = %L', pg_temp.id(301))), 'ok'),
  (2, pg_temp.try('mod', format('UPDATE reply SET body = ''x'' WHERE id = %L', pg_temp.id(301))), 'forbidden'),
  (3, pg_temp.try('ann', format('UPDATE reply SET status = ''removed'' WHERE id = %L', pg_temp.id(301))), 'forbidden'),
  (4, pg_temp.try('mod', format('UPDATE reply SET status = ''hidden'' WHERE id = %L', pg_temp.id(301))), 'ok'),
  (5, pg_temp.try('ann', format('UPDATE reply SET status = ''visible'' WHERE id = %L', pg_temp.id(301))), 'forbidden'),
  (6, pg_temp.try('ann', format('UPDATE reply SET body = ''x'' WHERE id = %L', pg_temp.id(301))), 'not-editable'),
  (7, pg_temp.try('mod', format('UPDATE reply SET status = ''removed'' WHERE id = %L', pg_temp.id(301))), 'ok'),
  (8, pg_temp.try('mod', format('UPDATE reply SET status = ''visible'' WHERE id = %L', pg_temp.id(301))), 'invalid-transition')
) v (n, r, want);
SELECT pg_temp.be('mod');
SELECT pg_temp.is_same('the copy', (SELECT concat_ws(' ', r.body, '|', p.body, p.author_id = pg_temp.id(101)) FROM reported_post p JOIN thread t ON t.id = p.report_id
  JOIN reply r ON r.id = t.target_reply_id WHERE t.id = pg_temp.id(202)), 'Nice | Body 301 t');
SELECT pg_temp.is_same('history of the reply', (SELECT string_agg((detail->>'from') || '>' || (detail->>'to'), ' ' ORDER BY at)
  FROM thread_event WHERE reply_id = pg_temp.id(301) AND actor_id = pg_temp.id(104)), 'visible>hidden hidden>removed');

-- A note: its author has 5 minutes to edit it, and so has who replied.
SELECT pg_temp.is_same('note', pg_temp.thread(205, 'author', 'staff_note', 11, jsonb_build_object('audience', '{' || pg_temp.id(104) || '}')), 'ok');
SELECT pg_temp.is_same('reply', pg_temp.reply(312, 'mod', 205), 'ok');
SELECT pg_temp.is_same('edit', pg_temp.try('author', format('UPDATE thread SET body = ''x'' WHERE id = %L', pg_temp.id(205))), 'ok');
SELECT pg_temp.is_same('edit of another', pg_temp.try('mod', format('UPDATE thread SET body = ''y'' WHERE id = %L', pg_temp.id(205))), 'nothing');
SELECT pg_temp.is_same('edit a reply', pg_temp.try('mod', format('UPDATE reply SET body = ''x'' WHERE id = %L', pg_temp.id(312))), 'ok');
RESET ROLE;
UPDATE thread SET created_at = now() - interval '4 minutes 50 seconds' WHERE id = pg_temp.id(205);
UPDATE reply SET created_at = now() - interval '5 minutes 1 second' WHERE id = pg_temp.id(312);
SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('edit, just in time', pg_temp.try('author', format('UPDATE thread SET body = ''z'' WHERE id = %L', pg_temp.id(205))), 'ok');
SELECT pg_temp.is_same('edit a reply too late', pg_temp.try('mod', format('UPDATE reply SET body = ''y'' WHERE id = %L', pg_temp.id(312))), 'not-editable');
RESET ROLE;
UPDATE thread SET created_at = now() - interval '5 minutes 1 second' WHERE id = pg_temp.id(205);
SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('edit too late', pg_temp.try('author', format('UPDATE thread SET body = ''y'' WHERE id = %L', pg_temp.id(205))), 'not-editable');

-- An infraction from a report gets the Run of the report. The appeal gets it too.
SELECT pg_temp.is_same('record', pg_temp.try('mod', format('INSERT INTO infraction (id, user_id, report_id, reason, body, recorded_by)
  VALUES (%L, %L, %L, ''abuse'', ''b'', %L)', pg_temp.id(501), pg_temp.id(101), pg_temp.id(202), pg_temp.id(104))), 'ok');
SELECT pg_temp.is_same('appeal', pg_temp.thread(206, 'ann', 'grievance', NULL, jsonb_build_object('infraction', pg_temp.id(501))), 'ok');
SELECT pg_temp.is_same('withdraw', pg_temp.set_status('ann', 206, 'withdrawn'), 'ok');
SELECT pg_temp.is_same('overturn without an open appeal', pg_temp.try('officer', 'UPDATE infraction SET status = ''overturned'''), 'nothing');
SELECT pg_temp.is_same('appeal again', pg_temp.thread(207, 'ann', 'grievance', 13, jsonb_build_object('infraction', pg_temp.id(501))), 'ok');
SELECT pg_temp.is_same('scope', (SELECT concat_ws(' ', run_id = pg_temp.id(11), org_id = pg_temp.id(31), excluded_id = pg_temp.id(104))
  FROM thread WHERE id = pg_temp.id(207)), 't t t');
SELECT pg_temp.is_same('overturn', pg_temp.try('officer', 'UPDATE infraction SET status = ''overturned'''), 'ok');
SELECT pg_temp.is_same('back', pg_temp.try('officer', 'UPDATE infraction SET status = ''active'''), 'invalid-transition');
SELECT pg_temp.is_same('who overturned', (SELECT concat_ws(' ', ref ~ '^INF-\d{4}-\d{6}$', overturned_by = pg_temp.id(108), overturned_at IS NOT NULL)
  FROM infraction), 't t t');
SELECT pg_temp.is_same('an overturned one', pg_temp.set_status('officer', 207, 'resolved', 'Overturned'), 'ok');
SELECT pg_temp.is_same('appeal once more', pg_temp.thread(208, 'ann', 'grievance', NULL, jsonb_build_object('infraction', pg_temp.id(501))), 'target-not-found');

-- Who is told what: 'handlers' is a message for whoever holds the permission. Nobody is told
-- what they did themselves, except the receipt of a grievance.
SELECT pg_temp.is_same('invite', pg_temp.try('officer', format('UPDATE thread SET participants = %L WHERE id = %L', ARRAY[pg_temp.id(107)], pg_temp.id(204))), 'ok');
SELECT pg_temp.is_same('reply', pg_temp.reply(320, 'bob', 204), 'ok');
SELECT pg_temp.is_same('internal reply', pg_temp.reply(321, 'officer_all', 204, true), 'ok');
RESET ROLE;
SELECT pg_temp.is_same('told about ' || n, (SELECT string_agg(o.what, ', ' ORDER BY o.what) FROM (
    SELECT DISTINCT kind || coalesce(' ' || (payload->>'to'), '') || ' ' || coalesce(p.name, 'handlers ' || (payload->>'permission')) AS what
      FROM outbox LEFT JOIN person p ON p.id = outbox.user_id
     WHERE ref = (SELECT ref FROM thread WHERE id = pg_temp.id(n) UNION ALL SELECT ref FROM infraction WHERE id = pg_temp.id(n))) o), want) FROM (VALUES
  (201, 'reply.status hidden ann, reply.status removed ann, thread.reply bob, thread.status locked bob, thread.status open bob'),
  (202, 'thread.created handlers report.handle'),
  (204, 'thread.created bob, thread.created handlers grievance.handle, thread.invited author, thread.reply author, thread.reply officer, '
        'thread.status in_progress bob, thread.status open bob, thread.status resolved bob'),
  (205, 'thread.created mod, thread.reply author'),
  (207, 'thread.created ann, thread.created handlers grievance.handle, thread.status resolved ann'),
  (501, 'infraction.overturned ann, infraction.overturned mod, infraction.recorded ann')
) v (n, want);
SELECT pg_temp.is_same('an internal reply', (SELECT string_agg(p.name, ' ') FROM outbox o JOIN person p ON p.id = o.user_id
  WHERE o.payload->>'reply_id' = pg_temp.id(321)::text), 'officer');

-- A reply does not count as a change of the thread. References get longer when they must.
UPDATE thread SET last_activity_at = last_activity_at - interval '1 day', updated_at = now() - interval '1 day' WHERE id = pg_temp.id(201);
SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('reply', pg_temp.reply(322, 'ann', 201), 'ok');
SELECT pg_temp.is_same('times', (SELECT concat_ws(' ', updated_at < now(), last_activity_at >= now()) FROM thread WHERE id = pg_temp.id(201)), 't t');
RESET ROLE;
SELECT setval('thread_ref_seq', 1234567);
SELECT pg_temp.is_same('a long reference', forum_next_ref('GRV'), 'GRV-' || to_char(now(), 'YYYY') || '-1234568');

-- History and copies never change, also not for the owner.
DO $$
DECLARE t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['UPDATE thread_event SET action = action', 'DELETE FROM thread_event', 'UPDATE reported_post SET body = ''x''', 'DELETE FROM reported_post'] LOOP
    BEGIN
      EXECUTE t;
    EXCEPTION WHEN check_violation THEN CONTINUE;
    END;
    RAISE EXCEPTION 'accepted: %', t;
  END LOOP;
END $$;

ROLLBACK;
