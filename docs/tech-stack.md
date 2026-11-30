# 技术栈

## 1. 清单

| 分类 | 选型 | 版本/说明 | 备选 |
| --- | --- | --- | --- |
| 前端框架 | Vue 3 + TypeScript | Vite 构建，Element Plus 组件 | React |
| 前端会话 | Pinia + Vue Router（history） | SPA，需网关 history 回退 | — |
| 后端语言 | Go 1.23 | 模块化单体，`cmd/api` / `cmd/worker` / `cmd/migrate` | — |
| HTTP 框架 | Gin | 中间件：鉴权、日志、恢复 | Echo |
| ORM | GORM | 结构化查询 + 原生 SQL（检索） | sqlc |
| 文档解析 | Python 3.12 + FastAPI | PDF/DOCX/XLSX/Markdown/TXT，Docling 可选 | MinerU、Unstructured |
| 关系数据库 | PostgreSQL 16 | 镜像 `pgvector/pgvector:pg16` | MySQL |
| 向量检索 | pgvector | HNSW 余弦索引，`vector(1024)` | Qdrant、Milvus |
| 关键词检索 | PostgreSQL 全文 + ILIKE | `to_tsvector('simple')`，中文可换 zhparser | Elasticsearch |
| 对象存储 | MinIO（S3 兼容） | 也可用云对象存储；未配置时回退本地目录 | 云 OSS/S3 |
| Embedding | BGE-M3（本地 Xinference） | 1024 维 | text-embedding-v4（在线） |
| Rerank | BGE-Reranker-v2-M3（本地 Xinference） | 失败仅告警 | qwen3-rerank |
| LLM | deepseek-flash（远程） | OpenAI 兼容，支持 chat / responses | Qwen、GLM |
| 模型推理服务 | Xinference | OpenAI 兼容 `/v1`，CPU 可跑 | FlagEmbedding + FastAPI |
| 流式输出 | SSE | 事件：`citations` / `delta` / `done` / `error` | WebSocket |
| 鉴权 | JWT（Bearer） | `JWT_SECRET` 签发，默认 72h | OAuth2/OIDC |
| 异步任务 | 数据库任务表 + 轮询 worker | `FOR UPDATE SKIP LOCKED`，最多 3 次 | Redis Streams、Kafka |
| 数据库迁移 | 自研 migrate（`cmd/migrate`） | 按 `schema_migrations` 顺序执行 | golang-migrate |
| 编排（本地） | Docker Compose / podman-compose | 单机 7 服务 | — |
| 编排（生产） | Kubernetes + Helm | chart `ai-knowledge`，Ingress 承担网关 | Kustomize 快照 |
| 反向代理 | Nginx / Ingress Controller | SSE 关闭缓冲，上传 100m | Traefik |
| CI | GitHub Actions | YAML 校验、shellcheck、helm lint/template、schema | GitLab CI |
| 日志 | zerolog（server）/ 结构化 JSON（parser） | 请求 ID 贯穿 | Loki、OpenTelemetry |
| 监控 | 预留 Prometheus/Grafana | 当前仅有健康检查 | — |
| RAG 评估 | `internal/eval` 骨架 + 自建测试集 | 预留 | Ragas、DeepEval |

## 2. 选型理由

### 2.1 为什么是「模块化单体 + 独立 parser」

- 业务量在 MVP 阶段不足以拆微服务；单体减少跨服务事务与调试成本。
- parser 需要 Python 生态（PDF/DOCX/Docling），与 Go 分离后可以独立扩容、
  独立升级解析依赖，也避免把重量级依赖塞进 server 镜像。
- 拆分点选在「文档解析」而不是按领域拆，避免了分布式事务。

### 2.2 为什么向量用 pgvector 而不是专用向量库

- 当前文档规模与 QPS 下，HNSW 已足够；少一个组件就少一类故障。
- 向量与业务数据同库，可以做 JOIN 过滤（知识库、文档状态），一致性好。
- 迁移成本可控：检索层封装在 `internal/retrieval`，后续换 Qdrant 只改一层。

### 2.3 为什么 Embedding/Rerank 本地、LLM 远程

- Embedding 与 Rerank 调用量大、对成本敏感，本地模型无按次费用。
- LLM 对显存要求高，第一版使用远程 deepseek-flash，避免采购 GPU。
- 适配层统一走 OpenAI 兼容协议，后续可整体切换到云端 embedding。

### 2.4 为什么用数据库任务表而不是消息队列

- 初期没有高吞吐需求；`SKIP LOCKED` + 重试已满足可靠性要求。
- 少一个中间件；未来量级上升可平滑替换为 Redis Streams / Kafka。

### 2.5 为什么同时提供 Compose 与 Helm

- 本地开发要快：一条命令起 7 个服务，改代码即可重建镜像。
- 生产要可运维：滚动更新、迁移 hook、PDB/HPA、NetworkPolicy、Secret 外置。
- 两者共享同一组镜像与环境变量契约，避免「本地能跑线上不能跑」。

## 3. 明确不引入的东西（第一版）

| 组件 | 原因 | 何时引入 |
| --- | --- | --- |
| Redis | 无强需求，任务表已够用 | 需要缓存/限流/分布式锁时 |
| 消息队列 | 同上 | 任务吞吐成为瓶颈时 |
| 服务网格 | 规模不足，成本高 | 多团队、多语言服务时 |
| 专用向量库 | pgvector 足够 | 千万级向量或高 QPS 时 |
| 前端 SSR | 管理后台无需 SEO | 面向公网的内容站 |

## 4. 版本与升级策略

- 应用镜像通过 `IMAGE_TAG` 固定，生产禁止 `latest`。
- 数据库迁移只向前执行；`helm rollback` 不回滚 SQL，回滚前需确认结构兼容。
- 依赖升级以小步提交，先本地 Podman 验证，再进 K8s。
