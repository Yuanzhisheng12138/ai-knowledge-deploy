# 项目进度

记录各仓库的完成度与**实际验证过**的能力。未验证的内容明确标注，避免把
「代码写完」当成「已经可用」。

最后更新：2026-11-30（含 Xinference 实测）

## 1. 概览

| 仓库 | 阶段 | 状态 |
| --- | --- | --- |
| ai-knowledge-web | 阶段一（MVP） | 主要页面完成，可联调 |
| ai-knowledge-server | 阶段一（MVP） | 核心链路完成，含 SSE 与异步任务 |
| ai-knowledge-parser | 阶段一（MVP） | 多格式解析完成，Docling 可选 |
| ai-knowledge-deploy | 阶段一 + 生产化 | Compose 全链路打通（含 Xinference 向量化）；Helm 完成静态验证，未上真实集群 |

## 2. 各仓库完成度

### 2.1 ai-knowledge-web

- 页面：登录、知识库列表、知识库详情（文档/检索）、对话、设置、404。
- 路由使用 history 模式，需要网关/Ingress 做回退（已实现）。
- API 基址通过 `VITE_API_BASE_URL`（默认 `/api/v1`）在构建期注入。
- 生产镜像为 Nginx 托管静态资源，`API_UPSTREAM` 可通过环境变量覆盖。

### 2.2 ai-knowledge-server

- 认证：注册/登录/JWT/`/auth/me`，密码 bcrypt。
- 知识库：CRUD、成员表预留。
- 文档：上传到对象存储（S3 或本地回退）、任务入队、状态机、失败原因落库。
- 异步：`cmd/worker` 轮询 `document_tasks`（`SKIP LOCKED`，最多 3 次）。
- 观测证据：Grafana 面板链接与监控截图作为问答输入；面板数据经 HTTP API 取数
  （匿名只读），截图由视觉模型解析为证据表格；追问可沿用上一轮证据。
- 会话删除：`DELETE /chat/sessions/{id}` 仅本人可删，删除后清理对象存储原图。
- Grafana 集成：知识库级面板别名 / mini Dashboard / 授权范围管理；
  取数支持匿名 HTTP 与 MCP 两条通道（匿名默认只允许公网地址，
  可用 `GRAFANA_ANONYMOUS_PRIVATE_ORIGINS` 钉住特定内网实例）；
  同 UID + 组织的看板可跨区域复用模板（`GRAFANA_MINI_DASHBOARD_SHARED_ORIGINS`）；
  对话支持 `/grafana <别名> <时长>` 命令与按需自动取数。
- 时序分析：取数采样按 8 个时间桶聚合出首/末/最小/最大/均值，
  并识别最大跳变与最长数据缺口；回答详略由问题本身决定。
- RAG：解析 → 切分 → embedding → 写入 chunks；检索为**向量与关键词并行召回**，用 RRF（Reciprocal Rank Fusion）融合去重后再 rerank 取 top_n；单路失败降级为另一路，两路都失败才报错；
  rerank 可选；LLM 支持 chat/responses 两种协议与 SSE 流式。
- 迁移：`0001_init`、`0002_embedding_dim_1024`（1024 维 + 向量元数据 + 重新入队）、
  `0003_observation_evidence`（观测证据与消息附件）、
  `0004`~`0007`（Grafana 面板别名 / mini Dashboard / 授权范围）、
  `0008`~`0009`（Grafana 设置与 IP 白名单，管理界面预留，当前由环境变量配置）。
- 配置：`applyEnv` 覆盖全部运行参数（部署侧已全部转发，见 4.1）。

### 2.3 ai-knowledge-parser

- 解析器：PDF（pypdf）、DOCX、XLSX/XLSM、Markdown、纯文本；Docling 适配器按开关启用。
- 接口：`POST /api/v1/parse`（multipart `file`）、`GET /api/v1/health`。
- 限制：`PARSER_MAX_FILE_SIZE_MB`（默认 100）、`PARSER_TEMP_DIR`、解析超时。
- 错误：400/413/415/422/504，均为可读信息。

### 2.4 ai-knowledge-deploy

- Compose：7 服务（web/server/worker/parser/postgres/minio/nginx）+ 可选 xinference。
- 网关：SPA 回退、`/api` 反代、`/parse` 404、gzip、100m、SSE 配置。
- 脚本：dev-up/down、db-migrate（含维度自检）、backup-db、check-env、
  model-up/status、validate-config（397 项断言）。
- Helm：迁移 hook、维度 hook、bucket-init、SA、安全上下文、分层探针、
  滚动更新、PDB/HPA/NetworkPolicy、可选 Xinference、S3/PVC 渲染期校验。
- 纯 YAML：`make k8s-render` 生成快照（25 个资源）。

## 3. 已实际验证（证据可复现）

