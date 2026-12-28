# Search Improvement Plan (Pre-RAG)

A focused plan to improve our existing hybrid content search in `coe-dsai-tilp`
**before** adding LLM answer generation (RAG). Full RAG (citations, generator
model, `rag_app` full-text access) is deliberately parked for a later phase once
search quality, real ingestion, and team alignment are solid.

Items marked _(assumed)_ are defaults to confirm with the team before building.

## 1. Where we are starting from

The platform already has a working hybrid content search pipeline:

- **`pgdb` (`src/search/migrations/`):** dedicated search database with
  `search_run`, `search_index`, `search_item`, `search_unit`, and `search_chunk`
  (1024-dim pgvector HNSW index + per-language GIN keyword index + anchors).
- **`search` (`embed/embed.go`):** standardized embedding model `bge-m3`
  (Ollama digest prefix `790764642607`, 1024 dimensions).
- **`search` (`indexer/`):** chunks text (`180` words, `30`-word overlap in
  `indexer/chunk.go`), computes `bge-m3` vectors, and pulls run settings +
  item flags from Core via `GET /internal/runs/settings`.
- **`search` (`service/`):** `POST /api/v1/search` checks Core
  `GET /api/v1/users/me/permissions` on every request, sets transaction-local
  `search.grants`, runs `search_by_vector()` + `search_by_keyword()`, merges via
  reciprocal rank fusion (`fusionK = 60`), re-checks every returned Run and item
  against Core with the caller's token, and fails closed (`503 core-unavailable`)
  when Core is unreachable.
- **`ui`:** `/search` route already calls `/api/v1/search`.

## 2. Current gaps to fix now

1. **No in-database `p_run_id` filter.** `search_by_vector()` and
   `search_by_keyword()` in `pgdb/src/search/migrations/20261222180400_search_access.sql`
   return the top 100 chunks across all runs, and `search/service/` filters
   `filter.run` afterward in Go. Single-run search can miss relevant lessons.
2. **Sample-only manual ingestion.** `search/indexer/` reads JSON sample files
   only, runs by hand (`indexer settings` / `indexer lessons`), hides a revision
   while `-replace` runs, and never cleans up old non-current revisions.
3. **Unvalidated relevance threshold.** On the 12 sample lessons, good matches
   reached distance `0.59` while unrelated questions started at `0.57`. We need
   a real evaluation set before tuning `MAX_DISTANCE`, RRF weights, or adding a
   reranker.
4. **Raw prefix snippets.** Both search functions return `left(c.chunk_text, 200)`,
   which can cut mid-word or miss the matching sentence.
5. **Single-instance limits & missing visibility.** `SEARCH_RATE_LIMIT` is
   in-memory per replica, `search_run` has no staleness limit/alert, and we do
   not track latency or zero-result rates.

## 3. Security invariants (must stay unchanged)

1. **Permission filter inside PostgreSQL.** Keep `search_app` restricted to
   200-char snippets via `search_by_vector()` and `search_by_keyword()` (no
   direct table reads, no full-text access in this phase).
2. **Live Core re-check on every request.** Always verify returned Runs and
   items with `GET /api/v1/runs/{run}` and `GET /api/v1/runs/{run}/items` using
   the caller's token.
3. **Fail closed.** If Core is unreachable, return `503 core-unavailable` with
   no results (not even public ones).
4. **No cross-request leakage.** Always use transaction-local
   `set_config('search.grants', $1, true)`, never cache permissions across
   callers, and keep `Cache-Control: no-store`.
5. **Core API only.** Search and the indexer never touch Core's database
   directly and never follow HTTP redirects carrying caller tokens.

## 4. Planned search improvements

### Phase 1: Database improvements (`pgdb`)
- **S-DB1 — In-DB `p_run_id` filter:** Add optional `p_run_id uuid DEFAULT NULL`
  to `search_by_vector()` and `search_by_keyword()`, filtering inside
  `search_run_access()` so HNSW and GIN queries return accurate results for
  one-run search.
