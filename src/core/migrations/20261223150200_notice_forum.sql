-- Notices of kind forum, which the forum asks for with POST /internal/notices
-- (docs/api-internal.md).

-- migrate:up
SET LOCAL lock_timeout = '5s';

ALTER TABLE notice DROP CONSTRAINT notice_kind_check;
ALTER TABLE notice ADD CONSTRAINT notice_kind_check
  CHECK (kind IN ('consent', 'run', 'account', 'incident', 'forum'));

-- The forum's reference to what happened. Core makes the text from it, so the
-- forum sends no personal data.
ALTER TABLE notice ADD COLUMN ref text;
ALTER TABLE notice ADD CONSTRAINT notice_forum_has_ref
  CHECK ((kind = 'forum') = (ref IS NOT NULL));

-- The forum retries from its outbox. It is not a User, so its keys cannot be in
-- the idempotency_key table (assumed).
ALTER TABLE notice ADD COLUMN idempotency_key uuid UNIQUE;

-- migrate:down
SET LOCAL lock_timeout = '5s';

-- Fails while Notices of kind forum exist.
ALTER TABLE notice DROP CONSTRAINT notice_kind_check;
ALTER TABLE notice ADD CONSTRAINT notice_kind_check
  CHECK (kind IN ('consent', 'run', 'account', 'incident'));
ALTER TABLE notice DROP COLUMN idempotency_key;
ALTER TABLE notice DROP CONSTRAINT notice_forum_has_ref;
ALTER TABLE notice DROP COLUMN ref;
