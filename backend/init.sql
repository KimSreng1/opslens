-- OpsLens schema. Idempotent: safe to run on every start (docker-entrypoint-initdb.d
-- runs it on first boot; `python -m app.cli init-db` applies it to managed databases).

CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS pgcrypto; -- gen_random_uuid() on PostgreSQL < 13 images

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_type WHERE typname = 'document_category') THEN
        CREATE TYPE document_category AS ENUM ('runbook', 'incident_log', 'sop');
    END IF;
END
$$;

CREATE TABLE IF NOT EXISTS documents (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    title           TEXT NOT NULL CHECK (length(btrim(title)) > 0),
    category        document_category NOT NULL,
    content_sha256  CHAR(64) NOT NULL UNIQUE CHECK (content_sha256 ~ '^[0-9a-f]{64}$'),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Re-ingesting a changed version of the same runbook (same title + category) replaces it.
CREATE INDEX IF NOT EXISTS documents_category_title_idx ON documents (category, title);

CREATE TABLE IF NOT EXISTS document_chunks (
    id               BIGSERIAL PRIMARY KEY,
    document_id      UUID NOT NULL REFERENCES documents (id) ON DELETE CASCADE,
    chunk_index      INTEGER NOT NULL CHECK (chunk_index >= 0),
    section_heading  TEXT,
    content          TEXT NOT NULL,
    token_count      INTEGER NOT NULL CHECK (token_count >= 0),
    embedding        vector(1536) NOT NULL,
    -- Heading terms weigh more than body terms. The 'simple' configuration keeps
    -- identifiers such as error codes and service names unstemmed for exact matches.
    content_tsv      tsvector GENERATED ALWAYS AS (
        setweight(to_tsvector('english', coalesce(section_heading, '')), 'A')
        || setweight(to_tsvector('english', content), 'B')
        || setweight(to_tsvector('simple', content), 'C')
    ) STORED,
    UNIQUE (document_id, chunk_index)
);

CREATE INDEX IF NOT EXISTS document_chunks_embedding_hnsw_idx
    ON document_chunks USING hnsw (embedding vector_cosine_ops);
CREATE INDEX IF NOT EXISTS document_chunks_content_tsv_gin_idx
    ON document_chunks USING gin (content_tsv);

CREATE TABLE IF NOT EXISTS query_logs (
    id                   BIGSERIAL PRIMARY KEY,
    question             TEXT NOT NULL,
    retrieved_chunk_ids  BIGINT[] NOT NULL DEFAULT '{}',
    latency_ms           INTEGER NOT NULL CHECK (latency_ms >= 0),
    prompt_tokens        INTEGER NOT NULL DEFAULT 0 CHECK (prompt_tokens >= 0),
    completion_tokens    INTEGER NOT NULL DEFAULT 0 CHECK (completion_tokens >= 0),
    user_feedback        SMALLINT CHECK (user_feedback IN (1, -1)),
    -- Telemetry beyond the core brief: how the answer was produced.
    retrieval_mode       TEXT NOT NULL DEFAULT 'hybrid'
                         CHECK (retrieval_mode IN ('hybrid', 'vector', 'keyword')),
    category_filter      document_category,
    grounded             BOOLEAN NOT NULL DEFAULT TRUE,
    llm_provider         TEXT,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS query_logs_created_at_idx ON query_logs (created_at DESC);