- **S-DB2 — Better snippets:** Center the 200-char snippet around the matching
  terms (for keyword hits, e.g. `ts_headline()`) or avoid mid-word cuts while
  keeping the 200-char cap enforced in SQL.
- **S-DB3 — Cleanup of old revisions:** Add a migration/function to delete
  non-current `search_index` revisions (cascading their chunks) once replaced.
- **S-DB4 — Tests:** Extend `src/search/migrations/tests/search.sql` to cover
  `p_run_id` isolation, snippet length caps, and cleanup safety (never deleting
  the current revision).

### Phase 2: Service & reliability (`search/service/`)
- **S-SVC1 — Pass `filter.run` to SQL:** Once S-DB1 merges, resolve `filter.run`
  to its UUID and pass `p_run_id` straight to PostgreSQL (remove the lossy
  post-filter on top 100 across all runs).
- **S-SVC2 — Parallel Core re-checks:** Re-check distinct candidate Runs
  concurrently with bounded concurrency and tight timeouts while preserving
  fail-closed `503 core-unavailable`.
- **S-SVC3 — Operational limits & metrics:**
  - Define a staleness alert/threshold for `search_run` settings copied from Core.
  - Plan shared/edge rate limiting before running multiple replicas (currently
    per-replica in-memory `SEARCH_RATE_LIMIT`).
  - Add privacy-safe metrics (p50/p95 latency, Core re-check latency,
    zero-result rate, keyword-only fallback count) without logging private
    lesson text or sensitive queries.
- **S-SVC4 — Tests:** Verify `p_run_id` end-to-end, revoked/suspended run drop
  at Core re-check, `503 core-unavailable`, and Ollama-down keyword fallback.

### Phase 3: Real ingestion & automation (`search/indexer/`)
- **S-IDX1 — Real content extractors:** Replace sample-only JSON input with real
  extractors for PDF (`page_start`/`page_end`), slides (`slide`), video
  transcripts/VTT (`t_start`/`t_end`), and spreadsheets (`sheet`/`range`).
- **S-IDX2 — Zero-downtime `-replace`:** Index the new revision in place and
  keep the previous succeeded index searchable until the new one reaches
  `status = 'succeeded'`, then swap atomically.
- **S-IDX3 — Automated sync:** Schedule or trigger `indexer settings` and
  `indexer lessons` when a Run changes in Core (coordinate with `api#12`
  background jobs or periodic polling of `GET /internal/runs/settings`).

### Phase 4: Retrieval quality & evaluation (`search/`)
- **S-EVAL1 — Eval dataset (`eval/questions.json`):** Build 30-50 realistic
  questions covering exact terms/codes, paraphrased concepts, multilingual
  (e.g. Hindi/English if applicable), and unrelated/out-of-scope queries.
- **S-EVAL2 — Benchmark & tune:** Measure recall@5/recall@10, MRR, and
  zero-result accuracy on real lessons before changing model or chunking. Tune:
  - `MAX_DISTANCE` (replace the sample `0.55`-`0.6` guess)
  - RRF weights between vector and keyword (`fusionK = 60` baseline)
  - Optional lightweight cross-encoder reranker on top 20-30 RRF candidates
  - Typo/abbreviation handling (check `websearch_to_tsquery` behavior on codes)
- **S-EVAL3 — Chunking check (benchmark only):** Keep `180` words / `30`-word
  overlap as baseline; only change to heading/slide/timestamp-aligned chunks if
  S-EVAL2 proves a measurable gain on real lessons.

### Phase 5: UI polish (`ui`)
- **S-UI1 — Run filter & anchor display:** Surface optional single-run filtering
  and clean anchor badges (`p. 12-13`, `slide 4`, `14:30-16:00`) on
  `src/ui/src/routes/search/+page.svelte`.
- **S-UI2 — Clear states:** Ensure plain-text rendering of snippets (never raw
  HTML), helpful empty state, keyword-only degradation note if needed, and clear
  error messages for `503 core-unavailable` and `429 rate-limited`.

## 5. Decisions to confirm with the team

