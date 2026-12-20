-- The moderator's reason for a lock. The creator sees a locked item read-only,
-- with this reason.

-- migrate:up
SET LOCAL lock_timeout = '5s';

ALTER TABLE content_items ADD COLUMN lock_reason text;

-- A locked item always carries a reason. It may be cleared on unlock.
ALTER TABLE content_items ADD CONSTRAINT content_items_lock_reason_required
  CHECK (status <> 'locked' OR (lock_reason IS NOT NULL AND length(trim(lock_reason)) > 0));

-- migrate:down
SET LOCAL lock_timeout = '5s';

ALTER TABLE content_items DROP CONSTRAINT content_items_lock_reason_required;
ALTER TABLE content_items DROP COLUMN lock_reason;
