-- Roles (named collectors of permissions) and role grants.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE TABLE role (
  id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name        text NOT NULL UNIQUE CHECK (name ~ '^[a-z][a-z0-9_]*$'),
  permissions jsonb NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(permissions) = 'array'),
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER role_updated_at BEFORE UPDATE ON role
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- scope_id points to a Course, Run or Org according to scope_type, so it has no
-- foreign key. granted_by is null for system grants.
CREATE TABLE role_grant (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    uuid NOT NULL REFERENCES app_user (id),
  role_id    uuid NOT NULL REFERENCES role (id),
  scope_type text NOT NULL CHECK (scope_type IN ('course', 'run', 'org', 'platform')),
  scope_id   uuid,
  granted_by uuid REFERENCES app_user (id),
  valid_from timestamptz NOT NULL DEFAULT now(),
  valid_to   timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT role_grant_scope CHECK ((scope_type = 'platform') = (scope_id IS NULL)),
  CONSTRAINT role_grant_validity CHECK (valid_to IS NULL OR valid_to >= valid_from)
);

CREATE INDEX role_grant_user_idx ON role_grant (user_id, scope_type, scope_id);
CREATE INDEX role_grant_scope_idx ON role_grant (scope_type, scope_id);
CREATE INDEX role_grant_role_idx ON role_grant (role_id);
CREATE INDEX role_grant_granted_by_idx ON role_grant (granted_by) WHERE granted_by IS NOT NULL;

CREATE TRIGGER role_grant_updated_at BEFORE UPDATE ON role_grant
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- A grant is never deleted. It ends with valid_to.
CREATE TRIGGER role_grant_no_delete BEFORE DELETE ON role_grant
  FOR EACH ROW EXECUTE FUNCTION forbid_change();
REVOKE DELETE ON role_grant FROM commons_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE role_grant;
DROP TABLE role;
