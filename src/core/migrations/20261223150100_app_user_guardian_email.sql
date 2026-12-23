-- Where to tell the guardian of a minor about an enrolment (docs/data-model.md,
-- User). The API requires it when a minor finishes on-boarding.

-- migrate:up
SET LOCAL lock_timeout = '5s';

ALTER TABLE app_user ADD COLUMN guardian_email text;
-- It is personal data, so erasure removes it.
ALTER TABLE app_user ADD CONSTRAINT app_user_erased_guardian_email CHECK (
  status <> 'erased' OR guardian_email IS NULL);

-- migrate:down
SET LOCAL lock_timeout = '5s';

ALTER TABLE app_user DROP COLUMN guardian_email;
