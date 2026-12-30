-- The two search functions again. By vector, a caller who may read little finds all
-- of it. By keyword, the snippet is right for a query such as "signal or -tree".
-- See docs/search/data-model.md.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Loads pgvector in this session. Without it, a role that is not a superuser may
-- not name the setting hnsw.iterative_scan below.
DO $$ BEGIN PERFORM '[1]'::vector; END $$;

-- Search by meaning. p_query is the vector of the query, made by the model
-- named. Only finished indexes are searched. rev_no lets the service check the
-- Run with Core before it answers.
-- In all Runs, the nearest chunks come from the HNSW index, ten times as many as
-- asked for, so that enough are left after the best 3 of each item are kept. The
-- index gives up before it reaches chunks that are far from the query. So it is not
-- used in one Run (p_run_id), nor for a caller who may read at most 10,000 chunks:
-- all of those are compared. Only the index may give equal chunks in another order.
-- "IS TRUE" keeps the access filter from becoming a join. As a filter, the
-- readable items are read once and each chunk is looked up among them. As a join,
-- every chunk may be compared with every readable item.
-- The planner does not count the cost of reading vectors, which are stored outside
-- the table, so it would sort all chunks of a large table. random_page_cost turns
-- it to the index there. A small table is still compared in full.
-- The snippet is the passage nearest to the query, or the start of a chunk that
-- has no passages. It is capped, so search never hands out the full text.
CREATE OR REPLACE FUNCTION search_by_vector(p_query vector, p_model_id text,
                                 p_model_version text, p_limit integer DEFAULT 20,
                                 p_run_id uuid DEFAULT NULL)
RETURNS TABLE (chunk_id uuid, run_id uuid, rev_no integer, item_id text, anchor jsonb,
               snippet text, distance double precision)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
SET hnsw.iterative_scan = 'relaxed_order'
SET random_page_cost = 1.1
AS $$
  WITH readable AS MATERIALIZED (
    SELECT search_item_id FROM search_readable_items()
  ), few AS MATERIALIZED (
    -- Stops counting at one more than the most.
    SELECT count(*) <= 10000 AS yes
      FROM (SELECT FROM readable r JOIN search_chunk c ON c.search_item_id = r.search_item_id
             WHERE p_run_id IS NULL
             LIMIT 10001) AS s
  ), near AS MATERIALIZED (
    (SELECT c.id, c.search_item_id, c.embedding <=> p_query AS distance
       FROM search_chunk c
      WHERE p_run_id IS NULL
        AND NOT (SELECT yes FROM few)
        AND (c.search_index_id IN (SELECT x.id FROM search_index x
                                    WHERE x.status = 'succeeded'
                                      AND x.embedding_model_id = p_model_id
                                      AND x.embedding_model_version = p_model_version)) IS TRUE
        AND (c.search_item_id IN (SELECT search_item_id FROM readable)) IS TRUE
      ORDER BY c.embedding <=> p_query
      LIMIT 10 * least(p_limit, 300))
    UNION ALL
    (SELECT c.id, c.search_item_id, c.embedding <=> p_query
       FROM readable r
       JOIN search_chunk c ON c.search_item_id = r.search_item_id
       JOIN search_index x ON x.id = c.search_index_id
      WHERE p_run_id IS NULL
        AND (SELECT yes FROM few)
        AND x.status = 'succeeded'
        AND x.embedding_model_id = p_model_id
        AND x.embedding_model_version = p_model_version)
    UNION ALL
    (SELECT c.id, c.search_item_id, c.embedding <=> p_query
       FROM search_index x
       JOIN search_chunk c ON c.search_index_id = x.id
      WHERE x.run_id = p_run_id
        AND x.status = 'succeeded'
        AND x.embedding_model_id = p_model_id
        AND x.embedding_model_version = p_model_version
        AND (c.search_item_id IN (SELECT search_item_id FROM readable)) IS TRUE)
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
CREATE OR REPLACE FUNCTION search_by_keyword(p_query text, p_model_id text,
                                  p_model_version text, p_limit integer DEFAULT 20,
                                  p_run_id uuid DEFAULT NULL)
RETURNS TABLE (chunk_id uuid, run_id uuid, rev_no integer, item_id text, anchor jsonb,
               snippet text, rank real)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  -- The words of the query, without those after a minus: a word, or words in quotes
  -- joined by <->. What is left also reads as a tsvector, which gives the words. The
  -- operators in it match no word. querytree() would not do: it gives no word at all
  -- for "signal or -tree".
  WITH q AS MATERIALIZED (
    SELECT t.ts_config, t.query, tsvector_to_array(regexp_replace(t.query::text,
             $re$!(?:'(?:[^'\\]|''|\\\\)*'|\( '(?:[^'\\]|''|\\\\)*'(?: <(?:-|\d+)> '(?:[^'\\]|''|\\\\)*')* \))$re$, '', 'g')::tsvector) AS words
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

-- migrate:down
SET LOCAL lock_timeout = '5s';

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
CREATE OR REPLACE FUNCTION search_by_vector(p_query vector, p_model_id text,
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
CREATE OR REPLACE FUNCTION search_by_keyword(p_query text, p_model_id text,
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
