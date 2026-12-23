-- The newest sign-in seen for a User, so that the API writes one user.login
-- AuditEvent per sign-in (docs/api.md section 3). API audit finding M16.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Null: no token with auth_time has been seen.
ALTER TABLE app_user ADD COLUMN last_auth_time timestamptz;

-- The ETag of a User comes from updated_at. A sign-in is not an edit, so an
-- update that changes last_auth_time and nothing else leaves updated_at alone.
-- Otherwise a sign-in on one device would fail an edit on another with 412.
DROP TRIGGER app_user_30_updated_at ON app_user;
CREATE TRIGGER app_user_30_updated_at BEFORE UPDATE ON app_user
  FOR EACH ROW
  WHEN (OLD.last_auth_time IS NOT DISTINCT FROM NEW.last_auth_time
        OR to_jsonb(OLD) - 'last_auth_time' IS DISTINCT FROM to_jsonb(NEW) - 'last_auth_time')
  EXECUTE FUNCTION set_updated_at();

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TRIGGER app_user_30_updated_at ON app_user;
CREATE TRIGGER app_user_30_updated_at BEFORE UPDATE ON app_user
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();
ALTER TABLE app_user DROP COLUMN last_auth_time;
