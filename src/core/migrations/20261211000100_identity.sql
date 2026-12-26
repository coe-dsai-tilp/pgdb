-- User, Org, HEI verification, the consent ledger and in-app notices.
-- See docs/data-model.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE TABLE app_user (
  id                     uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  oidc_subject           text NOT NULL UNIQUE,
  legal_name             text,
  date_of_birth          date,
  is_minor               boolean,
  apaar_abc_id           text,
  apaar_locks_at         timestamptz,
  identity_locked_at     timestamptz,
  onboarding_ends_at     timestamptz NOT NULL,
  onboarding_finished_at timestamptz,
  email                  text,
  status                 text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'suspended', 'erasure_pending', 'erased')),
  meta                   jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at             timestamptz NOT NULL DEFAULT now(),
  updated_at             timestamptz NOT NULL DEFAULT now(),
  -- Erasure keeps the row and oidc_subject, and scrubs the personal fields.
  CONSTRAINT app_user_email_present CHECK (status = 'erased' OR email IS NOT NULL),
  CONSTRAINT app_user_erased_scrubbed CHECK (
    status <> 'erased' OR (
      legal_name IS NULL AND date_of_birth IS NULL AND is_minor IS NULL
      AND apaar_abc_id IS NULL AND email IS NULL AND meta = '{}'::jsonb
    )
  )
);

CREATE INDEX app_user_email_idx ON app_user (lower(email));
CREATE INDEX app_user_meta_idx ON app_user USING gin (meta);

-- is_minor is derived from date_of_birth on every write. A periodic job
-- refreshes it by updating the row.
CREATE FUNCTION app_user_derive_is_minor() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  NEW.is_minor := NEW.date_of_birth
    > ((now() AT TIME ZONE 'Asia/Kolkata')::date - interval '18 years')::date;
  RETURN NEW;
END $$;

