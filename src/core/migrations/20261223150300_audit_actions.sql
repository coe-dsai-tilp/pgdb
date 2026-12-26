-- Audit actions that the API writes and the first list did not have.
-- enrolment.complete and enrolment.certify are in docs/api.md section 3. The
-- others record who asked for a build (revision.build, qb.build), a new Org
-- (org.create), and a Notice asked for by the forum (notice.create).

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- This reads every audit event under a lock. There is little data yet.
ALTER TABLE audit_event DROP CONSTRAINT audit_event_action_check;
ALTER TABLE audit_event ADD CONSTRAINT audit_event_action_check CHECK (action IN (
    'user.create', 'user.login', 'user.onboard', 'user.update',
    'user.identity_lock', 'user.identity_correct', 'user.suspend', 'user.unsuspend',
    'user.read', 'user.erasure_request', 'user.erasure_cancel', 'user.erase',
    'query.unbounded', 'consent.grant', 'consent.withdraw', 'role.grant',
    'role.revoke', 'role.create', 'role.update', 'org.update', 'course.create',
    'course.update', 'run.create', 'run.update', 'run.submit', 'run.approve',
    'run.reject', 'run.archive', 'run.suspend', 'run.restore', 'run.move',
    'run.purge', 'upload.create', 'upload.complete', 'upload.abort',
    'revision.append', 'qb.append', 'enrolment.create', 'enrolment.reactivate',
    'enrolment.withdraw', 'enrolment.remove', 'certificate.issue', 'setting.update',
    'audit.search', 'certificate.revoke', 'consent.read', 'incident.open',
    'incident.close', 'org.create', 'revision.build', 'qb.build',
    'enrolment.complete', 'enrolment.certify', 'notice.create'));

-- migrate:down
SET LOCAL lock_timeout = '5s';

-- Fails while events with the added actions exist.
ALTER TABLE audit_event DROP CONSTRAINT audit_event_action_check;
ALTER TABLE audit_event ADD CONSTRAINT audit_event_action_check CHECK (action IN (
    'user.create', 'user.login', 'user.onboard', 'user.update',
    'user.identity_lock', 'user.identity_correct', 'user.suspend', 'user.unsuspend',
    'user.read', 'user.erasure_request', 'user.erasure_cancel', 'user.erase',
    'query.unbounded', 'consent.grant', 'consent.withdraw', 'role.grant',
    'role.revoke', 'role.create', 'role.update', 'org.update', 'course.create',
    'course.update', 'run.create', 'run.update', 'run.submit', 'run.approve',
    'run.reject', 'run.archive', 'run.suspend', 'run.restore', 'run.move',
    'run.purge', 'upload.create', 'upload.complete', 'upload.abort',
    'revision.append', 'qb.append', 'enrolment.create', 'enrolment.reactivate',
    'enrolment.withdraw', 'enrolment.remove', 'certificate.issue', 'setting.update',
    'audit.search', 'certificate.revoke', 'consent.read', 'incident.open',
    'incident.close'));
