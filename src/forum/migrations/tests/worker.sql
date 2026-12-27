-- The worker: sending the outbox, clean-up and erasure. Run with ON_ERROR_STOP.
\set ON_ERROR_STOP on
\o /dev/null
BEGIN;
\ir people.psql

SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('make ' || n, r, 'ok') FROM (VALUES
  (1, pg_temp.thread(201, 'bob', 'discussion')), (2, pg_temp.reply(301, 'ann', 201)), (3, pg_temp.thread(202, 'bob', 'discussion')),
  (4, pg_temp.thread(203, 'bob', 'post_report', 11, jsonb_build_object('reason', 'abuse', 'reply', pg_temp.id(301)))),
  (5, pg_temp.thread(204, 'cat', 'grievance', 12)), (6, pg_temp.thread(205, 'ann', 'post_report', 11, jsonb_build_object('reason', 'abuse', 'thread', pg_temp.id(201)))),
  (7, pg_temp.try('mod', format('INSERT INTO infraction (id, user_id, report_id, reason, body, recorded_by)
      VALUES (%L, %L, %L, ''abuse'', ''b'', %L)', pg_temp.id(501), pg_temp.id(101), pg_temp.id(203), pg_temp.id(104)))),
  (8, pg_temp.try('bob', format('INSERT INTO attachment (thread_id, uploaded_by, name, content_type, size_bytes, storage_key, sha256)
      VALUES (%L, %L, ''f'', ''text/plain'', 1, ''key-201'', %L)', pg_temp.id(201), pg_temp.id(102), repeat('a', 64)))),
  (9, pg_temp.try('mod', format('UPDATE reply SET status = ''hidden'' WHERE id = %L', pg_temp.id(301)))),
  (10, pg_temp.set_status('mod', 201, 'removed')),
  (11, pg_temp.try('mod', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(104), pg_temp.id(203)))),
  (12, pg_temp.reply(302, 'bob', 203))
) v (n, r);

-- What the application may not do.
SELECT pg_temp.is_same('as the application', pg_temp.try('admin', c), 'denied') FROM unnest(ARRAY[
  'SELECT forum_outbox_take(1)', 'SELECT forum_cleanup()', 'DELETE FROM thread', 'INSERT INTO outbox (kind) VALUES (''thread.reply'')',
  'INSERT INTO thread_event (thread_id, action) VALUES (gen_random_uuid(), ''create'')']) c;

SET LOCAL ROLE forum_worker;
SELECT pg_temp.be('nobody');
SELECT pg_temp.is_same('as the worker', pg_temp.try('nobody', c), 'denied') FROM unnest(ARRAY[
  'DELETE FROM thread', 'UPDATE thread SET status = ''open''', 'SELECT 1 FROM reply', 'UPDATE attachment SET name = ''x''']) c;
UPDATE attachment SET scan_status = 'clean';

-- Each message is taken once, and comes back later: after 1, 2, 4 minutes and so on.
SELECT pg_temp.is_same('take', (SELECT (count(*) = (SELECT count(*) FROM outbox))::text FROM forum_outbox_take(100)), 'true');
SELECT pg_temp.is_same('take again', (SELECT count(*)::text FROM forum_outbox_take(100)), '0');
RESET ROLE;
CREATE TEMP TABLE one AS SELECT id FROM outbox ORDER BY id LIMIT 1;
GRANT SELECT ON one TO forum_worker;
DELETE FROM outbox WHERE id NOT IN (SELECT id FROM one);
CREATE TEMP TABLE waits (n int, wait interval);
DO $$
BEGIN
  FOR i IN 2..10 LOOP
    UPDATE outbox SET next_attempt_at = now();
    SET LOCAL ROLE forum_worker;
    PERFORM forum_outbox_done(id, 'timeout') FROM one;
    PERFORM forum_outbox_take(1);
    RESET ROLE;
    INSERT INTO waits SELECT i, next_attempt_at - now() FROM outbox;
  END LOOP;
END $$;
SELECT pg_temp.is_same('waits in minutes', (SELECT string_agg((extract(epoch FROM wait)::int / 60)::text, ' ' ORDER BY n) FROM waits), '2 4 8 16 32 64 128 256 360');
SELECT pg_temp.is_same('still trying', (SELECT concat_ws(' ', attempts, last_error, failed_at IS NULL) FROM outbox), '10 timeout t');
SET LOCAL ROLE forum_worker;
SELECT forum_outbox_done(id, 'timeout') FROM one;
SELECT pg_temp.is_same('given up', (SELECT concat_ws(' ', failed_at IS NOT NULL, sent_at IS NULL) FROM outbox), 't t');
RESET ROLE;
INSERT INTO outbox (id, kind, user_id) VALUES (pg_temp.id(1), 'thread.reply', pg_temp.id(101)), (pg_temp.id(2), 'thread.reply', pg_temp.id(101));
SET LOCAL ROLE forum_worker;
SELECT forum_outbox_take(10);
SELECT pg_temp.is_same('done', concat_ws(' ', forum_outbox_done(pg_temp.id(1)), forum_outbox_done(pg_temp.id(2), 'no such user', true)), 't t');
-- A second worker that had it too hears that it was late.
SELECT pg_temp.is_same('late', concat_ws(' ', forum_outbox_done(pg_temp.id(1)), forum_outbox_done(pg_temp.id(1), 'late', true),
  forum_outbox_done(pg_temp.id(2)), forum_outbox_done(pg_temp.id(3))), 'f f f f');
SELECT pg_temp.is_same('sent, and of no use', (SELECT string_agg(concat_ws(' ', sent_at IS NOT NULL, failed_at IS NOT NULL, last_error), ', ' ORDER BY id)
  FROM outbox WHERE id IN (pg_temp.id(1), pg_temp.id(2))), 't f, f t no such user');

-- Clean-up. With no retention nothing goes. Then the removed discussion goes, with its
-- reply and file. The reports about it and the infraction stay, with the copy.
RESET ROLE;
UPDATE thread SET closed_at = now() - interval '31 days' WHERE id = pg_temp.id(201);
UPDATE outbox SET sent_at = now() - interval '31 days' WHERE id = pg_temp.id(1);
INSERT INTO idempotency_key (user_id, key, request_sha256, expires_at) VALUES
  (pg_temp.id(101), pg_temp.id(1), 'x', now() - interval '1 second'), (pg_temp.id(101), pg_temp.id(2), 'x', now() + interval '1 hour');
SET LOCAL ROLE forum_worker;
SELECT pg_temp.is_same('no retention', forum_cleanup()::text, '0');
RESET ROLE;
SELECT pg_temp.is_same('old messages and keys', (SELECT concat_ws(' ', (SELECT count(*) FROM outbox), (SELECT count(*) FROM idempotency_key))), '2 1');
UPDATE thread_type SET retention_days = 30 WHERE type = 'discussion';
SET LOCAL ROLE forum_worker;
SELECT pg_temp.is_same('clean up', forum_cleanup()::text, '1');
SELECT pg_temp.is_same('the file', (SELECT string_agg(payload->>'storage_key', ' ') FROM outbox WHERE kind = 'attachment.purge'), 'key-201');
RESET ROLE;
SELECT pg_temp.is_same('what is left', (SELECT string_agg(right(id::text, 3), ' ' ORDER BY id) FROM thread) || ', ' ||
  (SELECT count(*) FROM reply WHERE thread_id = pg_temp.id(201)) || (SELECT count(*) FROM thread_event WHERE thread_id = pg_temp.id(201)) || ', ' ||
  (SELECT string_agg(coalesce(title, '-') || ' ' || body, ', ' ORDER BY report_id) FROM reported_post) || ', ' || (SELECT count(*) FROM infraction),
  '202 203 204 205, 00, - Body 301, Title 201 Body 201, 1');
SELECT pg_temp.is_same('handle a report whose post is gone', pg_temp.set_status('mod', 203, 'in_progress'), 'ok');
SELECT pg_temp.is_same('retention of a report', (SELECT count(*)::text FROM thread WHERE type = 'post_report'), '2');
UPDATE thread_type SET retention_days = 30 WHERE type = 'post_report';
SELECT pg_temp.is_same('withdraw', pg_temp.set_status('bob', 203, 'withdrawn'), 'ok');
UPDATE thread SET closed_at = now() - interval '31 days' WHERE id = pg_temp.id(203);
SELECT pg_temp.is_same('clean up a report', forum_cleanup()::text, '1');
SELECT pg_temp.is_same('its infraction', (SELECT count(*)::text FROM infraction WHERE report_id IS NULL), '1');
DO $$
BEGIN
  DELETE FROM thread_event;
  RAISE EXCEPTION 'the history can be deleted after a clean-up';
EXCEPTION WHEN check_violation THEN NULL;
END $$;

-- Erasure, called by Core. The name goes and does not come back. Posts stay.
SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('name', pg_temp.try('mod', format('INSERT INTO forum_user (user_id, display_name) VALUES (%L, ''Mo'')', pg_temp.id(104))), 'ok');
SELECT pg_temp.is_same('assign', pg_temp.try('mod_course', format('UPDATE thread SET assignee_id = %L WHERE id = %L', pg_temp.id(104), pg_temp.id(205))), 'ok');
SELECT pg_temp.is_same('erase, as a User', pg_temp.try('admin', format('SELECT forum_erase_user(%L)', pg_temp.id(104))), 'forbidden');
SELECT pg_temp.is_same('erase ' || n, pg_temp.try('nobody', format('SELECT forum_erase_user(%L)', pg_temp.id(n))), 'ok')
  FROM unnest(ARRAY[104, 104, 199]) n;
SELECT pg_temp.is_same('sign in again', pg_temp.try('mod', 'UPDATE forum_user SET display_name = ''Mo'''), 'user-erased');
SELECT pg_temp.is_same('reply', pg_temp.reply(303, 'ann', 205), 'ok');
RESET ROLE;
SELECT pg_temp.is_same('names', (SELECT string_agg(display_name || ' ' || (erased_at IS NOT NULL), ', ') FROM forum_user), 'Deleted user true, Deleted user true');
SELECT pg_temp.is_same('work and messages', (SELECT concat_ws(' ', (SELECT count(*) FROM thread WHERE assignee_id = pg_temp.id(104)),
  (SELECT count(*) FROM outbox WHERE user_id = pg_temp.id(104)))), '0 0');

-- Nobody writes to someone who is erased.
SELECT pg_temp.be('nobody');
SELECT forum_erase_user(pg_temp.id(102));
SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('reply to an erased User', pg_temp.reply(304, 'ann', 202), 'ok');
RESET ROLE;
SELECT pg_temp.is_same('their messages', (SELECT count(*)::text FROM outbox WHERE user_id = pg_temp.id(102) AND sent_at IS NULL), '0');

ROLLBACK;
