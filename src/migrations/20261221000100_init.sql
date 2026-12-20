-- Content, versions, searchable units, the vector index and audit events.
-- Needs the pgvector extension.

-- migrate:up
SET LOCAL lock_timeout = '5s';

CREATE EXTENSION IF NOT EXISTS vector;

CREATE TABLE users (
  sub          text PRIMARY KEY,
  display_name text NOT NULL,
  suspended_at timestamptz
);

CREATE TABLE content_items (
  content_id       text PRIMARY KEY,
  owner_id         text NOT NULL REFERENCES users (sub),
  title            text NOT NULL,
  mime_type        text NOT NULL,
  current_version  int  NOT NULL DEFAULT 1,
  status           text NOT NULL DEFAULT 'uploaded'
                   CHECK (status IN ('uploaded', 'processing', 'ready', 'published',
                                     'locked', 'failed', 'quarantined', 'removed')),
  visibility       text NOT NULL,
  protection_tier  text NOT NULL DEFAULT 'B' CHECK (protection_tier IN ('A', 'B', 'C')),
  processing_stage text,
  error            text,
  created_at       timestamptz NOT NULL DEFAULT now(),
  updated_at       timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE content_versions (
  content_id text   NOT NULL REFERENCES content_items (content_id) ON DELETE CASCADE,
  version    int    NOT NULL,
  s3_raw_key text   NOT NULL,
  sha256     text   NOT NULL,
  size_bytes bigint NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (content_id, version)
);

CREATE TABLE searchable_units (
  su_id        text PRIMARY KEY,
  content_id   text  NOT NULL,
  version      int   NOT NULL,
  modality     text  NOT NULL,
  anchor       jsonb NOT NULL,
  s3_key       text  NOT NULL,
  generated_by jsonb NOT NULL,
  created_at   timestamptz NOT NULL DEFAULT now(),
  FOREIGN KEY (content_id, version)
    REFERENCES content_versions (content_id, version) ON DELETE CASCADE
);

-- chunk_id is {su_id}:{n}. The embedding size is that of the embedding model.
-- status, visibility and owner_id copy the content item, so that search can
-- filter without a join. The application keeps them in step.
CREATE TABLE vsus (
  chunk_id                text PRIMARY KEY,
  su_id                   text REFERENCES searchable_units (su_id) ON DELETE CASCADE,
  content_id              text  NOT NULL,
  version                 int   NOT NULL,
  chunk_kind              text  NOT NULL CHECK (chunk_kind IN ('chunk', 'summary')),
  anchor                  jsonb NOT NULL,
  chunk_text              text  NOT NULL,
  tsv                     tsvector GENERATED ALWAYS AS (to_tsvector('english', chunk_text)) STORED,
  embedding               vector(1024) NOT NULL,
  status                  text  NOT NULL
                          CHECK (status IN ('uploaded', 'processing', 'ready', 'published',
                                            'locked', 'failed', 'quarantined', 'removed', 'retired')),
  visibility              text  NOT NULL,
  owner_id                text  NOT NULL REFERENCES users (sub),
  embedding_model_id      text  NOT NULL,
  embedding_model_version text  NOT NULL,
  FOREIGN KEY (content_id, version)
    REFERENCES content_versions (content_id, version) ON DELETE CASCADE
);

CREATE INDEX vsus_embedding_hnsw ON vsus USING hnsw (embedding vector_cosine_ops);
CREATE INDEX vsus_tsv_gin ON vsus USING gin (tsv);
CREATE INDEX vsus_filter ON vsus (status, visibility);
CREATE INDEX vsus_content ON vsus (content_id, version);

CREATE TABLE audit_events (
  event_id    bigserial PRIMARY KEY,
  actor_sub   text NOT NULL REFERENCES users (sub),
  action      text NOT NULL,
  target_type text NOT NULL,
  target_id   text NOT NULL,
  reason      text,
  before      jsonb,
  after       jsonb,
  at          timestamptz NOT NULL DEFAULT now()
);

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP TABLE audit_events;
DROP TABLE vsus;
DROP TABLE searchable_units;
DROP TABLE content_versions;
DROP TABLE content_items;
DROP TABLE users;
DROP EXTENSION vector;
