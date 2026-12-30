\restrict dbmate

-- Dumped from database version 18.0
-- Dumped by pg_dump version 18.0

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: vector; Type: EXTENSION; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA public;


--
-- Name: EXTENSION vector; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON EXTENSION vector IS 'vector data type and ivfflat and hnsw access methods';


--
-- Name: forbid_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.forbid_change() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  RAISE EXCEPTION '% rows never change', TG_TABLE_NAME USING ERRCODE = '23514';
END $$;


--
-- Name: search_by_keyword(text, text, text, integer, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_by_keyword(p_query text, p_model_id text, p_model_version text, p_limit integer DEFAULT 20, p_run_id uuid DEFAULT NULL::uuid) RETURNS TABLE(chunk_id uuid, run_id uuid, rev_no integer, item_id text, anchor jsonb, snippet text, rank real)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $_$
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
$_$;


--
-- Name: search_by_vector(public.vector, text, text, integer, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_by_vector(p_query public.vector, p_model_id text, p_model_version text, p_limit integer DEFAULT 20, p_run_id uuid DEFAULT NULL::uuid) RETURNS TABLE(chunk_id uuid, run_id uuid, rev_no integer, item_id text, anchor jsonb, snippet text, distance double precision)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    SET "hnsw.iterative_scan" TO 'relaxed_order'
    SET random_page_cost TO '1.1'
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


--
-- Name: search_grants(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_grants() RETURNS TABLE(permission text, scope_type text, scope_id uuid)
    LANGUAGE sql STABLE
    AS $$
  SELECT g.permission, g.scope_type, g.scope_id
    FROM jsonb_to_recordset(
           coalesce(nullif(current_setting('search.grants', true), '')::jsonb, '[]'::jsonb)
         ) AS g(permission text, scope_type text, scope_id uuid)
$$;


--
-- Name: search_readable_items(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_readable_items() RETURNS TABLE(search_item_id uuid)
    LANGUAGE sql STABLE
    AS $$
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


--
-- Name: search_run_access(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_run_access() RETURNS TABLE(run_id uuid, rev_no integer, starts_at timestamp with time zone, access_mode text, access_audience text, staff boolean, enrolled boolean, can_read boolean, can_preview boolean)
    LANGUAGE sql STABLE
    AS $$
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


--
-- Name: search_run_put(uuid, uuid, uuid, text, text, text, timestamp with time zone, integer, timestamp with time zone); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.search_run_put(p_run uuid, p_course uuid, p_org uuid, p_status text, p_access_mode text, p_access_audience text, p_starts_at timestamp with time zone, p_current_rev integer, p_checked_at timestamp with time zone) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'pg_temp'
    AS $$
BEGIN
  -- A time in the future would block every later answer.
  IF p_checked_at > now() + interval '1 minute' THEN
    RAISE EXCEPTION 'checked_at is in the future' USING ERRCODE = '23514';
  END IF;
  INSERT INTO search_run AS r (run_id, course_id, org_id, status, access_mode,
                               access_audience, starts_at, current_rev, checked_at)
  VALUES (p_run, p_course, p_org, p_status, p_access_mode,
          p_access_audience, p_starts_at, p_current_rev, p_checked_at)
  ON CONFLICT (run_id) DO UPDATE
    SET course_id = excluded.course_id, org_id = excluded.org_id,
        status = excluded.status, access_mode = excluded.access_mode,
        access_audience = excluded.access_audience, starts_at = excluded.starts_at,
        current_rev = excluded.current_rev, checked_at = excluded.checked_at
    WHERE r.checked_at <= excluded.checked_at;
  RETURN FOUND;
END $$;


--
-- Name: set_updated_at(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END $$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version character varying NOT NULL
);


--
-- Name: search_chunk; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.search_chunk (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    search_index_id uuid NOT NULL,
    run_id uuid NOT NULL,
    rev_no integer NOT NULL,
    search_item_id uuid NOT NULL,
    search_unit_id uuid,
    chunk_no integer NOT NULL,
    chunk_kind text NOT NULL,
    anchor jsonb NOT NULL,
    context text DEFAULT ''::text NOT NULL,
    chunk_text text NOT NULL,
    ts_config regconfig DEFAULT 'english'::regconfig NOT NULL,
    tsv tsvector GENERATED ALWAYS AS (to_tsvector(ts_config, chunk_text)) STORED,
    embedding public.vector(1024) NOT NULL,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT search_chunk_anchor_check CHECK ((jsonb_typeof(anchor) = 'object'::text)),
    CONSTRAINT search_chunk_chunk_kind_check CHECK ((chunk_kind = ANY (ARRAY['chunk'::text, 'summary'::text]))),
    CONSTRAINT search_chunk_chunk_no_check CHECK ((chunk_no >= 0)),
    CONSTRAINT search_chunk_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT search_chunk_summary_has_no_unit CHECK (((chunk_kind = 'summary'::text) = (search_unit_id IS NULL)))
);


--
-- Name: search_index; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.search_index (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    run_id uuid NOT NULL,
    rev_no integer NOT NULL,
    embedding_model_id text NOT NULL,
    embedding_model_version text NOT NULL,
    ts_config regconfig DEFAULT 'english'::regconfig NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    problem jsonb,
    started_at timestamp with time zone,
    finished_at timestamp with time zone,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT search_index_finished_matches_status CHECK (((status = ANY (ARRAY['succeeded'::text, 'failed'::text])) = (finished_at IS NOT NULL))),
    CONSTRAINT search_index_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT search_index_rev_no_check CHECK ((rev_no >= 1)),
    CONSTRAINT search_index_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'processing'::text, 'succeeded'::text, 'failed'::text])))
);


--
-- Name: search_item; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.search_item (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    run_id uuid NOT NULL,
    rev_no integer NOT NULL,
    item_id text NOT NULL,
    title text DEFAULT ''::text NOT NULL,
    kind text NOT NULL,
    teaser boolean DEFAULT false NOT NULL,
    preview boolean DEFAULT false NOT NULL,
    hidden boolean DEFAULT false NOT NULL,
    starts_at timestamp with time zone,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT search_item_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT search_item_rev_no_check CHECK ((rev_no >= 1))
);


--
-- Name: search_passage; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.search_passage (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    search_chunk_id uuid NOT NULL,
    passage_no integer NOT NULL,
    passage_text text NOT NULL,
    embedding public.vector(1024) NOT NULL,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT search_passage_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT search_passage_passage_no_check CHECK ((passage_no >= 0)),
    CONSTRAINT search_passage_passage_text_check CHECK (((char_length(passage_text) >= 1) AND (char_length(passage_text) <= 200)))
);


--
-- Name: search_run; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.search_run (
    run_id uuid NOT NULL,
    course_id uuid NOT NULL,
    org_id uuid NOT NULL,
    status text NOT NULL,
    access_mode text NOT NULL,
    access_audience text,
    starts_at timestamp with time zone,
    current_rev integer,
    checked_at timestamp with time zone NOT NULL,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT search_run_current_rev_check CHECK ((current_rev >= 1)),
    CONSTRAINT search_run_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text))
);


