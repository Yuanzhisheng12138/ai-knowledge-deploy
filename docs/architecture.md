# 系统架构

## 1. 组成

平台由四个仓库协作，职责边界清晰：

| 仓库 | 角色 | 技术 | 对外暴露 |
| --- | --- | --- | --- |
| `ai-knowledge-web` | 管理界面与对话界面 | Vue 3 + Vite + Element Plus，产物由 Nginx 托管 | 经网关 `/` |
| `ai-knowledge-server` | 业务后端与 RAG 编排（模块化单体） | Go + Gin + GORM | 经网关 `/api/` |
| `ai-knowledge-parser` | 文档解析（PDF/DOCX/XLSX/Markdown/文本，Docling 可选） | Python + FastAPI | 仅内网 |
| `ai-knowledge-deploy` | 编排、网关、迁移、备份、Helm | Compose / Nginx / Helm | 网关 8080 |

配套组件：PostgreSQL 16 + pgvector（向量与全文检索）、MinIO（S3 兼容对象存储）、
Xinference（本地 BGE-M3 embedding 与 BGE-Reranker-v2-M3 rerank）、
远程 deepseek-flash（对话生成）。

## 2. 部署拓扑

```mermaid
flowchart LR
    U[浏览器] -->|:8080| N[Nginx 网关]
    N -->|"/ 静态资源"| W[web :80]
    N -->|"/api/ 反向代理"| S[server :8080]
    S --> P[parser :8090]
    S --> DB[(PostgreSQL 16 + pgvector)]
    S --> M[(MinIO)]
    S --> X[Xinference :9997]
    S -->|HTTPS| L[远程 LLM deepseek-flash]
    WK[worker] --> DB
    WK --> P
    WK --> M
    WK --> X
```

- 只有网关对外；parser、Xinference、数据库、对象存储都在内网。
- 生产环境用 Ingress Controller 替代 nginx 容器，其余拓扑一致。
- worker 与 server 使用同一镜像，入口为 `/usr/local/bin/worker`，负责异步任务。

## 3. 两条核心链路

### 3.1 文档入库

```mermaid
sequenceDiagram
    participant U as 用户
    participant S as server
    participant O as MinIO
    participant W as worker
    participant P as parser
    participant E as Xinference(embedding)
    participant D as PostgreSQL
    U->>S: POST /api/v1/knowledge-bases/:id/documents (multipart)
    S->>O: 保存原始文件
    S->>D: 写入 documents(pending) + document_tasks(pending)
    S-->>U: 201 {id, status: pending}
    loop 每 2s 轮询
        W->>D: 领取任务(FOR UPDATE SKIP LOCKED)
    end
    W->>O: 读取原始文件
    W->>P: POST /api/v1/parse (multipart)
    P-->>W: 结构化块 + 页码
    W->>W: 递归切分（800 字符 / 100 重叠 / 最小 80）
    W->>E: POST /v1/embeddings (bge-m3, 1024 维)
    W->>D: 写入 document_chunks(embedding, 元数据) + 状态 ready
```

关键点：

- 文档状态：`pending → parsing → chunking → embedding → ready`，失败为 `failed`
  并写入 `error_message`。
- 任务最多重试 3 次；失败后状态置 `failed`，错误信息可读（例如
  `embedding: request failed: ... lookup xinference ... no such host`）。
- `document_chunks` 记录 `embedding_model` / `embedding_version` /
  `embedding_dimension`，便于判断向量来源与是否需要重新向量化。

### 3.2 检索与问答

```mermaid
sequenceDiagram
    participant U as 用户
    participant S as server
    participant R as retrieval
    participant E as Xinference
    participant H as Rerank
    participant L as 远程 LLM
    U->>S: POST /api/v1/chat/sessions/:id/messages
    S->>R: Search(query)
    par 并行召回
        R->>E: embed(query)
        R->>S: 向量召回(cosine, HNSW, top_k)
    and
        R->>S: 关键词召回(FTS + ILIKE, top_k)
    end
    R->>R: RRF 融合 + 按 chunk 去重
    S->>H: POST /v1/rerank（可选，失败仅告警）
    S->>L: POST /chat/completions 或 /responses (stream)
    L-->>S: token 流
    S-->>U: SSE: citations / delta / done
```

- 检索是**并行两路**：向量召回（HNSW）与关键词召回（全文 + ILIKE）各取
  `RETRIEVAL_VECTOR_TOP_K` / `RETRIEVAL_KEYWORD_TOP_K`，用 RRF
  （`score = Σ 1/(k+rank)`，k = `RETRIEVAL_FUSION_K`）融合并按 chunk 去重；
  融合结果再交给 rerank 取 `RETRIEVAL_RERANK_TOP_N` 条。
- 单路失败只告警并继续用另一路；两路都失败才返回错误。
- Rerank 失败不会中断问答，只保留原检索顺序。
- LLM 未配置时回退本地 echo（仅用于演示流式链路），配置后使用真实模型。
- 协议由 `LLM_API_STYLE` 选择：`chat`（默认）或 `responses`。

## 4. 数据模型（核心表）

| 表 | 作用 |
| --- | --- |
| `users` | 账号与密码哈希（bcrypt） |
| `knowledge_bases` / `knowledge_base_members` | 知识库与成员（预留 RBAC） |
| `documents` | 文档元数据、状态、错误、页数/块数 |
| `document_chunks` | 文本块、页码、`embedding vector(1024)`、模型元数据 |
| `document_tasks` | 异步任务队列（状态、重试次数、错误） |
| `conversations` / `messages` / `message_citations` | 会话、消息与引用溯源 |
| `model_configs` | 模型配置（预留多模型管理） |
| `schema_migrations` | 已执行的 SQL 迁移版本 |

索引：

- `idx_chunks_embedding_hnsw`：HNSW 余弦索引（`vector_cosine_ops`，m=16，ef_construction=64）。
- `idx_chunks_content_fts`：`to_tsvector('simple', content)` 的 GIN 索引。
- 迁移：`0001_init`（初始表结构）与 `0002_embedding_dim_1024`（切换 1024 维、
  增加向量元数据列、重建索引、把既有文档重新入队）。

## 5. 关键约束

1. **维度一致性**：`EMBEDDING_DIM`、`document_chunks.embedding` 列、embedding 模型
   输出维度三者必须相同，否则入库与检索都会失败。
2. **parser 只有内网入口**：网关对 `/parse` 返回 404；server 通过
   `PARSER_BASE_URL` 调用 `/api/v1/parse`。
3. **健康检查路径固定**：server `/health`、parser `/api/v1/health`、
   Xinference `/v1/models`（或 `/status`）、nginx `/healthz`。
4. **内部调用不走代理**：所有服务的 `NO_PROXY` 必须包含内部服务名，
   否则容器代理会拦截健康检查与 embedding/parser 调用。
5. **无状态 server**：会话通过 JWT 校验，多副本无需粘性会话；SSE 由客户侧重连。

## 6. 扩展方向

- 检索质量：RRF 的加权/学习式融合、chunk 策略、中文分词（zhparser / pg_jieba）。
- 企业能力：RBAC、审计、限流、多租户隔离。
- 模型服务：GPU 节点、独立部署、模型热切换与灰度。
- 可观测性：Prometheus 指标、结构化日志聚合、链路追踪。
