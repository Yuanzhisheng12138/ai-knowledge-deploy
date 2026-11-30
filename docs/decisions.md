# 架构决策记录（ADR）

按时间追加，不改写历史。每条记录：背景 → 决策 → 影响。

---

## ADR-001 采用模块化单体而非微服务

**日期**：2026-11-30（项目初期）
**背景**：MVP 阶段团队规模小，业务边界仍在演进。
**决策**：后端为单一 Go 服务，按领域分包（auth/knowledge/document/rag/…），
只把「文档解析」拆成独立服务。
**影响**：减少跨服务事务与调试成本；后续可按包边界逐步拆分。风险是单进程
耦合度上升，需要通过包边界与测试约束。

---

## ADR-002 document parser 独立为 Python 服务

**日期**：2026-11-30
**背景**：PDF/DOCX/Docling 依赖重量级 Python 生态，放进 Go 服务会拖累构建与部署。
**决策**：parser 独立部署，server 通过 `PARSER_BASE_URL` 调用 `/api/v1/parse`；
parser 不对外暴露。
**影响**：解析能力可独立扩容与升级；代价是多一个服务与一次网络调用。
健康检查路径固定为 `/api/v1/health`（与 server 的 `/health` 不同）。

---

## ADR-003 向量检索使用 pgvector

**日期**：2026-11-30
**背景**：需要向量检索，但不想在第一版引入专用向量库。
**决策**：PostgreSQL 16 + pgvector，HNSW 余弦索引。
**影响**：少一个组件、可 JOIN 业务表做过滤；千万级向量或高 QPS 时需评估
专用向量库。检索封装在 `internal/retrieval`，替换成本可控。

---

## ADR-004 Embedding/Rerank 本地，LLM 远程

**日期**：2026-11-30
**背景**：embedding/rerank 调用量大且对成本敏感；LLM 对显存要求高。
**决策**：BGE-M3（embedding）与 BGE-Reranker-v2-M3（rerank）本地运行，
LLM 使用远程 deepseek-flash，均走 OpenAI 兼容协议。
**影响**：无按次 embedding 费用；但需要本地算力与运维。远程 LLM 仍会把
检索片段发送给第三方，数据合规场景需私有化。

---

## ADR-005 异步任务使用数据库任务表

**日期**：2026-11-30
**背景**：文档解析与向量化耗时，需要异步，但初期吞吐不高。
**决策**：`document_tasks` 表 + worker 轮询，`FOR UPDATE SKIP LOCKED` 领取，
最多重试 3 次。
**影响**：无额外中间件；任务状态可查询、可审计。吞吐瓶颈出现时再替换为
Redis Streams / Kafka。

---

## ADR-006 同时维护 Compose 与 Helm 两条部署路径

**日期**：2026-11-30
**背景**：本地开发要快，生产要可运维。
**决策**：compose 面向本地（含 nginx 网关、MinIO、可选 Xinference）；Helm
面向上生产（Ingress 承担网关，外部托管数据库/对象存储）。
**影响**：需要保持两套配置的端口、健康检查、环境变量一致；由
`scripts/validate-config.py` 做交叉断言。纯 YAML 快照用于无 Helm 场景。

---

## ADR-007 向量维度切换为 1024（BGE-M3）

**日期**：2026-11-30
**背景**：BGE-M3 输出 1024 维，初始 schema 按 1536 维建表，直接切换会维度不匹配。
**决策**：新增迁移 `0002_embedding_dim_1024`：增加向量元数据列、清空旧向量、
重建为 `vector(1024)` 与 HNSW、把既有文档重新入队；部署侧同步把
`EMBEDDING_DIM` 默认值改为 1024，并在脚本/Helm 中加维度自检 Job。
**影响**：升级会清空向量并触发全量重新向量化（原始文件保留在对象存储）。
不同模型/维度的向量不可复用，必须记录 `embedding_model/version/dimension`。

---

## ADR-008 健康检查必须绕开容器代理

**日期**：2026-11-30
**背景**：Podman Desktop / Clash 注入 `HTTP_PROXY` 与形如 `127.0.0.0/8` 的
`NO_PROXY`；Python urllib 不识别 CIDR，探针被发送到代理返回 502，parser
永远 unhealthy。
**决策**：compose 为每个服务显式声明 `NO_PROXY`（含回环、内部服务名、容器名）；
parser/xinference 用 TCP 探针；minio 用 `curl --noproxy '*'`；
BusyBox wget 不支持 `--no-proxy`，改为先清空代理变量。
**影响**：健康检查不再依赖代理语义；内部服务名必须维护在 `NO_PROXY` 中，
新增服务时要同步追加。

