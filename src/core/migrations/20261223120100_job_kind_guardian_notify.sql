-- Job kinds guardian.notify, which records that a guardian is owed a message
-- about a minor's enrolment (API audit finding M18), and notice.fanout, which
-- docs/api.md section 3 lists already.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- job stays small, because cleanup_expired() removes finished rows after 30
-- days, so the constraint is checked at once.
ALTER TABLE job DROP CONSTRAINT job_kind_check;
ALTER TABLE job ADD CONSTRAINT job_kind_check
  CHECK (kind IN ('revision.build', 'qb.build', 'run.purge', 'run.rebuild_public',
                  'repo.create', 'repo.sync_access', 'run.status_move',
                  'certificate.issue', 'user.erasure', 'system.identity_lock',
                  'notice.fanout', 'guardian.notify'));

-- migrate:down
SET LOCAL lock_timeout = '5s';

-- Fails while Jobs of the two kinds exist.
ALTER TABLE job DROP CONSTRAINT job_kind_check;
ALTER TABLE job ADD CONSTRAINT job_kind_check
  CHECK (kind IN ('revision.build', 'qb.build', 'run.purge', 'run.rebuild_public',
                  'repo.create', 'repo.sync_access', 'run.status_move',
                  'certificate.issue', 'user.erasure', 'system.identity_lock'));
