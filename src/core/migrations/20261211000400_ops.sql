-- AuditEvent, platform settings and idempotency keys.
-- See docs/data-model.md and docs/api.md (Retries, audit enums).

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE TABLE audit_event (
  id            uuid NOT NULL DEFAULT gen_random_uuid(),
  occurred_at   timestamptz NOT NULL DEFAULT now(),
  actor_user_id uuid REFERENCES app_user (id),
  action        text NOT NULL CHECK (action IN (
    'user.create',
    'user.login',
    'user.onboard',
    'user.update',
    'user.identity_lock',
    'user.identity_correct',
    'user.suspend',
    'user.unsuspend',
    'user.read',
    'user.erasure_request',
    'user.erasure_cancel',
    'user.erase',
    'query.unbounded',
    'consent.grant',
    'consent.withdraw',
    'role.grant',
    'role.revoke',
    'role.create',
    'role.update',
    'org.update',
    'course.create',
    'course.update',
    'run.create',
    'run.update',
    'run.submit',
    'run.approve',
    'run.reject',
    'run.archive',
    'run.suspend',
    'run.restore',
    'run.move',
    'run.purge',
    'upload.create',
    'upload.complete',
    'upload.abort',
    'revision.append',
    'qb.append',
    'enrolment.create',
    'enrolment.reactivate',
    'enrolment.withdraw',
    'enrolment.remove',
    'certificate.issue',
    'setting.update',
    'audit.search',
    'certificate.revoke',
    'consent.read',
    'incident.open',
    'incident.close')),
  object_type   text CHECK (object_type IN (
    'user', 'consent', 'role_grant', 'role', 'org', 'course', 'run', 'upload',
    'question_bank', 'enrolment', 'certificate', 'setting')),
  object_id     uuid,
  client_ip     inet,
  request_id    text,
  detail        jsonb NOT NULL DEFAULT '{}',
  org_id        uuid REFERENCES org (id),
  run_id        uuid REFERENCES run (id),
  created_at    timestamptz NOT NULL DEFAULT now(),
  CHECK ((object_type IS NULL) = (object_id IS NULL)),
  PRIMARY KEY (id, occurred_at)
) PARTITION BY RANGE (occurred_at);
CREATE INDEX audit_event_occurred_at_idx ON audit_event (occurred_at DESC, id);
CREATE INDEX audit_event_actor_idx ON audit_event (actor_user_id, occurred_at DESC);
CREATE INDEX audit_event_object_idx ON audit_event (object_id, occurred_at DESC);
CREATE INDEX audit_event_org_idx ON audit_event (org_id, occurred_at DESC);
CREATE INDEX audit_event_run_idx ON audit_event (run_id, occurred_at DESC);

CREATE TRIGGER audit_event_append_only BEFORE UPDATE OR DELETE ON audit_event
  FOR EACH ROW EXECUTE FUNCTION forbid_change();
CREATE TRIGGER audit_event_no_truncate BEFORE TRUNCATE ON audit_event
  FOR EACH STATEMENT EXECUTE FUNCTION forbid_change();
REVOKE UPDATE, DELETE ON audit_event FROM commons_app;

-- One partition per month in IST, so that retention can drop a whole month.
-- The default partition only catches rows if nobody made the month in time.
CREATE TABLE audit_event_default PARTITION OF audit_event DEFAULT;
REVOKE UPDATE, DELETE ON audit_event_default FROM commons_app;

-- Runs as the owner, because the application may not create tables.
CREATE FUNCTION audit_event_ensure_partitions(months_ahead int DEFAULT 12)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, public SET timezone = 'Asia/Kolkata' AS $$
DECLARE
  month timestamptz;
  part  text;
BEGIN
  FOR i IN 0 .. months_ahead LOOP
    month := date_trunc('month', now()) + make_interval(months => i);
    part := 'audit_event_' || to_char(month, 'YYYY_MM');
    IF to_regclass('public.' || part) IS NULL THEN
      EXECUTE format('CREATE TABLE public.%I PARTITION OF public.audit_event FOR VALUES FROM (%L) TO (%L)',
                     part, month, month + interval '1 month');
      EXECUTE format('REVOKE UPDATE, DELETE ON public.%I FROM commons_app', part);
    END IF;
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION audit_event_ensure_partitions(int) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION audit_event_ensure_partitions(int) TO commons_app;
SELECT audit_event_ensure_partitions();

CREATE TABLE platform_setting (
  id         uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  key        text NOT NULL UNIQUE,
  value      jsonb NOT NULL,
  updated_by uuid REFERENCES app_user (id),  -- null for seeded values
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE TRIGGER platform_setting_updated_at BEFORE UPDATE ON platform_setting
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- A null response_status means the first request is still running.
CREATE TABLE idempotency_key (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id          uuid NOT NULL REFERENCES app_user (id),
  key              uuid NOT NULL,
  request_sha256   text NOT NULL,
  response_status  int,
  response_headers jsonb,
  response_body    jsonb,
  expires_at       timestamptz NOT NULL DEFAULT now() + interval '24 hours',
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now(),
  UNIQUE (user_id, key)
);
CREATE INDEX idempotency_key_expires_at_idx ON idempotency_key (expires_at);
CREATE TRIGGER idempotency_key_updated_at BEFORE UPDATE ON idempotency_key
  FOR EACH ROW EXECUTE FUNCTION set_updated_at();

-- The hourly cleanup. Uploads and jobs are kept for 30 days (data-model.md).
CREATE FUNCTION cleanup_expired() RETURNS void LANGUAGE sql AS $$
  DELETE FROM idempotency_key WHERE expires_at < now();
  DELETE FROM job WHERE status IN ('succeeded', 'failed') AND finished_at < now() - interval '30 days';
  DELETE FROM upload u WHERE u.created_at < now() - interval '30 days'
    AND NOT EXISTS (SELECT 1 FROM job j WHERE j.upload_id = u.id AND j.status IN ('queued', 'processing'));
$$;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION cleanup_expired();
DROP TABLE idempotency_key;
DROP TABLE platform_setting;
DROP TABLE audit_event;
DROP FUNCTION audit_event_ensure_partitions(int);
