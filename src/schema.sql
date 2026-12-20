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


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: audit_events; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.audit_events (
    event_id bigint NOT NULL,
    actor_sub text NOT NULL,
    action text NOT NULL,
    target_type text NOT NULL,
    target_id text NOT NULL,
    reason text,
    before jsonb,
    after jsonb,
    at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: audit_events_event_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

CREATE SEQUENCE public.audit_events_event_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: audit_events_event_id_seq; Type: SEQUENCE OWNED BY; Schema: public; Owner: -
--

ALTER SEQUENCE public.audit_events_event_id_seq OWNED BY public.audit_events.event_id;


--
-- Name: content_items; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.content_items (
    content_id text NOT NULL,
    owner_id text NOT NULL,
    title text NOT NULL,
    mime_type text NOT NULL,
    current_version integer DEFAULT 1 NOT NULL,
    status text DEFAULT 'uploaded'::text NOT NULL,
    visibility text NOT NULL,
    protection_tier text DEFAULT 'B'::text NOT NULL,
    processing_stage text,
    error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    lock_reason text,
    CONSTRAINT content_items_lock_reason_required CHECK (((status <> 'locked'::text) OR ((lock_reason IS NOT NULL) AND (length(TRIM(BOTH FROM lock_reason)) > 0)))),
    CONSTRAINT content_items_protection_tier_check CHECK ((protection_tier = ANY (ARRAY['A'::text, 'B'::text, 'C'::text]))),
    CONSTRAINT content_items_status_check CHECK ((status = ANY (ARRAY['uploaded'::text, 'processing'::text, 'ready'::text, 'published'::text, 'locked'::text, 'failed'::text, 'quarantined'::text, 'removed'::text])))
);


--
-- Name: content_versions; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.content_versions (
    content_id text NOT NULL,
    version integer NOT NULL,
    s3_raw_key text NOT NULL,
    sha256 text NOT NULL,
    size_bytes bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: schema_migrations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.schema_migrations (
    version character varying NOT NULL
);


--
-- Name: searchable_units; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.searchable_units (
    su_id text NOT NULL,
    content_id text NOT NULL,
    version integer NOT NULL,
    modality text NOT NULL,
    anchor jsonb NOT NULL,
    s3_key text NOT NULL,
    generated_by jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: users; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.users (
    sub text NOT NULL,
    display_name text NOT NULL,
    suspended_at timestamp with time zone
);


--
-- Name: vsus; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.vsus (
    chunk_id text NOT NULL,
    su_id text,
    content_id text NOT NULL,
    version integer NOT NULL,
    chunk_kind text NOT NULL,
    anchor jsonb NOT NULL,
    chunk_text text NOT NULL,
    tsv tsvector GENERATED ALWAYS AS (to_tsvector('english'::regconfig, chunk_text)) STORED,
    embedding public.vector(1024) NOT NULL,
    status text NOT NULL,
    visibility text NOT NULL,
    owner_id text NOT NULL,
    embedding_model_id text NOT NULL,
    embedding_model_version text NOT NULL,
    CONSTRAINT vsus_chunk_kind_check CHECK ((chunk_kind = ANY (ARRAY['chunk'::text, 'summary'::text]))),
    CONSTRAINT vsus_status_check CHECK ((status = ANY (ARRAY['uploaded'::text, 'processing'::text, 'ready'::text, 'published'::text, 'locked'::text, 'failed'::text, 'quarantined'::text, 'removed'::text, 'retired'::text])))
);


--
-- Name: audit_events event_id; Type: DEFAULT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_events ALTER COLUMN event_id SET DEFAULT nextval('public.audit_events_event_id_seq'::regclass);


--
-- Name: audit_events audit_events_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_events
    ADD CONSTRAINT audit_events_pkey PRIMARY KEY (event_id);


--
-- Name: content_items content_items_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.content_items
    ADD CONSTRAINT content_items_pkey PRIMARY KEY (content_id);


--
-- Name: content_versions content_versions_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.content_versions
    ADD CONSTRAINT content_versions_pkey PRIMARY KEY (content_id, version);


--
-- Name: schema_migrations schema_migrations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.schema_migrations
    ADD CONSTRAINT schema_migrations_pkey PRIMARY KEY (version);


--
-- Name: searchable_units searchable_units_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.searchable_units
    ADD CONSTRAINT searchable_units_pkey PRIMARY KEY (su_id);


--
-- Name: users users_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.users
    ADD CONSTRAINT users_pkey PRIMARY KEY (sub);


--
-- Name: vsus vsus_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vsus
    ADD CONSTRAINT vsus_pkey PRIMARY KEY (chunk_id);


--
-- Name: vsus_content; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX vsus_content ON public.vsus USING btree (content_id, version);


--
-- Name: vsus_embedding_hnsw; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX vsus_embedding_hnsw ON public.vsus USING hnsw (embedding public.vector_cosine_ops);


--
-- Name: vsus_filter; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX vsus_filter ON public.vsus USING btree (status, visibility);


--
-- Name: vsus_tsv_gin; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX vsus_tsv_gin ON public.vsus USING gin (tsv);


--
-- Name: audit_events audit_events_actor_sub_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.audit_events
    ADD CONSTRAINT audit_events_actor_sub_fkey FOREIGN KEY (actor_sub) REFERENCES public.users(sub);


--
-- Name: content_items content_items_owner_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.content_items
    ADD CONSTRAINT content_items_owner_id_fkey FOREIGN KEY (owner_id) REFERENCES public.users(sub);


--
-- Name: content_versions content_versions_content_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.content_versions
    ADD CONSTRAINT content_versions_content_id_fkey FOREIGN KEY (content_id) REFERENCES public.content_items(content_id) ON DELETE CASCADE;


--
-- Name: searchable_units searchable_units_content_id_version_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.searchable_units
    ADD CONSTRAINT searchable_units_content_id_version_fkey FOREIGN KEY (content_id, version) REFERENCES public.content_versions(content_id, version) ON DELETE CASCADE;


--
-- Name: vsus vsus_content_id_version_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vsus
    ADD CONSTRAINT vsus_content_id_version_fkey FOREIGN KEY (content_id, version) REFERENCES public.content_versions(content_id, version) ON DELETE CASCADE;


--
-- Name: vsus vsus_owner_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vsus
    ADD CONSTRAINT vsus_owner_id_fkey FOREIGN KEY (owner_id) REFERENCES public.users(sub);


--
-- Name: vsus vsus_su_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.vsus
    ADD CONSTRAINT vsus_su_id_fkey FOREIGN KEY (su_id) REFERENCES public.searchable_units(su_id) ON DELETE CASCADE;


--
-- PostgreSQL database dump complete
--

\unrestrict dbmate


--
-- Dbmate schema migrations
--

INSERT INTO public.schema_migrations (version) VALUES
    ('20261221000100'),
    ('20261221000200');
