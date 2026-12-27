-- Who sees what and who may do what, for every role. Run with ON_ERROR_STOP.
\set ON_ERROR_STOP on
\o /dev/null
BEGIN;
\ir people.psql

SET LOCAL ROLE forum_app;

-- One thread of each kind. Bob writes, Ann answers.
SELECT pg_temp.is_same('make ' || n, r, 'ok') FROM (VALUES
  (1, pg_temp.thread(201, 'bob', 'discussion')),
  (2, pg_temp.reply(301, 'ann', 201)),
  (3, pg_temp.reply(302, 'mod', 201)),
  (4, pg_temp.thread(202, 'bob', 'post_report', 11, jsonb_build_object('reason', 'abuse', 'reply', pg_temp.id(301)))),
  (5, pg_temp.thread(203, 'bob', 'post_report', 11, jsonb_build_object('reason', 'other', 'reply', pg_temp.id(302)))),
  (6, pg_temp.thread(204, 'bob', 'content_report', 11, '{"subject_type": "item", "subject_ref": "a3f-0b2-07"}')),
  (7, pg_temp.thread(205, 'bob', 'grievance', 11)),
  (8, pg_temp.thread(206, 'suspended', 'grievance', NULL)),
  (9, pg_temp.thread(207, 'bob', 'grievance', NULL, jsonb_build_object('org', pg_temp.id(31), 'subject_type', 'user', 'subject_ref', pg_temp.id(108)))),
  (10, pg_temp.thread(208, 'author', 'staff_note', 11, jsonb_build_object('audience', '{' || pg_temp.id(104) || '}',
        'subject_type', 'user', 'subject_ref', pg_temp.id(101)))),
  (11, pg_temp.reply(303, 'officer', 205, true)),
  (12, pg_temp.reply(304, 'officer', 205)),
  (13, pg_temp.reply(305, 'mod', 208)),
  (14, pg_temp.thread(209, 'officer', 'grievance', 11)),
  (15, pg_temp.thread(212, 'author', 'staff_note', 11, jsonb_build_object('audience', '{' || pg_temp.id(104) || '}',
        'subject_type', 'user', 'subject_ref', pg_temp.id(111))))
) v (n, r);

-- Who sees which thread. Ann wrote the post in 202 and is the subject of the note 208. The
-- moderator wrote the post in 203. The officer is the subject of 207, and the admin, who
-- has the oversight of notes, of 212.
SELECT pg_temp.is_same('see ' || n, pg_temp.who_can(format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(n))), want) FROM (VALUES
  (201, 'ann author bob mod mod_course'),
  (202, 'bob mod mod_course'),
  (203, 'bob mod_course'),
  (204, 'author bob'),
  (205, 'bob officer officer_all'),
  (206, 'officer_all suspended'),
  (207, 'bob officer_all'),
  (208, 'admin author mod'),
  (212, 'author mod')
) v (n, want);

-- Replies: 303 is internal.
SELECT pg_temp.is_same('see reply ' || n, pg_temp.who_can(format('SELECT 1 FROM reply WHERE id = %L', pg_temp.id(n))), want) FROM (VALUES
  (301, 'ann author bob mod mod_course'), (303, 'officer officer_all'), (304, 'bob officer officer_all'), (305, 'admin author mod')
) v (n, want);

-- Who may create, each in Run 11, and reply.
SELECT pg_temp.is_same('create ' || kind, (SELECT string_agg(p.name, ' ' ORDER BY p.name) FROM person p
    WHERE pg_temp.thread(400 + right(p.id::text, 2)::int + k * 20, p.name, kind, 11, more) = 'ok'), want) FROM (VALUES
  (1, 'discussion', '{}'::jsonb, 'ann bob mod mod_course'),
  (2, 'post_report', jsonb_build_object('reason', 'abuse', 'thread', pg_temp.id(201)), 'ann author bob mod mod_course'),
  (3, 'content_report', '{}', 'ann author bob'),
  (4, 'grievance', '{}', 'admin ann author bob cat mod mod_course mod_other officer officer_33 officer_all suspended'),
  (5, 'staff_note', jsonb_build_object('audience', '{' || pg_temp.id(199) || '}'), 'admin author')
) v (k, kind, more, want);
SELECT pg_temp.is_same('reply in ' || n, (SELECT string_agg(p.name, ' ' ORDER BY p.name) FROM person p
    WHERE pg_temp.reply(600 + right(p.id::text, 2)::int + (n - 200) * 20, p.name, n) = 'ok'), want) FROM (VALUES
  (201, 'ann bob mod mod_course'), (202, 'bob mod mod_course'), (203, 'bob mod_course'), (204, 'author bob'),
  (205, 'bob officer officer_all'), (208, 'author mod')
) v (n, want);
SELECT pg_temp.is_same('internal reply', (SELECT string_agg(p.name, ' ' ORDER BY p.name) FROM person p
    WHERE pg_temp.reply(900 + right(p.id::text, 2)::int, p.name, 205, true) = 'ok'), 'officer officer_all');