--
-- Name: search_unit; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.search_unit (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    search_item_id uuid NOT NULL,
    unit_no integer NOT NULL,
    modality text NOT NULL,
    anchor jsonb NOT NULL,
    s3_key text NOT NULL,
    generated_by jsonb NOT NULL,
    meta jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT search_unit_anchor_check CHECK ((jsonb_typeof(anchor) = 'object'::text)),
    CONSTRAINT search_unit_generated_by_check CHECK ((jsonb_typeof(generated_by) = 'object'::text)),
    CONSTRAINT search_unit_meta_check CHECK ((jsonb_typeof(meta) = 'object'::text)),
    CONSTRAINT search_unit_modality_check CHECK ((modality = ANY (ARRAY['text'::text, 'pdf'::text, 'slides'::text, 'sheet'::text, 'image'::text, 'video'::text]))),
    CONSTRAINT search_unit_unit_no_check CHECK ((unit_no >= 0))
);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: search_chunk search_chunk_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_chunk
    ADD CONSTRAINT search_chunk_pkey PRIMARY KEY (id);


--
-- Name: search_chunk search_chunk_search_index_id_search_item_id_search_unit_id__key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_chunk
    ADD CONSTRAINT search_chunk_search_index_id_search_item_id_search_unit_id__key UNIQUE NULLS NOT DISTINCT (search_index_id, search_item_id, search_unit_id, chunk_no);


--
-- Name: search_index search_index_id_run_id_rev_no_ts_config_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_index
    ADD CONSTRAINT search_index_id_run_id_rev_no_ts_config_key UNIQUE (id, run_id, rev_no, ts_config);


--
-- Name: search_index search_index_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_index
    ADD CONSTRAINT search_index_pkey PRIMARY KEY (id);


--
-- Name: search_index search_index_run_id_rev_no_embedding_model_id_embedding_mod_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_index
    ADD CONSTRAINT search_index_run_id_rev_no_embedding_model_id_embedding_mod_key UNIQUE (run_id, rev_no, embedding_model_id, embedding_model_version);


--
-- Name: search_item search_item_id_run_id_rev_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_item
    ADD CONSTRAINT search_item_id_run_id_rev_no_key UNIQUE (id, run_id, rev_no);


--
-- Name: search_item search_item_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_item
    ADD CONSTRAINT search_item_pkey PRIMARY KEY (id);


--
-- Name: search_item search_item_run_id_rev_no_item_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_item
    ADD CONSTRAINT search_item_run_id_rev_no_item_id_key UNIQUE (run_id, rev_no, item_id);


--
-- Name: search_passage search_passage_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_passage
    ADD CONSTRAINT search_passage_pkey PRIMARY KEY (id);


