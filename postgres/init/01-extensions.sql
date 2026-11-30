-- pgvector 扩展：向量检索依赖该扩展。
-- 该脚本仅在数据卷为空、容器首次初始化时执行。
-- 如果数据库已经初始化过，请手动执行：
--   CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS vector;

-- 可选：模糊匹配 / 相似度搜索常用扩展
CREATE EXTENSION IF NOT EXISTS pg_trgm;