-- The APAAR id has its own window, as long as onboarding_window, which starts
-- when the id is first set. The trigger owns apaar_locks_at.
CREATE FUNCTION app_user_apaar_lock() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  prior_id    text;
  prior_locks timestamptz;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    prior_id := OLD.apaar_abc_id;
    prior_locks := OLD.apaar_locks_at;
  END IF;

  IF NEW.status = 'erased' THEN
    NEW.apaar_locks_at := NULL;
    RETURN NEW;
  END IF;

  IF NEW.apaar_abc_id IS DISTINCT FROM prior_id
     AND prior_locks <= now()
     AND current_setting('commons.identity_override', true) IS DISTINCT FROM 'on' THEN
    RAISE EXCEPTION 'identity-locked' USING ERRCODE = '23514';
  END IF;

  NEW.apaar_locks_at := prior_locks;
  IF prior_locks IS NULL AND NEW.apaar_abc_id IS NOT NULL THEN
    NEW.apaar_locks_at := now() + coalesce(
      (SELECT (value #>> '{}')::interval FROM platform_setting WHERE key = 'onboarding_window'),
      interval 'P7D');
  END IF;
  RETURN NEW;
END $$;

-- Identity lock (decision 4). The audited admin correction path sets
-- commons.identity_override = 'on' with SET LOCAL in its transaction.
CREATE FUNCTION app_user_identity_lock() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
  locked boolean;
BEGIN
  IF current_setting('commons.identity_override', true) = 'on'
     OR NEW.status = 'erased' THEN
    RETURN NEW;
  END IF;

  IF OLD.identity_locked_at IS NOT NULL
     AND NEW.identity_locked_at IS DISTINCT FROM OLD.identity_locked_at THEN
    RAISE EXCEPTION 'identity-locked' USING ERRCODE = '23514';
  END IF;

  locked := OLD.identity_locked_at IS NOT NULL OR now() >= OLD.onboarding_ends_at;

  IF locked AND NEW.onboarding_ends_at IS DISTINCT FROM OLD.onboarding_ends_at THEN
    RAISE EXCEPTION 'identity-locked' USING ERRCODE = '23514';
  END IF;

  -- A User who has not finished on-boarding may still fill empty fields.
  IF locked AND (
       (NEW.legal_name IS DISTINCT FROM OLD.legal_name
        AND (OLD.onboarding_finished_at IS NOT NULL OR OLD.legal_name IS NOT NULL))
       OR
       (NEW.date_of_birth IS DISTINCT FROM OLD.date_of_birth
        AND (OLD.onboarding_finished_at IS NOT NULL OR OLD.date_of_birth IS NOT NULL))
     ) THEN
    RAISE EXCEPTION 'identity-locked' USING ERRCODE = '23514';
  END IF;
  RETURN NEW;
END $$;

-- Triggers run in name order: derive first, then check.
CREATE TRIGGER app_user_10_is_minor BEFORE INSERT OR UPDATE ON app_user
  FOR EACH ROW EXECUTE FUNCTION app_user_derive_is_minor();
CREATE TRIGGER app_user_20_identity_lock BEFORE UPDATE ON app_user
  FOR EACH ROW EXECUTE FUNCTION app_user_identity_lock();
CREATE TRIGGER app_user_25_apaar_lock BEFORE INSERT OR UPDATE ON app_user
  FOR EACH ROW EXECUTE FUNCTION app_user_apaar_lock();
CREATE TRIGGER app_user_30_updated_at BEFORE UPDATE ON app_user
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- The User row is never deleted.
CREATE TRIGGER app_user_no_delete BEFORE DELETE ON app_user
  FOR EACH ROW EXECUTE FUNCTION forbid_change();
REVOKE DELETE ON app_user FROM commons_app;

CREATE TABLE org (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name         text NOT NULL,
  kind         text NOT NULL CHECK (kind IN ('hei', 'partner', 'platform')),
  external_ref text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);

CREATE TRIGGER org_updated_at BEFORE UPDATE ON org
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

CREATE TABLE user_org_verification (
  id           uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id      uuid NOT NULL REFERENCES app_user (id),
  org_id       uuid NOT NULL REFERENCES org (id),
  method       text NOT NULL DEFAULT 'oidc_email'
    CHECK (method IN ('oidc_email', 'digilocker', 'apaar', 'nad', 'manual')),
  status       text NOT NULL DEFAULT 'pending'
    CHECK (status IN ('pending', 'verified', 'rejected', 'revoked')),
  verified_at  timestamptz,
  evidence_ref text,
  notes_json   jsonb,
  created_at   timestamptz NOT NULL DEFAULT now(),
  updated_at   timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX user_org_verification_user_idx ON user_org_verification (user_id);
CREATE INDEX user_org_verification_org_idx ON user_org_verification (org_id);

CREATE TRIGGER user_org_verification_updated_at BEFORE UPDATE ON user_org_verification
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- Append-only ledger. The current state is the latest row per user and purpose.
CREATE TABLE consent (
  id             uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id        uuid NOT NULL REFERENCES app_user (id),
  notice_version text NOT NULL,
  notice_sha256  text NOT NULL CHECK (notice_sha256 ~ '^[0-9a-f]{64}$'),
  purpose        text NOT NULL CHECK (purpose IN ('platform_use', 'marketing')),
  action         text NOT NULL CHECK (action IN ('grant', 'withdraw')),
  recorded_at    timestamptz NOT NULL DEFAULT now(),
  source         text NOT NULL CHECK (source IN ('web', 'app', 'api', 'guardian', 'import')),
  given_by       uuid REFERENCES app_user (id),
  created_at     timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX consent_latest_idx ON consent (user_id, purpose, recorded_at DESC);
CREATE INDEX consent_given_by_idx ON consent (given_by) WHERE given_by IS NOT NULL;

CREATE TRIGGER consent_append_only BEFORE UPDATE OR DELETE ON consent
  FOR EACH ROW EXECUTE FUNCTION forbid_change();
CREATE TRIGGER consent_no_truncate BEFORE TRUNCATE ON consent
  FOR EACH STATEMENT EXECUTE FUNCTION forbid_change();
REVOKE UPDATE, DELETE ON consent FROM commons_app;

-- Rows are deleted when the User is erased.
CREATE TABLE notice (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    uuid NOT NULL REFERENCES app_user (id),
  kind       text NOT NULL CHECK (kind IN ('consent', 'run', 'account', 'incident')),
  text       text NOT NULL,
  read_at    timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX notice_user_idx ON notice (user_id, created_at DESC);
CREATE INDEX notice_unread_idx ON notice (user_id, created_at DESC) WHERE read_at IS NULL;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE notice;
DROP TABLE consent;
DROP TABLE user_org_verification;
DROP TABLE org;
DROP TABLE app_user;
DROP FUNCTION app_user_identity_lock();
DROP FUNCTION app_user_derive_is_minor();
DROP FUNCTION app_user_apaar_lock();
