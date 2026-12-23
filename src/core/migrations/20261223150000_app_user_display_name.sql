-- The name shown to others (docs/data-model.md, User, note 5).

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- The API makes a friendly name for a new User. The default is for rows made
-- before this, and for writers that do not know the column, such as the
-- previous version of the API and bootstrap/platform_admin.sql (assumed).
ALTER TABLE app_user ADD COLUMN display_name text NOT NULL DEFAULT 'Curious Koel';
UPDATE app_user SET display_name = 'erased user' WHERE status = 'erased';

-- At least one letter, in any script, so never a number alone.
ALTER TABLE app_user ADD CONSTRAINT app_user_display_name_valid CHECK (
  char_length(display_name) BETWEEN 1 AND 64 AND display_name ~ '[[:alpha:]]');
-- It is personal data, so erasure replaces it.
ALTER TABLE app_user ADD CONSTRAINT app_user_erased_display_name CHECK (
  status <> 'erased' OR display_name = 'erased user');

-- migrate:down
SET LOCAL lock_timeout = '5s';

ALTER TABLE app_user DROP COLUMN display_name;