| ID | Question | Suggested default _(assumed)_ |
| -- | -------- | ----------------------------- |
| **D1** | Priority order for search improvements | `p_run_id` -> real ingestion + eval -> tune `MAX_DISTANCE`/RRF/reranker -> cleanup & snippets. |
| **D2** | Max acceptable staleness for `search_run` settings | Alert first (e.g. >15 min old) before refusing queries _(assumed)_. |
| **D3** | Reranker for v1 search | Skip until S-EVAL1/S-EVAL2 shows RRF + tuned `MAX_DISTANCE` falls short. |
| **D4** | Rate limiting across replicas | Enforce at Caddy/edge proxy first; keep per-instance `SEARCH_RATE_LIMIT` as backup. |

## 6. Suggested team split

| Team | Owner | Tasks |
| ---- | ----- | ----- |
| **Database (`pgdb`)** | **Rabeeh** (`@rahmad188`) | **S-DB1** (`p_run_id` filter), **S-DB3** (old revision cleanup migration). |
| **Database (`pgdb`)** | **Keshaw** (`@Keshaw-afk`) | **S-DB2** (centered/keyword snippets), **S-DB4** (DB tests in `search.sql`). |
| **Backend (`search` / `api`)** | **Sahil** (`@SahilGoyal1401`) | **S-SVC1** (wire `p_run_id`), **S-SVC2** (parallel Core re-checks), **S-EVAL1/S-EVAL2** (eval harness & tuning). |
| **Backend (`search` / `api`)** | **Abhi** (`@Abhi2939`) | **S-SVC3** (metrics/staleness/limits), **S-SVC4** (tests), **S-IDX1-S-IDX3** (real extractors, atomic `-replace`, sync hook with `api#12`). |
| **RBAC & Security** | **Harsh** (`@git-Harshkumar`) | Review `S-DB1`/`S-DB2` SQL changes to confirm `search_app` stays snippet-only and Core re-check / fail-closed invariants hold. |
| **RBAC & Security** | **Riya** (`@riya6963`) | Run permission matrix checks across visitor, enrolled learner, staff, revoked access, suspended run, and suspended user (**0 unauthorized leaks**). |
| **UI (`ui`)** | **Shweta** (`@Shweta181211`) | **S-UI1** (run filter + anchor display), **S-UI2** (safe text rendering, empty/error states). |

## 7. Order of work

Follow the repo rule: **if a change needs both `pgdb` and `search`, the `pgdb`
PR merges first.** Use `feature/<name>` -> PR into `develop`. No commit trailers.

1. Confirm D1-D4.
2. Merge `pgdb` S-DB1-S-DB4 (reviewed by RBAC).
3. In parallel: `search/service/` (S-SVC1-S-SVC4), `search/indexer/` (S-IDX1-S-IDX3),
   eval set (S-EVAL1), and `ui` polish (S-UI1-S-UI2).
4. Run S-EVAL2 + RBAC permission matrix and record baseline metrics.

## 8. Later: RAG (out of scope for now)

When the team is ready to move beyond search into LLM Q&A with citations, this
plan gives us the exact prerequisites:
- `p_run_id` enables course-scoped Q&A without missing relevant chunks.
- Real PDF/slide/transcript ingestion gives real content to ground answers on.
- `eval/questions.json` gives a baseline to verify retrieval before adding an LLM.

Adding RAG later will only require a separate `rag_app` full-text fetch function
(called *after* the Core re-check), an LLM generator client, a grounded citation
prompt, and the UI answer panel.

## 9. Definition of done

- [ ] `filter.run` filters inside PostgreSQL (`p_run_id`) with tests passing.
- [ ] Old non-current `search_index` revisions can be cleaned up safely.
- [ ] Real PDF/slide/transcript ingestion works with accurate anchors and atomic `-replace`.
- [ ] `search/tests/run.sh` and `pgdb/src/search/migrations/tests/run.sh` pass.
- [ ] **0 unauthorized leaks** across visitor, learner, staff, revoked, suspended-run, and suspended-user checks.
- [ ] `eval/questions.json` baseline recorded with chosen `MAX_DISTANCE` and latency metrics.
- [ ] Core outage returns `503 core-unavailable` with no results.
