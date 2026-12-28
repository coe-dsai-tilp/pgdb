-- Passages: the sentences of a chunk, each with its own vector, so that a snippet
-- shows what matched. The two search functions also search in one Run only, and
-- give at most 3 places of one item. See docs/search/data-model.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- One sentence of a chunk, or a piece of a long one. Only snippets are taken from
-- here. The chunks decide what is found. A passage is never changed.
CREATE TABLE search_passage (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  -- Derived data, erased with its chunk.
  search_chunk_id uuid NOT NULL REFERENCES search_chunk (id) ON DELETE CASCADE,
  passage_no      integer NOT NULL CHECK (passage_no >= 0),
  -- Shown whole as a snippet, so never longer than one.
  passage_text    text NOT NULL CHECK (char_length(passage_text) BETWEEN 1 AND 200),
  -- Made by the model of the chunk's index.
  embedding       vector(1024) NOT NULL,
  meta            jsonb NOT NULL DEFAULT '{}' CHECK (jsonb_typeof(meta) = 'object'),
  created_at      timestamptz NOT NULL DEFAULT now(),
  -- Also finds the passages of a chunk. The vectors need no index, because only
  -- those of one chunk are compared.
  UNIQUE (search_chunk_id, passage_no)
);

CREATE INDEX search_passage_meta_idx ON search_passage USING gin (meta);
CREATE TRIGGER search_passage_no_update BEFORE UPDATE ON search_passage
  FOR EACH ROW EXECUTE FUNCTION forbid_change();

GRANT SELECT, INSERT, DELETE ON search_passage TO search_worker;

-- Dropped and made again, because a second function with one more parameter would
-- make a call with 4 arguments ambiguous. Such calls keep working.
DROP FUNCTION search_by_keyword(text, text, text, integer);
DROP FUNCTION search_by_vector(vector, text, text, integer);

-- Loads pgvector in this session. Without it, a role that is not a superuser may
-- not name the setting hnsw.iterative_scan below.
DO $$ BEGIN PERFORM '[1]'::vector; END $$;

-- Search by meaning. p_query is the vector of the query, made by the model
-- named. Only finished indexes are searched. rev_no lets the service check the
-- Run with Core before it answers.
-- In all Runs, the nearest chunks come from the HNSW index, ten times as many as
-- asked for, so that enough are left after the best 3 of each item are kept. In
-- one Run (p_run_id), every chunk of it is compared. The HNSW index would give up
-- before it reaches a Run whose chunks are far from the query.
-- "IS TRUE" keeps the access filter from becoming a join. As a filter, the
-- readable items are read once and each chunk is looked up among them. As a join,
-- every chunk may be compared with every readable item.
-- The planner does not count the cost of reading vectors, which are stored outside
-- the table, so it would sort all chunks of a large table. random_page_cost turns
-- it to the index there. A small table is still compared in full.
-- The snippet is the passage nearest to the query, or the start of a chunk that
-- has no passages. It is capped, so search never hands out the full text.
CREATE FUNCTION search_by_vector(p_query vector, p_model_id text,
                                 p_model_version text, p_limit integer DEFAULT 20,
                                 p_run_id uuid DEFAULT NULL)
RETURNS TABLE (chunk_id uuid, run_id uuid, rev_no integer, item_id text, anchor jsonb,
               snippet text, distance double precision)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
