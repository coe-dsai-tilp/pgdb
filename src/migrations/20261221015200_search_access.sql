-- Who may find what. Search returns an item only to someone who may read it,
-- by the decision table in commons docs/api.md (flow 3, rows 1 to 13). The
-- check is here, in the database, so no caller can widen it.

-- migrate:up
SET LOCAL lock_timeout = '5s';

-- Does the User hold the permission on the Run, through a grant valid now at
-- the Run, its Course, its Org or the platform? Anonymous and inactive Users
-- hold nothing. A stand-in for Core's access_check(), which commons has not
-- built yet. Replace it when Core has it.
CREATE FUNCTION search_has_permission(p_user uuid, p_permission text, p_run uuid)
RETURNS boolean LANGUAGE sql STABLE AS $$
  SELECT p_user IS NOT NULL AND EXISTS (
    SELECT 1
      FROM run r
      JOIN app_user u   ON u.id = p_user AND u.status = 'active'
      JOIN role_grant g ON g.user_id = u.id
      JOIN role ro      ON ro.id = g.role_id
     WHERE r.id = p_run
       AND ro.permissions ? p_permission
       AND g.valid_from <= now()
       AND (g.valid_to IS NULL OR now() < g.valid_to)
       AND (g.scope_type = 'platform'
         OR (g.scope_type = 'run'    AND g.scope_id = r.id)
         OR (g.scope_type = 'course' AND g.scope_id = r.course_id)
         OR (g.scope_type = 'org'    AND g.scope_id = r.org_id))
  )
$$;

-- The Runs the User can see, at their current revision, with what the User
-- holds on each. A draft, submitted or suspended Run is seen only by holders
-- of run.write, run.approve or run.takedown.
CREATE FUNCTION search_run_access(p_user uuid)
RETURNS TABLE (run_id uuid, rev_no integer, starts_at timestamptz, access_mode text,
               access_audience text, staff boolean, enrolled boolean,
               can_read boolean, can_preview boolean)
LANGUAGE sql STABLE AS $$
  SELECT r.id, r.current_rev, r.starts_at, r.access_mode, r.access_audience,
         s.staff,
         search_has_permission(p_user, 'content.read_enrolled', r.id),
         search_has_permission(p_user, 'content.read', r.id),
         search_has_permission(p_user, 'preview.read', r.id)
    FROM run r
   CROSS JOIN LATERAL (
     SELECT search_has_permission(p_user, 'run.write', r.id)
         OR search_has_permission(p_user, 'run.approve', r.id) AS staff
   ) AS s
   WHERE r.current_rev IS NOT NULL
     AND (r.status NOT IN ('draft', 'submitted', 'suspended')
          OR s.staff
          OR search_has_permission(p_user, 'run.takedown', r.id))
$$;

-- The items of current revisions that the User may read. Rows follow the
-- decision table. The first that matches decides. An item with no start of
-- its own starts with the Run, and a Run with no start is open _(assumed)_.
CREATE FUNCTION search_readable_items(p_user uuid)
RETURNS TABLE (search_item_id uuid)
LANGUAGE sql STABLE AS $$
  SELECT i.id
    FROM search_run_access(p_user) AS a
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

-- Search by meaning. p_query is the vector of the query, made by the model
-- named. Only finished indexes are searched. Snippets are capped, so search
-- never hands out the full text.
CREATE FUNCTION search_by_vector(p_user uuid, p_query vector, p_model_id text,
                                 p_model_version text, p_limit integer DEFAULT 20)
RETURNS TABLE (chunk_id uuid, run_id uuid, item_id text, anchor jsonb, snippet text,
               distance double precision)
LANGUAGE sql STABLE
SET hnsw.iterative_scan = 'relaxed_order'
AS $$
  SELECT c.id, c.run_id, i.item_id, c.anchor, left(c.chunk_text, 200),
         c.embedding <=> p_query
    FROM search_chunk c
    JOIN search_index x ON x.id = c.search_index_id
    JOIN search_item i  ON i.id = c.search_item_id
   WHERE x.status = 'succeeded'
     AND x.embedding_model_id = p_model_id
     AND x.embedding_model_version = p_model_version
     AND c.search_item_id IN (SELECT search_item_id FROM search_readable_items(p_user))
   ORDER BY c.embedding <=> p_query
   LIMIT least(p_limit, 100)
$$;

-- Search by keyword, for exact terms such as names, codes and formulas. The
-- query is read in each chunk's own language.
CREATE FUNCTION search_by_keyword(p_user uuid, p_query text, p_model_id text,
                                  p_model_version text, p_limit integer DEFAULT 20)
RETURNS TABLE (chunk_id uuid, run_id uuid, item_id text, anchor jsonb, snippet text,
               rank real)
LANGUAGE sql STABLE AS $$
  SELECT c.id, c.run_id, i.item_id, c.anchor, left(c.chunk_text, 200),
         ts_rank(c.tsv, websearch_to_tsquery(c.ts_config, p_query))
    FROM search_chunk c
    JOIN search_index x ON x.id = c.search_index_id
    JOIN search_item i  ON i.id = c.search_item_id
   WHERE x.status = 'succeeded'
     AND x.embedding_model_id = p_model_id
     AND x.embedding_model_version = p_model_version
     AND c.tsv @@ websearch_to_tsquery(c.ts_config, p_query)
     AND c.search_item_id IN (SELECT search_item_id FROM search_readable_items(p_user))
   ORDER BY 6 DESC
   LIMIT least(p_limit, 100)
$$;

-- migrate:down
SET LOCAL lock_timeout = '5s';

DROP FUNCTION search_by_keyword(uuid, text, text, text, integer);
DROP FUNCTION search_by_vector(uuid, vector, text, text, integer);
DROP FUNCTION search_readable_items(uuid);
DROP FUNCTION search_run_access(uuid);
DROP FUNCTION search_has_permission(uuid, text, uuid);