SELECT pg_temp.is_same('internal reply in a note', pg_temp.reply(950, 'author', 208, true), 'policy');

-- Nobody writes in the name of another, or without a caller.
SELECT pg_temp.is_same('as another', pg_temp.try('bob', format(
  'INSERT INTO thread (type, author_id, title, body) VALUES (''grievance'', %L, ''t'', ''b'')', pg_temp.id(101))), 'policy');
SELECT pg_temp.is_same('signed out', pg_temp.try('nobody', format(
  'INSERT INTO thread (type, author_id, title, body) VALUES (''grievance'', %L, ''t'', ''b'')', pg_temp.id(101))), 'policy');
SELECT pg_temp.is_same('reply as another', pg_temp.try('bob', format(
  'INSERT INTO reply (thread_id, author_id, body) VALUES (%L, %L, ''b'')', pg_temp.id(201), pg_temp.id(101))), 'policy');

-- Who handles: takes it, reads the history and the copy of a reported post.
SELECT pg_temp.is_same('handle ' || n, pg_temp.who_can(format('UPDATE thread SET status = ''in_progress'' WHERE id = %L', pg_temp.id(n))), want),
       pg_temp.is_same('history of ' || n, pg_temp.who_can(format('SELECT 1 FROM thread_event WHERE thread_id = %L', pg_temp.id(n))), want),
       pg_temp.is_same('copy in ' || n, pg_temp.who_can(format('SELECT 1 FROM reported_post WHERE report_id = %L', pg_temp.id(n))),
                       CASE WHEN n IN (202, 203) THEN want ELSE '' END) FROM (VALUES
  (202, 'mod mod_course'), (203, 'mod_course'), (204, 'author'), (205, 'officer officer_all'),
  (206, 'officer_all'), (207, 'officer_all'), (209, 'officer_all')
) v (n, want);
SELECT pg_temp.is_same('moderate', pg_temp.who_can(format('UPDATE thread SET status = ''hidden'' WHERE id = %L', pg_temp.id(201))), 'mod mod_course');
SELECT pg_temp.is_same('hide a reply', pg_temp.who_can(format('UPDATE reply SET status = ''hidden'' WHERE id = %L', pg_temp.id(301))), 'mod mod_course');
SELECT pg_temp.is_same('hide a reply in a note', pg_temp.who_can(format('UPDATE reply SET status = ''hidden'' WHERE id = %L', pg_temp.id(305))), '');
SELECT pg_temp.is_same('close a note', pg_temp.who_can(format('UPDATE thread SET status = ''closed'' WHERE id = %L', pg_temp.id(208))), 'author');
SELECT pg_temp.is_same('withdraw', pg_temp.who_can(format('UPDATE thread SET status = ''withdrawn'' WHERE id = %L', pg_temp.id(205))), 'bob');

-- Hidden and removed posts: the writer and the moderators.
SELECT pg_temp.is_same('hide', pg_temp.set_status('mod', 201, 'hidden'), 'ok');
SELECT pg_temp.is_same('see hidden', pg_temp.who_can(format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(201))), 'bob mod mod_course');
SELECT pg_temp.is_same('reply under a hidden thread', pg_temp.who_can(format('SELECT 1 FROM reply WHERE id = %L', pg_temp.id(301))), 'bob mod mod_course');
SELECT pg_temp.is_same('show', pg_temp.set_status('mod', 201, 'open'), 'ok');
SELECT pg_temp.is_same('hide a reply', pg_temp.try('mod', format('UPDATE reply SET status = ''hidden'' WHERE id = %L', pg_temp.id(301))), 'ok');
SELECT pg_temp.is_same('see a hidden reply', pg_temp.who_can(format('SELECT 1 FROM reply WHERE id = %L', pg_temp.id(301))), 'ann mod mod_course');

