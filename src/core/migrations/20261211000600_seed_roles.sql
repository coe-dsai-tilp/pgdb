-- The roles in docs/data-model.md, "Roles". A role is data: change it through the
-- API, not by editing this file.

-- migrate:up
SET LOCAL lock_timeout = '5s';

INSERT INTO role (name, permissions) VALUES
  ('run_auditor', '["content.read", "preview.read"]'),
  ('learner', '["content.read", "content.read_enrolled", "attempt.create", "post.create", "certificate.read_own"]'),
  ('author', '["run.create", "run.write", "repo.read", "revision.append", "qb.write", "run.submit", "course.update"]'),
  ('course_moderator', '["run.create", "run.write", "repo.read", "revision.append", "qb.write", "run.submit", "course.update", "run.approve", "run.reject", "role.grant:author", "role.grant:learner", "role.read"]'),
  ('forum_moderator', '["post.moderate", "report.handle"]'),
  ('org_admin', '["run.create", "run.write", "repo.read", "revision.append", "qb.write", "run.submit", "course.update", "run.approve", "run.reject", "role.grant:author", "role.grant:learner", "role.read", "course.create", "role.grant:course_moderator", "role.grant:forum_moderator", "role.grant:org_admin", "role.grant:log_auditor", "role.grant:repo_reader", "role.grant:unbounded_reader", "run.takedown", "run.restore", "org.update", "user.read"]'),
  ('platform_admin', '["setting.update", "role.update", "run.takedown", "run.restore", "user.suspend", "user.correct_identity", "user.read", "role.read", "role.grant:org_admin", "role.grant:platform_admin", "role.grant:privacy_officer", "role.grant:log_auditor", "role.grant:unbounded_reader"]'),
  ('log_auditor', '["audit.read"]'),
  ('privacy_officer', '["consent.read", "erasure.process", "incident.manage", "user.read", "audit.read"]'),
  ('repo_reader', '["repo.read"]'),
  ('unbounded_reader', '["query.unbounded"]')
ON CONFLICT (name) DO NOTHING;

-- migrate:down
SET LOCAL lock_timeout = '5s';

-- Fails if grants still use these roles.
DELETE FROM role WHERE name IN (
  'run_auditor', 'learner', 'author', 'course_moderator', 'forum_moderator', 'org_admin', 'platform_admin', 'log_auditor', 'privacy_officer', 'repo_reader', 'unbounded_reader'
);
