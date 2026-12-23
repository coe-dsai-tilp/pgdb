-- Constraint checks for course, run, question_bank, upload and job.
\o /dev/null
BEGIN;

-- Runs a statement that must be refused with one of the integrity errors.
CREATE FUNCTION pg_temp.refused(stmt text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE stmt;
  EXCEPTION WHEN integrity_constraint_violation THEN
    RETURN;
  END;
  RAISE EXCEPTION 'accepted but must be refused: %', stmt;
END $$;

INSERT INTO app_user (id, oidc_subject, email, onboarding_ends_at)
VALUES ('00000000-0000-0000-0000-0000000000c1', 'test-catalogue', 'c@example.org', now());
INSERT INTO org (id, name, kind) VALUES
  ('00000000-0000-0000-0000-0000000000c2', 'Catalogue test org', 'hei'),
  ('00000000-0000-0000-0000-0000000000c3', 'Another org', 'hei');
INSERT INTO course (id, org_id, code, slug, title)
VALUES ('00000000-0000-0000-0000-0000000000c4', '00000000-0000-0000-0000-0000000000c2',
        'fa1', 'test-signals', 'Signals');
INSERT INTO run (id, course_id, org_id, code, name)
VALUES ('00000000-0000-0000-0000-0000000000c5', '00000000-0000-0000-0000-0000000000c4',
        '00000000-0000-0000-0000-0000000000c2', '001', 'T1');

SELECT pg_temp.refused($q$INSERT INTO course (org_id, code, slug, title)
  VALUES ('00000000-0000-0000-0000-0000000000c2', 'fa2', 'Bad_Slug', 'x')$q$);
SELECT pg_temp.refused($q$INSERT INTO course (org_id, code, slug, title)
  VALUES ('00000000-0000-0000-0000-0000000000c2', 'FA2', 'good-slug', 'x')$q$);
SELECT pg_temp.refused($q$INSERT INTO course (org_id, code, slug, title)
  VALUES ('00000000-0000-0000-0000-0000000000c2', 'fa1', 'other-slug', 'x')$q$);
-- Run Org must be the Course Org.
SELECT pg_temp.refused($q$INSERT INTO run (course_id, org_id, code, name)
  VALUES ('00000000-0000-0000-0000-0000000000c4', '00000000-0000-0000-0000-0000000000c3', '002', 'x')$q$);
SELECT pg_temp.refused($q$INSERT INTO run (course_id, org_id, code, name)
  VALUES ('00000000-0000-0000-0000-0000000000c4', '00000000-0000-0000-0000-0000000000c2', '001', 'x')$q$);
SELECT pg_temp.refused($q$UPDATE run SET access_mode = 'open'$q$);
SELECT pg_temp.refused($q$UPDATE run SET access_audience = 'all'$q$);
SELECT pg_temp.refused($q$UPDATE run SET current_rev = 1$q$);
SELECT pg_temp.refused($q$UPDATE run SET status = 'open'$q$);
SELECT pg_temp.refused($q$UPDATE run SET status = 'suspended'$q$);
SELECT pg_temp.refused($q$UPDATE run SET starts_at = now(), ends_at = now() - interval '1 day'$q$);
SELECT pg_temp.refused($q$UPDATE run SET approved_at = now()$q$);

INSERT INTO question_bank (id, course_id, version_no, sha256, s3_key, created_by)
VALUES ('00000000-0000-0000-0000-0000000000cb', '00000000-0000-0000-0000-0000000000c4', 1,
        repeat('a', 64), 'k', '00000000-0000-0000-0000-0000000000c1');
SELECT pg_temp.refused($q$INSERT INTO question_bank (course_id, version_no, sha256, s3_key, created_by)
  SELECT course_id, version_no, sha256, s3_key, created_by FROM question_bank$q$);
SELECT pg_temp.refused($q$UPDATE question_bank SET note = 'x'$q$);
SELECT pg_temp.refused($q$DELETE FROM question_bank$q$);

INSERT INTO question_bank_item (question_bank_id, question_id, tags)
VALUES ('00000000-0000-0000-0000-0000000000cb', 'q-001', '["label:algebra", "type:hard"]');
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM question_bank_item WHERE tags ?& array['label:algebra', 'type:hard']) = 1, 'tag query';
END $$;
SELECT pg_temp.refused($q$INSERT INTO question_bank_item (question_bank_id, question_id, tags)
  VALUES ('00000000-0000-0000-0000-0000000000cb', 'q-002', '[1]')$q$);
SELECT pg_temp.refused($q$UPDATE question_bank_item SET tags = '[]'$q$);

INSERT INTO upload (id, created_by, run_id, s3_key, s3_upload_id, size_bytes, sha256, part_size, parts_total, expires_at)
VALUES ('00000000-0000-0000-0000-0000000000c6', '00000000-0000-0000-0000-0000000000c1',
        '00000000-0000-0000-0000-0000000000c5', 'k', 'u', 10, repeat('b', 64), 8388608, 1, now());
SELECT pg_temp.refused($q$UPDATE upload SET course_id = '00000000-0000-0000-0000-0000000000c4'$q$);
SELECT pg_temp.refused($q$UPDATE upload SET run_id = NULL$q$);

INSERT INTO job (kind, run_id, upload_id)
VALUES ('revision.build', '00000000-0000-0000-0000-0000000000c5', '00000000-0000-0000-0000-0000000000c6');
-- An upload is used once.
SELECT pg_temp.refused($q$INSERT INTO job (kind, upload_id)
  VALUES ('revision.build', '00000000-0000-0000-0000-0000000000c6')$q$);
SELECT pg_temp.refused($q$INSERT INTO job (kind) VALUES ('unknown.kind')$q$);
-- Every kind of docs/api.md section 3 is accepted.
INSERT INTO job (kind) SELECT unnest('{revision.build,qb.build,run.purge,run.rebuild_public,
  repo.create,repo.sync_access,run.status_move,certificate.issue,user.erasure,
  system.identity_lock,notice.fanout,guardian.notify}'::text[]);
SELECT pg_temp.refused($q$UPDATE job SET status = 'succeeded'$q$);

-- Retention deletes the upload and keeps the job.
DELETE FROM upload;

ROLLBACK;