--
-- Name: search_passage search_passage_search_chunk_id_passage_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_passage
    ADD CONSTRAINT search_passage_search_chunk_id_passage_no_key UNIQUE (search_chunk_id, passage_no);


--
-- Name: search_run search_run_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_run
    ADD CONSTRAINT search_run_pkey PRIMARY KEY (run_id);


--
-- Name: search_unit search_unit_id_search_item_id_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_unit
    ADD CONSTRAINT search_unit_id_search_item_id_key UNIQUE (id, search_item_id);


--
-- Name: search_unit search_unit_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_unit
    ADD CONSTRAINT search_unit_pkey PRIMARY KEY (id);


--
-- Name: search_unit search_unit_search_item_id_unit_no_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_unit
    ADD CONSTRAINT search_unit_search_item_id_unit_no_key UNIQUE (search_item_id, unit_no);


--
-- Name: search_chunk_embedding_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_chunk_embedding_idx ON public.search_chunk USING hnsw (embedding public.vector_cosine_ops);


--
-- Name: search_chunk_item_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_chunk_item_idx ON public.search_chunk USING btree (search_item_id);


--
-- Name: search_chunk_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_chunk_meta_idx ON public.search_chunk USING gin (meta);


--
-- Name: search_chunk_tsv_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_chunk_tsv_idx ON public.search_chunk USING gin (tsv);


--
-- Name: search_chunk_unit_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_chunk_unit_idx ON public.search_chunk USING btree (search_unit_id) WHERE (search_unit_id IS NOT NULL);


--
-- Name: search_index_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_index_meta_idx ON public.search_index USING gin (meta);


--
-- Name: search_item_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_item_meta_idx ON public.search_item USING gin (meta);


--
-- Name: search_passage_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_passage_meta_idx ON public.search_passage USING gin (meta);


--
-- Name: search_run_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_run_meta_idx ON public.search_run USING gin (meta);


--
-- Name: search_unit_meta_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX search_unit_meta_idx ON public.search_unit USING gin (meta);


--
-- Name: search_chunk search_chunk_no_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER search_chunk_no_update BEFORE UPDATE ON public.search_chunk FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: search_index search_index_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER search_index_set_updated_at BEFORE UPDATE ON public.search_index FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: search_item search_item_no_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER search_item_no_update BEFORE UPDATE ON public.search_item FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: search_passage search_passage_no_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER search_passage_no_update BEFORE UPDATE ON public.search_passage FOR EACH ROW EXECUTE FUNCTION public.forbid_change();


--
-- Name: search_run search_run_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER search_run_set_updated_at BEFORE UPDATE ON public.search_run FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: search_unit search_unit_set_updated_at; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER search_unit_set_updated_at BEFORE UPDATE ON public.search_unit FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();


--
-- Name: search_chunk search_chunk_search_index_id_run_id_rev_no_ts_config_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_chunk
    ADD CONSTRAINT search_chunk_search_index_id_run_id_rev_no_ts_config_fkey FOREIGN KEY (search_index_id, run_id, rev_no, ts_config) REFERENCES public.search_index(id, run_id, rev_no, ts_config) ON DELETE CASCADE;


--
-- Name: search_chunk search_chunk_search_item_id_run_id_rev_no_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_chunk
    ADD CONSTRAINT search_chunk_search_item_id_run_id_rev_no_fkey FOREIGN KEY (search_item_id, run_id, rev_no) REFERENCES public.search_item(id, run_id, rev_no) ON DELETE CASCADE;


--
-- Name: search_chunk search_chunk_search_unit_id_search_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_chunk
    ADD CONSTRAINT search_chunk_search_unit_id_search_item_id_fkey FOREIGN KEY (search_unit_id, search_item_id) REFERENCES public.search_unit(id, search_item_id) ON DELETE CASCADE;


--
-- Name: search_index search_index_run_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_index
    ADD CONSTRAINT search_index_run_id_fkey FOREIGN KEY (run_id) REFERENCES public.search_run(run_id);


--
-- Name: search_item search_item_run_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_item
    ADD CONSTRAINT search_item_run_id_fkey FOREIGN KEY (run_id) REFERENCES public.search_run(run_id);


--
-- Name: search_passage search_passage_search_chunk_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_passage
    ADD CONSTRAINT search_passage_search_chunk_id_fkey FOREIGN KEY (search_chunk_id) REFERENCES public.search_chunk(id) ON DELETE CASCADE;


--
-- Name: search_unit search_unit_search_item_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.search_unit
    ADD CONSTRAINT search_unit_search_item_id_fkey FOREIGN KEY (search_item_id) REFERENCES public.search_item(id) ON DELETE CASCADE;


--
-- PostgreSQL database dump complete
--

\unrestrict dbmate


--
-- Dbmate schema migrations
--

INSERT INTO public.schema_migrations (version) VALUES
    ('20261222180000'),
    ('20261222180100'),
    ('20261222180200'),
    ('20261222180300'),
    ('20261222180400'),
    ('20261228235500'),
    ('20261230150000');