---

## ADR-009 不覆盖注入的 HTTP_PROXY，只覆盖 NO_PROXY

**日期**：2026-11-30
**背景**：最初在 compose 中写 `HTTP_PROXY: ${HTTP_PROXY:-}`，空值覆盖了
Podman machine 注入的代理，导致远程 LLM 网关 DNS 解析超时。
**决策**：compose 只声明 `NO_PROXY`/`no_proxy`，不再声明代理地址变量，
让容器继承运行环境注入的代理；需要显式代理时由使用者加入对应服务。
**影响**：外部调用保持可用，内部调用由 `NO_PROXY` 保证直连。
文档明确「空值覆盖」这一坑。

---

## ADR-010 密钥外置，仓库只保留模板

**日期**：2026-11-30
**背景**：用户明确不希望在仓库中填写 API Key。
**决策**：`.env` 与 `.env.*` 加入 `.gitignore`，仓库只提交 `.env.example`；
支持 shell export 单项覆盖与仓库外完整 env 文件（`--env-file` 是替代语义，
`dev-up.sh` 会校验关键变量）；K8s 使用 Secret + external-secrets/sealed-secrets。
**影响**：减少了误提交风险；`--env-file` 的替代语义需要通过脚本防呆。

---

## ADR-011 自建 MinIO 默认关闭，桶由 Job 与启动逻辑双保险

**日期**：2026-11-30
**背景**：生产应使用托管对象存储；但本地/小规模需要 MinIO。首次部署常因
桶不存在导致上传失败；RWO PVC + 滚动更新会卡住。
**决策**：chart 中 `minio.enabled` 默认 false；开启时 MinIO 使用 `Recreate`，
新增 `bucket-init` Job（`mc mb --ignore-existing`），并且 server 默认
`S3_AUTO_CREATE_BUCKET=true` 在启动时幂等确保桶存在。
**影响**：首次部署不再依赖人工建桶；外部 S3 不渲染该 Job，桶由 IaC 管理。

---

## ADR-012 worker 与 server 共用镜像

**日期**：2026-11-30
**背景**：异步处理需要独立进程，但共享配置与迁移逻辑。
**决策**：同一镜像，两个入口（`api` 与 `/usr/local/bin/worker`），K8s 中拆成
两个 Deployment，环境变量共用 ConfigMap/Secret。
**影响**：构建与版本天然一致；扩缩容相互独立。代价是 worker 没有 HTTP 端口，
健康检查改用进程检查（且不设置 liveness，避免误杀长任务）。

---

## ADR-013 本地模型默认容器化，交互式场景允许宿主机原生

**日期**：2026-11-30
**背景**：官方 Xinference 镜像仅提供 linux/amd64；在 arm64 Podman machine 上
需要 qemu 转译。实测可以启动并完成向量化，但单条 embedding 33–43 秒，
5 chunk 文档约 3 分钟，交互式检索体验差。
**决策**：默认保留 compose profile `models` 的容器方案（低频演示、批量导入
可用）；文档明确给出「宿主机原生 Xinference + `host.containers.internal`」
的备选路径，不改业务代码，只改 `EMBEDDING_BASE_URL` / `RERANK_BASE_URL`。
**影响**：两条路径共用同一 OpenAI 兼容契约，可以随时切换；宿主机方案需要
把 `host.containers.internal` 加入 `EXTRA_NO_PROXY`，并自行管理进程生命周期。

---

## ADR-014 混合检索采用并行召回 + RRF 融合

**日期**：2026-11-30
**背景**：早期实现是「向量优先、失败再回退关键词」的串行方案：向量可用时
关键词结果完全不参与，中文专有名词与型号容易漏召回；且向量服务抖动会直接
改变检索行为。
**决策**：向量召回与关键词召回**并行执行**，各自取 `RETRIEVAL_VECTOR_TOP_K` /
`RETRIEVAL_KEYWORD_TOP_K`，用 RRF（`score = Σ 1/(k+rank)`，
`RETRIEVAL_FUSION_K`，默认 60）融合并按 `chunk_id` 去重，再交给 rerank
取 `RETRIEVAL_RERANK_TOP_N`。单路失败只告警并用另一路；两路都失败才报错。
**影响**：召回更稳、对单路故障降级友好；多一次数据库/模型调用。旧的
「向量优先 + 关键词兜底」描述已废弃，文档与 ADR 不再使用该说法。
