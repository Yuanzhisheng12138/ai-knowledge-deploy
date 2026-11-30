-- 调整 pgvector 向量列维度，使其与 EMBEDDING_DIM 一致。
-- 仅在 document_chunks 为空时安全（无历史向量可丢失）；
-- 有数据的库必须重新向量化，请勿直接执行。
-- 用法（psql）：
--   psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -v dim=1024 -f scripts/sql/embedding-dim.sql

\set ON_ERROR_STOP on

DROP INDEX IF EXISTS idx_chunks_embedding_hnsw;
ALTER TABLE document_chunks ALTER COLUMN embedding TYPE vector(:dim);
CREATE INDEX IF NOT EXISTS idx_chunks_embedding_hnsw
    ON document_chunks USING hnsw (embedding vector_cosine_ops)
    WITH (m = 16, ef_construction = 64);

SELECT format_type(atttypid, atttypmod) AS embedding_type
FROM pg_attribute
WHERE attrelid = 'document_chunks'::regclass AND attname = 'embedding';
