-- Who may find what. Search returns an item only to someone who may read it,
-- by the decision table in commons docs/api.md (flow 3, rows 1 to 13). The
-- caller's permissions come from Core, for one transaction at a time.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- What Core says the caller may do. The service sets search.grants with
-- set_config(name, value, true) at the start of every transaction, to a JSON
-- array of {"permission", "scope_type", "scope_id"}, as the forum does. A
-- platform grant has no scope_id. Unset means no permissions, as for someone
-- signed out, who finds public items only.
CREATE FUNCTION search_grants()
RETURNS TABLE (permission text, scope_type text, scope_id uuid)
LANGUAGE sql STABLE AS $$
  SELECT g.permission, g.scope_type, g.scope_id
    FROM jsonb_to_recordset(
           coalesce(nullif(current_setting('search.grants', true), '')::jsonb, '[]'::jsonb)
         ) AS g(permission text, scope_type text, scope_id uuid)
$$;

-- The Runs the caller can see, at their current revision, with what the caller
-- holds on each. The statuses named are the ones anyone can see. Any other, new
-- ones in Core included, is seen only by holders of run.write, run.approve or
-- run.takedown.
CREATE FUNCTION search_run_access()
RETURNS TABLE (run_id uuid, rev_no integer, starts_at timestamptz, access_mode text,
               access_audience text, staff boolean, enrolled boolean,
               can_read boolean, can_preview boolean)
LANGUAGE sql STABLE AS $$
  WITH g AS MATERIALIZED (SELECT * FROM search_grants())
  SELECT r.run_id, r.current_rev, r.starts_at, r.access_mode, r.access_audience,
         h.staff, h.enrolled, h.can_read, h.can_preview
    FROM search_run r
   CROSS JOIN LATERAL (
     SELECT coalesce(bool_or(g.permission IN ('run.write', 'run.approve')), false) AS staff,
            coalesce(bool_or(g.permission = 'run.takedown'), false)                AS takedown,
            coalesce(bool_or(g.permission = 'content.read_enrolled'), false)       AS enrolled,
            coalesce(bool_or(g.permission = 'content.read'), false)                AS can_read,
            coalesce(bool_or(g.permission = 'preview.read'), false)                AS can_preview
       FROM g
      WHERE g.scope_type = 'platform'
         OR (g.scope_type = 'run'    AND g.scope_id = r.run_id)
         OR (g.scope_type = 'course' AND g.scope_id = r.course_id)
         OR (g.scope_type = 'org'    AND g.scope_id = r.org_id)
   ) AS h
   WHERE r.current_rev IS NOT NULL
     AND (r.status IN ('scheduled', 'enrolling', 'running', 'closed', 'archived')
          OR h.staff OR h.takedown)
$$;

-- The items of current revisions that the caller may read. Rows follow the
-- decision table. The first that matches decides. An item with no start of
-- its own starts with the Run, and a Run with no start is open _(assumed)_.
CREATE FUNCTION search_readable_items()
RETURNS TABLE (search_item_id uuid)
LANGUAGE sql STABLE AS $$
  SELECT i.id
    FROM search_run_access() AS a
    JOIN search_item i ON i.run_id = a.run_id AND i.rev_no = a.rev_no
   WHERE CASE
     WHEN a.staff THEN true                                                -- row 2
     WHEN i.hidden THEN false                                              -- row 3
     WHEN i.teaser THEN true                                               -- row 4
     WHEN a.enrolled                                                       -- rows 5, 6
       THEN coalesce(i.starts_at, a.starts_at, '-infinity') <= now()
     WHEN a.access_mode = 'open' AND a.access_audience = 'all' THEN true   -- row 7
     WHEN a.access_mode = 'preview' AND a.access_audience = 'all'          -- row 8
       AND i.preview THEN true
     WHEN a.can_read AND a.access_mode = 'open'                            -- rows 9, 11
       AND a.access_audience = 'run_auditor'
       THEN coalesce(i.starts_at, a.starts_at, '-infinity') <= now()
     WHEN a.can_preview AND a.access_mode = 'preview'                      -- rows 10, 11
       AND a.access_audience = 'run_auditor' AND i.preview
       THEN coalesce(i.starts_at, a.starts_at, '-infinity') <= now()
     ELSE false                                                            -- rows 12, 13
   END
$$;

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

-- The API's role calls the two search functions and nothing else. It cannot
-- read a table, so a forgotten filter cannot leak text. The database trusts
-- search.grants, so this does not protect against a service that sets false
-- permissions.
REVOKE EXECUTE ON FUNCTION search_grants() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION search_run_access() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION search_readable_items() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION search_by_vector(vector, text, text, integer) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION search_by_keyword(text, text, text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION search_by_vector(vector, text, text, integer) TO search_app;
GRANT EXECUTE ON FUNCTION search_by_keyword(text, text, text, integer) TO search_app;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION search_by_keyword(text, text, text, integer);
DROP FUNCTION search_by_vector(vector, text, text, integer);
DROP FUNCTION search_readable_items();
DROP FUNCTION search_run_access();
DROP FUNCTION search_grants();