SET hnsw.iterative_scan = 'relaxed_order'
SET random_page_cost = 1.1
AS $$
  WITH near AS MATERIALIZED (
    (SELECT c.id, c.search_item_id, c.embedding <=> p_query AS distance
       FROM search_chunk c
      WHERE p_run_id IS NULL
        AND (c.search_index_id IN (SELECT x.id FROM search_index x
                                    WHERE x.status = 'succeeded'
                                      AND x.embedding_model_id = p_model_id
                                      AND x.embedding_model_version = p_model_version)) IS TRUE
        AND (c.search_item_id IN (SELECT search_item_id FROM search_readable_items())) IS TRUE
      ORDER BY c.embedding <=> p_query
      LIMIT 10 * least(p_limit, 300))
    UNION ALL
    (SELECT c.id, c.search_item_id, c.embedding <=> p_query
       FROM search_index x
       JOIN search_chunk c ON c.search_index_id = x.id
      WHERE x.run_id = p_run_id
        AND x.status = 'succeeded'
        AND x.embedding_model_id = p_model_id
        AND x.embedding_model_version = p_model_version
        AND (c.search_item_id IN (SELECT search_item_id FROM search_readable_items())) IS TRUE)
  ), best AS MATERIALIZED (
    SELECT n.id, n.distance
      FROM (SELECT near.id, near.distance,
                   row_number() OVER (PARTITION BY near.search_item_id
                                      ORDER BY near.distance, near.id) AS place
              FROM near) AS n
     WHERE n.place <= 3
     ORDER BY n.distance, n.id
     LIMIT least(p_limit, 300)
  )
  SELECT c.id, c.run_id, c.rev_no, i.item_id, c.anchor,
         coalesce((SELECT p.passage_text FROM search_passage p
                    WHERE p.search_chunk_id = c.id
                    ORDER BY p.embedding <=> p_query, p.passage_no
                    LIMIT 1),
                  left(c.chunk_text, 200)),
         b.distance
    FROM best b
    JOIN search_chunk c ON c.id = b.id
    JOIN search_item i  ON i.id = c.search_item_id
   ORDER BY b.distance, b.id
$$;

-- Search by keyword, for exact terms such as names, codes and formulas. The
-- query is read once in each language in use, so that the keyword index serves
-- it, and matches only chunks in that language. The best 3 matches of each item
-- are kept. The snippet is the passage with the most different words of the
-- query, or the start of a chunk that has no passages.
CREATE FUNCTION search_by_keyword(p_query text, p_model_id text,
                                  p_model_version text, p_limit integer DEFAULT 20,
                                  p_run_id uuid DEFAULT NULL)
RETURNS TABLE (chunk_id uuid, run_id uuid, rev_no integer, item_id text, anchor jsonb,
               snippet text, rank real)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  -- querytree() leaves out the words after a minus. Its text also reads as a
  -- tsvector, which gives the words. The operators in it match no word.
  WITH q AS MATERIALIZED (
    SELECT t.ts_config, t.query, tsvector_to_array(querytree(t.query)::tsvector) AS words
      FROM (SELECT l.ts_config, websearch_to_tsquery(l.ts_config, p_query) AS query
              FROM (SELECT DISTINCT x.ts_config FROM search_index x
                     WHERE x.status = 'succeeded'
                       AND x.embedding_model_id = p_model_id
                       AND x.embedding_model_version = p_model_version
                       AND (p_run_id IS NULL OR x.run_id = p_run_id)) AS l) AS t
  ), best AS MATERIALIZED (
    SELECT n.id, n.words, n.rank
      FROM (SELECT m.id, m.words, m.rank,
                   row_number() OVER (PARTITION BY m.search_item_id
                                      ORDER BY m.rank DESC, m.id) AS place
              FROM (SELECT c.id, c.search_item_id, q.words, ts_rank(c.tsv, q.query) AS rank
                      FROM q
                      JOIN search_chunk c ON c.ts_config = q.ts_config AND c.tsv @@ q.query
                      JOIN search_index x ON x.id = c.search_index_id
                     WHERE x.status = 'succeeded'
                       AND x.embedding_model_id = p_model_id
                       AND x.embedding_model_version = p_model_version
                       AND (p_run_id IS NULL OR c.run_id = p_run_id)
                       AND (c.search_item_id IN (SELECT search_item_id FROM search_readable_items())) IS TRUE
                   ) AS m) AS n
     WHERE n.place <= 3
     ORDER BY n.rank DESC, n.id
     LIMIT least(p_limit, 300)
  )
  SELECT c.id, c.run_id, c.rev_no, i.item_id, c.anchor,
         coalesce((SELECT p.passage_text FROM search_passage p
                    WHERE p.search_chunk_id = c.id
                    ORDER BY (SELECT count(*)
                                FROM unnest(tsvector_to_array(to_tsvector(c.ts_config, p.passage_text))) AS w
                               WHERE w = ANY (b.words)) DESC,
                             p.passage_no
                    LIMIT 1),
                  left(c.chunk_text, 200)),
         b.rank
    FROM best b
    JOIN search_chunk c ON c.id = b.id
    JOIN search_item i  ON i.id = c.search_item_id
   ORDER BY b.rank DESC, b.id