| 验证项 | 结果 | 方式 |
| --- | --- | --- |
| Compose 全栈启动 | 7 个容器 healthy | `podman ps` |
| 数据库迁移 | `0001`~`0009` 均应用；`vector(1024)`；HNSW 存在 | `psql` 查询 |
| 注册/登录/建库 | 201 / 200 / 201 | curl |
| 文档上传 | 201，状态 `pending → embedding → failed` | curl |
| 无 Xinference 时的失败 | 明确错误：`... lookup xinference ... no such host`，任务重试 3 次后 failed | worker 日志 + DB |
| 真实 LLM 问答 | SSE 返回 `citations` + 36 个 `delta` + `done`，内容为真实回答 | curl |
| 内部调用绕过代理 | 临时服务占用 `xinference` 别名，server 收到 `POST /v1/embeddings` | 伪造服务日志 |
| parser 探针抗代理 | 由 unhealthy 恢复 healthy（改 TCP 探针） | `podman ps` |
| Helm 渲染 | 默认 11、开 xinference 13、全开关 26 个资源；k8s 1.29 strict schema 全部通过 | helm + kubernetes-validate |
| 维度 Job 脚本 | 空表自动 1536→1024；重复执行幂等；非空表拒绝并提示 | 临时数据库 |
| Xinference 在 arm64 运行 | amd64 镜像经 qemu 启动成功，`bge-m3` 从 modelscope 加载，输出 1024 维 | `curl /v1/models`、`xinference list` |
| 端到端入库（本地模型） | `bge-doc.md` 5 个 chunk 全部向量化，状态 `ready`，耗时约 3 分钟 | DB + worker 日志 |
| 单条 embedding 延迟 | 33s / 43s（两次实测，4C/6G qemu 转译） | `curl -w time_total` |
| 容器规模 | 8 个容器 healthy（含 `xinference`） | `podman ps` |

## 4. 已知缺口

### 4.1 未完成的环境验证

- **Xinference 在 arm64 上可用但很慢**：镜像为 linux/amd64，经 qemu 转译可以启动、
  加载 `bge-m3`（1024 维）并完成入库；但单条 embedding 需 33–43 秒，
  5 个 chunk 的文档入库约 3 分钟。适合低频演示/批量导入，不适合交互式检索。
  `bge-reranker-v2-m3` 实测加载失败（`uv venv` 在 qemu 下 SIGSEGV，内存峰值
  3.58GB，非 OOM）；`RERANK_REQUIRED=false` 时问答正常降级。交互式与 rerank
  场景建议改用宿主机原生运行（见 [models.md](models.md) 5.3/5.4）。
- **真实 Kubernetes 集群**：没有集群，chart 仅通过 lint/template/schema 验证，
  未执行 `kubectl apply`；NetworkPolicy 的 CNI 行为、HPA 扩缩、PVC 绑定、
  Ingress/TLS、IRSA 均未验证。
- **413 与长连接 SSE**：未专门压测。

### 4.2 待补齐的功能

| 项 | 说明 |
| --- | --- |
| 检索融合调优 | RRF 已实现（k 可配）；尚未做加权/学习式融合与查询改写 |
| 中文分词 | `to_tsvector('simple')` 对中文效果有限，建议 zhparser / pg_jieba |
| 权限模型 | 有成员表，未实现角色与数据隔离校验 |
| 模型管理 | `model_configs` 表预留，未接入运行时切换 |
| 可观测性 | 仅结构化日志与健康检查，无指标/追踪 |
| 评估 | `internal/eval` 只是骨架，未建立测试集与基线 |
| 备份演练 | 脚本可用，未做恢复演练 |

## 5. 下一步建议

1. 决定是否切换到「宿主机原生 Xinference」：qemu 下 rerank 无法加载，
   单条 embedding 10–43 秒（随负载波动）。
2. 在真实集群跑一次完整安装（含迁移 hook、bucket-init、Ingress、TLS）。
3. 建立 RAG 评测集，量化 rerank 与 chunk 策略收益。
4. 补齐 RBAC 与审计，满足企业场景。
5. 接入 Prometheus/Grafana 与告警，完善备份恢复演练。

---

## 6. 当前状态快照（接手用）

> 快照时间：2026-12-01 00:05（UTC+8）。数值来自实机命令，不凭记忆。
> 目的：清空上下文的会话或新同学只读本节即可接手。

### 6.1 各仓库状态

最后更新：2026-12-05（Grafana 曲线摘要与私网来源推送后）

| 仓库 | 分支 | HEAD | 提交主题 | 工作区 |
| --- | --- | --- | --- | --- |
| ai-knowledge-server | master | `4bbfb22` | merge: Grafana 曲线摘要、私网来源与跨区域模板复用 | 干净 |
| ai-knowledge-web | master | `2b57b90` | merge: 引用来源折叠与 mini Dashboard 文案修正 | 干净 |
| ai-knowledge-parser | master | `cba2e32` | merge: CSV/TSV 完整解析与超限报错 | 干净 |
| ai-knowledge-deploy | master | 以 `git log -1` 为准 | 本次文档同步提交 | 干净 |

**四个仓库的 master 均已 push 到 GitHub，本地与 origin 同步（ahead=0）。**