-- An invited person sees the thread, but not the internal replies or the history.
SELECT pg_temp.is_same('invite', pg_temp.try('officer', format('UPDATE thread SET participants = %L WHERE id = %L', ARRAY[pg_temp.id(107)], pg_temp.id(205))), 'ok');
SELECT pg_temp.is_same('see, invited', pg_temp.who_can(format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(205))), 'author bob officer officer_all');
SELECT pg_temp.is_same('internal, invited', pg_temp.who_can(format('SELECT 1 FROM reply WHERE id = %L', pg_temp.id(303))), 'officer officer_all');

-- Files follow their thread or reply. Only the writer adds one.
SELECT pg_temp.is_same('files ' || n, pg_temp.who_can(format(
  'INSERT INTO attachment (thread_id, reply_id, uploaded_by, name, content_type, size_bytes, storage_key, sha256)
   VALUES (%L, %L, forum_uid(), ''f'', ''text/plain'', 1, ''k'', %L)', pg_temp.id(205), r, repeat('a', 64))), want) FROM (VALUES
  (1, NULL::uuid, 'bob'), (2, pg_temp.id(303), 'officer')) v (n, r, want);
SELECT pg_temp.is_same('add a file', pg_temp.try('officer', format(
  'INSERT INTO attachment (thread_id, reply_id, uploaded_by, name, content_type, size_bytes, storage_key, sha256)
   VALUES (%L, %L, forum_uid(), ''f'', ''text/plain'', 1, ''k'', %L)', pg_temp.id(205), pg_temp.id(303), repeat('a', 64))), 'ok');
SELECT pg_temp.is_same('internal file', pg_temp.who_can('SELECT 1 FROM attachment'), 'officer officer_all');
SELECT pg_temp.is_same('a file on a reply of another thread', pg_temp.try('officer', format(
  'INSERT INTO attachment (thread_id, reply_id, uploaded_by, name, content_type, size_bytes, storage_key, sha256)
   VALUES (%L, %L, forum_uid(), ''f'', ''text/plain'', 1, ''k2'', %L)', pg_temp.id(206), pg_temp.id(303), repeat('a', 64))), 'attachment_thread_id_reply_id_fkey');
SELECT pg_temp.is_same('pass the scan', pg_temp.try('officer', 'UPDATE attachment SET scan_status = ''clean'''), 'denied');

-- No file once the thread is closed or the reply hidden.
CREATE FUNCTION pg_temp.file(who text, thread int, reply int DEFAULT NULL) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.try(who, format(
  'INSERT INTO attachment (thread_id, reply_id, uploaded_by, name, content_type, size_bytes, storage_key, sha256)
   VALUES (%L, %L, forum_uid(), ''f'', ''text/plain'', 1, gen_random_uuid(), %L)', pg_temp.id(thread), pg_temp.id(reply), repeat('a', 64))) $$;
SELECT pg_temp.is_same('file ' || n, r, want) FROM (VALUES
  (1, pg_temp.file('bob', 201), 'ok'),
  (2, pg_temp.file('mod', 201, 302), 'ok'),
  (3, pg_temp.file('ann', 201, 301), 'policy'),
  (4, pg_temp.set_status('mod', 201, 'locked'), 'ok'),
  (5, pg_temp.file('bob', 201), 'policy'),
  (6, pg_temp.file('mod', 201, 302), 'policy'),
  (7, pg_temp.set_status('mod', 201, 'open'), 'ok'),
  (8, pg_temp.set_status('officer_all', 206, 'resolved', 'Done'), 'ok'),
  (9, pg_temp.file('suspended', 206), 'policy'),
  (10, pg_temp.set_status('officer_all', 206, 'open'), 'ok'),
  (11, pg_temp.file('suspended', 206), 'ok')
) v (n, r, want);

-- Who is suspended has no permissions. They change none of their posts, and go on with
-- their own grievance.
SELECT pg_temp.is_same('before ' || n, r, 'ok') FROM (VALUES
  (1, pg_temp.thread(220, 'cat', 'discussion', 12)), (2, pg_temp.reply(330, 'cat', 220)),
  (3, pg_temp.try('cat', format('UPDATE thread SET body = ''x'' WHERE id = %L', pg_temp.id(220)))),
  (4, pg_temp.try('author', format('UPDATE thread SET body = ''x'' WHERE id = %L', pg_temp.id(208))))
) v (n, r);
RESET ROLE;
CREATE TEMP TABLE kept AS SELECT name, perms FROM person WHERE name IN ('cat', 'author');
UPDATE person SET perms = '{}' WHERE name IN ('cat', 'author');
SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('suspended ' || n, r, want) FROM (VALUES
  (1, pg_temp.try('cat', format('UPDATE thread SET body = ''y'' WHERE id = %L', pg_temp.id(220))), 'forbidden'),
  (2, pg_temp.try('cat', format('UPDATE reply SET body = ''y'' WHERE id = %L', pg_temp.id(330))), 'forbidden'),
  (3, pg_temp.file('cat', 220), 'policy'),
  (4, pg_temp.file('cat', 220, 330), 'policy'),
  (5, pg_temp.reply(331, 'cat', 220), 'policy'),
  (6, pg_temp.try('author', format('UPDATE thread SET body = ''y'' WHERE id = %L', pg_temp.id(208))), 'forbidden'),
  (7, pg_temp.thread(221, 'cat', 'grievance', 12), 'ok'),
  (8, pg_temp.reply(332, 'cat', 221), 'ok'),
  (9, pg_temp.file('cat', 221), 'ok'),
  (10, pg_temp.file('cat', 221, 332), 'ok')
) v (n, r, want);
RESET ROLE;
UPDATE person p SET perms = k.perms FROM kept k WHERE k.name = p.name;
SET LOCAL ROLE forum_app;

-- Infractions: Ann gets one for the reported reply.
CREATE FUNCTION pg_temp.infraction(n int, who text, about int, report int, run int DEFAULT 11) RETURNS text LANGUAGE sql AS $$
  SELECT pg_temp.try(who, format('INSERT INTO infraction (id, user_id, report_id, run_id, course_id, org_id, reason, body, recorded_by)
    VALUES (%L, %L, %L, %L, %L, %L, ''abuse'', ''Do not insult people'', %L)', pg_temp.id(n), pg_temp.id(about), pg_temp.id(report),
    pg_temp.id(run), pg_temp.id(run + 10), pg_temp.id(31), (SELECT id FROM person WHERE name = who))) $$;
SELECT pg_temp.is_same('record ' || n, r, want) FROM (VALUES
  (1, pg_temp.infraction(501, 'ann', 102, NULL), 'policy'),
  (2, pg_temp.infraction(501, 'mod_other', 101, NULL), 'policy'),
  (3, pg_temp.infraction(501, 'mod', 104, NULL), 'infraction_not_own'),
  (4, pg_temp.infraction(501, 'mod', 102, 202), 'target-not-found'),
  (5, pg_temp.infraction(501, 'mod', 104, 203), 'target-not-found'),
  (6, pg_temp.infraction(501, 'mod', 101, 202), 'ok'),
  (7, pg_temp.infraction(502, 'admin', 103, NULL), 'ok')) v (n, r, want);
SELECT pg_temp.is_same('see infraction ' || n, pg_temp.who_can(format('SELECT 1 FROM infraction WHERE id = %L', pg_temp.id(n))), want) FROM (VALUES
  (501, 'admin ann mod mod_course'), (502, 'admin cat mod mod_course')) v (n, want);

-- The appeal is handled by someone else than who recorded it, whatever they hold.
SELECT pg_temp.is_same('appeal of another', pg_temp.thread(210, 'bob', 'grievance', NULL, jsonb_build_object('infraction', pg_temp.id(501))), 'target-not-found');
SELECT pg_temp.is_same('appeal of another, seen', pg_temp.thread(210, 'mod_course', 'grievance', NULL, jsonb_build_object('infraction', pg_temp.id(501))), 'target-not-found');
SELECT pg_temp.is_same('appeal', pg_temp.thread(210, 'ann', 'grievance', NULL, jsonb_build_object('infraction', pg_temp.id(501))), 'ok');
SELECT pg_temp.is_same('second appeal', pg_temp.thread(211, 'ann', 'grievance', NULL, jsonb_build_object('infraction', pg_temp.id(501))), 'thread_one_appeal_idx');
RESET ROLE;
UPDATE person SET perms = perms || '{grievance.handle}'::text[] WHERE name IN ('mod', 'mod_course');
SET LOCAL ROLE forum_app;
SELECT pg_temp.is_same('see the appeal', pg_temp.who_can(format('SELECT 1 FROM thread WHERE id = %L', pg_temp.id(210))), 'ann mod_course officer officer_all');
SELECT pg_temp.is_same('see the infraction', pg_temp.who_can(format('SELECT 1 FROM infraction WHERE id = %L', pg_temp.id(501))), 'admin ann mod mod_course officer officer_all');
SELECT pg_temp.is_same('overturn', pg_temp.who_can(format('UPDATE infraction SET status = ''overturned'' WHERE id = %L', pg_temp.id(501))), 'mod_course officer officer_all');
SELECT pg_temp.is_same('overturn without appeal', pg_temp.who_can(format('UPDATE infraction SET status = ''overturned'' WHERE id = %L', pg_temp.id(502))), '');

-- Names, and the keys of requests.
SELECT pg_temp.is_same('own name', pg_temp.try('bob', format('INSERT INTO forum_user (user_id, display_name) VALUES (%L, ''Bob'')', pg_temp.id(102))), 'ok');
SELECT pg_temp.is_same('name of another', pg_temp.try('bob', format('INSERT INTO forum_user (user_id, display_name) VALUES (%L, ''Ann'')', pg_temp.id(101))), 'policy');
SELECT pg_temp.is_same('change a name', pg_temp.who_can('UPDATE forum_user SET display_name = ''X'''), 'bob');
SELECT pg_temp.is_same('read names, signed out', pg_temp.try('nobody', 'SELECT 1 FROM forum_user'), 'nothing');
SELECT pg_temp.is_same('key', pg_temp.try('bob', format('INSERT INTO idempotency_key (user_id, key, request_sha256) VALUES (%L, %L, ''x'')', pg_temp.id(102), pg_temp.id(1))), 'ok');
SELECT pg_temp.is_same('see the key', pg_temp.who_can('SELECT 1 FROM idempotency_key'), 'bob');
SELECT pg_temp.is_same('free the key', pg_temp.who_can('DELETE FROM idempotency_key'), 'bob');
SELECT pg_temp.is_same('read the outbox', pg_temp.try('admin', 'SELECT 1 FROM outbox'), 'denied');
RESET ROLE;

-- The complete list of rights, so that a new one is a decision. (*) is on some columns.
SELECT pg_temp.is_same('rights of ' || r, (SELECT string_agg(c.relname || ' ' || x.privs, ', ' ORDER BY c.relname) FROM pg_class c,
    LATERAL (SELECT string_agg(CASE WHEN has_table_privilege(r, c.oid, p) THEN left(p, 1) ELSE left(p, 1) || '*' END, '' ORDER BY o) AS privs
      FROM unnest(ARRAY['SELECT', 'INSERT', 'UPDATE']) WITH ORDINALITY u (p, o) WHERE has_any_column_privilege(r, c.oid, p)) x
   WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND x.privs IS NOT NULL), want) FROM (VALUES
  ('forum_app', 'attachment SI*, forum_user SI*U*, idempotency_key SI*U*, infraction SI*U*, reply SI*U*, reported_post S, thread SI*U*, thread_event S, thread_type S'),
  ('forum_worker', 'attachment SU*, forum_user SI*U*, outbox SI*U*, thread S, thread_type S')) v (r, want);
SELECT pg_temp.is_same('who deletes', (SELECT string_agg(r || ' ' || c.relname, ', ') FROM pg_class c, unnest(ARRAY['forum_app', 'forum_worker']) r
  WHERE c.relnamespace = 'public'::regnamespace AND c.relkind = 'r' AND has_table_privilege(r, c.oid, 'DELETE, TRUNCATE')), 'forum_app idempotency_key');
SELECT pg_temp.is_same('tables without row-level security', (SELECT string_agg(relname, ' ' ORDER BY relname) FROM pg_class
  WHERE relnamespace = 'public'::regnamespace AND relkind = 'r' AND NOT relrowsecurity), 'schema_migrations thread_type');
SELECT pg_temp.is_same('the roles own nothing and pass no policy', (SELECT count(*)::text FROM pg_roles r
  WHERE rolname IN ('forum_app', 'forum_worker') AND (rolbypassrls OR rolsuper OR EXISTS (SELECT 1 FROM pg_class c WHERE c.relowner = r.oid))), '0');
SELECT pg_temp.is_same('functions that run as the owner, and who may call them', (
  SELECT string_agg(p.proname || ' ' || coalesce((SELECT string_agg(coalesce(r.rolname, 'PUBLIC'), '+' ORDER BY r.rolname)
           FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a LEFT JOIN pg_roles r ON r.oid = a.grantee
          WHERE a.grantee <> p.proowner), '-'), ', ' ORDER BY p.proname)
    FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef),
  'forum_cleanup forum_worker, forum_erase_user forum_app+forum_worker, infraction_after_write -, reply_after_insert -, '
  'reply_after_update -, thread_after_insert -, thread_after_update -');
SELECT pg_temp.is_same('their search_path', (SELECT string_agg(DISTINCT p.proconfig::text, ' ') FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef), '{"search_path=pg_catalog, public, pg_temp"}');

ROLLBACK;