$$;

REVOKE EXECUTE ON FUNCTION search_by_vector(vector, text, text, integer, uuid) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION search_by_keyword(text, text, text, integer, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION search_by_vector(vector, text, text, integer, uuid) TO search_app;
GRANT EXECUTE ON FUNCTION search_by_keyword(text, text, text, integer, uuid) TO search_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION search_by_keyword(text, text, text, integer, uuid);
DROP FUNCTION search_by_vector(vector, text, text, integer, uuid);
DROP TABLE search_passage;

-- Loads pgvector in this session. Without it, a role that is not a superuser may
-- not name the setting hnsw.iterative_scan below.
DO $$ BEGIN PERFORM '[1]'::vector; END $$;

-- Search by meaning. p_query is the vector of the query, made by the model
-- named. Only finished indexes are searched. Snippets are capped, so search
-- never hands out the full text. rev_no lets the service check the Run with
-- Core before it answers. The scan may give rows slightly out of order, so they
-- are sorted again. The "+ 0" stops the planner from skipping that sort.
CREATE FUNCTION search_by_vector(p_query vector, p_model_id text,
                                 p_model_version text, p_limit integer DEFAULT 20)
RETURNS TABLE (chunk_id uuid, run_id uuid, rev_no integer, item_id text, anchor jsonb,
               snippet text, distance double precision)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
SET hnsw.iterative_scan = 'relaxed_order'
AS $$
  WITH hit AS MATERIALIZED (
    SELECT c.id, c.run_id, c.rev_no, i.item_id, c.anchor,
           left(c.chunk_text, 200) AS snippet, c.embedding <=> p_query AS distance
      FROM search_chunk c
      JOIN search_index x ON x.id = c.search_index_id
      JOIN search_item i  ON i.id = c.search_item_id
     WHERE x.status = 'succeeded'
       AND x.embedding_model_id = p_model_id
       AND x.embedding_model_version = p_model_version
       AND c.search_item_id IN (SELECT search_item_id FROM search_readable_items())
     ORDER BY c.embedding <=> p_query
     LIMIT least(p_limit, 100)
  )
  SELECT * FROM hit ORDER BY hit.distance + 0
$$;

-- Search by keyword, for exact terms such as names, codes and formulas. The
-- query is read once in each language in use, so that the keyword index serves
-- it, and matches only chunks in that language.
CREATE FUNCTION search_by_keyword(p_query text, p_model_id text,
                                  p_model_version text, p_limit integer DEFAULT 20)
RETURNS TABLE (chunk_id uuid, run_id uuid, rev_no integer, item_id text, anchor jsonb,
               snippet text, rank real)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  WITH q AS MATERIALIZED (
    SELECT l.ts_config, websearch_to_tsquery(l.ts_config, p_query) AS query
      FROM (SELECT DISTINCT x.ts_config FROM search_index x
             WHERE x.status = 'succeeded'
               AND x.embedding_model_id = p_model_id
               AND x.embedding_model_version = p_model_version) AS l
  )
  SELECT c.id, c.run_id, c.rev_no, i.item_id, c.anchor, left(c.chunk_text, 200),
         ts_rank(c.tsv, q.query)
    FROM q
    JOIN search_chunk c ON c.ts_config = q.ts_config AND c.tsv @@ q.query
    JOIN search_index x ON x.id = c.search_index_id
    JOIN search_item i  ON i.id = c.search_item_id
   WHERE x.status = 'succeeded'
     AND x.embedding_model_id = p_model_id
     AND x.embedding_model_version = p_model_version
     AND c.search_item_id IN (SELECT search_item_id FROM search_readable_items())
   ORDER BY 7 DESC
   LIMIT least(p_limit, 100)
$$;

REVOKE EXECUTE ON FUNCTION search_by_vector(vector, text, text, integer) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION search_by_keyword(text, text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION search_by_vector(vector, text, text, integer) TO search_app;
GRANT EXECUTE ON FUNCTION search_by_keyword(text, text, text, integer) TO search_app;