附带推送的功能分支（便于回溯实现过程）：

| 仓库 | 功能分支 |
| --- | --- |
| ai-knowledge-server | `feat/observation-evidence`、`feat/grafana-mcp`、`feat/grafana-origins-mini-routing` |
| ai-knowledge-web | `feat/observation-evidence`、`feat/grafana-mcp`、`feat/citation-collapse` |
| ai-knowledge-parser | `feat/csv-xlsx-support` |
| ai-knowledge-deploy | `feat/grafana-mcp`、`feat/grafana-private-origins` |

> deploy 仓库的 HEAD 会随文档提交前进，以 `git log -1` 为准。

复现命令：

```bash
for r in ai-knowledge-server ai-knowledge-web ai-knowledge-parser ai-knowledge-deploy; do
  cd "/Users/yuanzihang/Desktop/files/ai/$r"
  printf '%s %s %s ahead=%s dirty=%s\n' "$r" "$(git branch --show-current)" \
    "$(git rev-parse --short HEAD)" \
    "$(git rev-list --count origin/$(git branch --show-current)..HEAD)" \
    "$(git status --porcelain | wc -l | tr -d ' ')"
done
```

### 6.2 运行环境

- Podman 8 个容器全部 healthy：`web`、`parser`、`postgres`、`minio`、`server`、
  `worker`、`nginx`、`xinference`；访问 <http://localhost:8080>。
- Xinference 只加载了 `bge-m3`（1024 维，`/v1/models` 已确认）。
  `bge-reranker-v2-m3` 在 qemu 下无法加载（`uv venv` SIGSEGV），
  因此 `RERANK_REQUIRED=false`，链路为「RRF 融合但不重排」。
- 本机 `.env`：`EMBEDDING_DIM=1024`、`EMBEDDING_TIMEOUT_SECONDS=300`
  （qemu 下 30 秒不够）、`EMBEDDING_BATCH_SIZE=8`、`LLM_*` 指向真实 deepseek 网关。
- 数据库有测试数据：`users=4`、`knowledge_bases=4`、`documents=4`、
  `document_chunks=7`（迁移 `0001`~`0009` 已应用）。

自查命令：

```bash
podman ps --format '{{.Names}}\t{{.Status}}'
scripts/model-status.sh
curl -s http://localhost:8080/healthz
podman exec ai-knowledge_postgres_1 psql -U ai_knowledge -d ai_knowledge -c \
  "SELECT (SELECT count(*) FROM users) users, (SELECT count(*) FROM knowledge_bases) kbs, (SELECT count(*) FROM documents) docs;"
```

### 6.3 已知缺口（按优先级）

1. **rerank 不可用**（环境限制）：需 arm64 镜像、提高 VM 或宿主机原生运行；
   当前已确认降级路径正常（`RERANK_REQUIRED=false`）。
2. **中文分词仍是 `simple`**：中文召回依赖 ILIKE 兜底，未接 zhparser / pg_jieba。
3. **RBAC / 数据隔离未实现**：`knowledge_base_members` 表已建，未做权限校验。
4. **未在真实集群验证 Helm**：仅 lint/template/k8s 1.29 schema。
5. **评估脚本只是骨架**：`internal/eval` 无测试集与基线，无法量化召回/回答质量。

### 6.4 接手步骤（可复制）

1. 按顺序读文档：`docs/README.md` → `docs/architecture.md` →
   `docs/progress.md`（本节）→ 按需 `docs/models.md` / `docs/deployment.md`。
2. 确认环境：

   ```bash
   cd /Users/yuanzihang/Desktop/files/ai/ai-knowledge-deploy
   podman ps --format '{{.Names}}\t{{.Status}}'
   scripts/model-status.sh
   curl -s http://localhost:8080/healthz
   ```

3. 确认代码状态与分支（见 6.1 脚本），再开始改代码；
   改动后用 `python3 scripts/validate-config.py` 自检。

### 6.5 本机环境注意事项

| 事项 | 说明 |
| --- | --- |
| GitHub 直连失败 | `github.com` DNS 解析失败，需走本机 Clash 代理；已配置 `git config --global http.https://github.com.proxy http://127.0.0.1:7897`，否则 `git fetch/push` 报 `Could not resolve host: github.com` |
| 镜像站 | `docker.m.daocloud.io`，拉取后需打回 `docker.io/...` 原名 |
| Go 模块 | 容器内 `proxy.golang.org` 不通，Dockerfile 默认 `GOPROXY=https://goproxy.cn,direct` |
| HuggingFace | `huggingface.co` 不可达，使用 `HF_ENDPOINT=https://hf-mirror.com` |
| 容器代理 | 容器继承宿主代理，内部服务名必须进 `NO_PROXY`（compose 已处理，勿声明空 `HTTP_PROXY`） |
| Podman machine | 4C/6G；不要重复 `podman machine init`，不要 `down -v` 清卷 |
| 本地规划原文 | `docs/ai-knowledge-base.md` 被 `.gitignore` 忽略，不修改、不提交 |
