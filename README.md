# ai-knowledge 部署仓库

本仓库负责 **AI 知识库平台** 的部署与基础设施：把 `ai-knowledge-web`、`ai-knowledge-server`、`ai-knowledge-parser` 三个应用镜像，与 PostgreSQL（pgvector）、MinIO、Nginx 组合成可运行的单机环境，并提供 Helm Chart 以支持后续迁移到 Kubernetes。

> 本仓库**不包含业务代码**，也不构建应用镜像。镜像由各自的代码仓库构建并推送，这里只引用固定版本。

## 文档

完整的平台文档在 [docs/README.md](docs/README.md)（文档中心），按主题分为：

| 文档 | 内容 |
| --- | --- |
| [docs/architecture.md](docs/architecture.md) | 系统拓扑、入库与问答链路、数据模型 |
| [docs/tech-stack.md](docs/tech-stack.md) | 技术栈与选型理由、明确不引入的组件 |
| [docs/api-contract.md](docs/api-contract.md) | 网关路由、端口与健康检查、业务接口概览 |
| [docs/deployment.md](docs/deployment.md) | Podman 本地部署、Helm/K8s、代理、密钥、备份 |
| [docs/models.md](docs/models.md) | LLM / Embedding / Rerank 配置、维度迁移、评估 |
| [docs/progress.md](docs/progress.md) | 各仓库完成度与已实际验证的能力 |
| [docs/decisions.md](docs/decisions.md) | 关键架构决策记录（ADR） |

本 README 侧重**怎么把栈跑起来**；文档中心侧重**为什么这样设计、当前状态如何**。

## 整体拓扑

```mermaid
flowchart LR
    User[浏览器 / 客户端] -->|"网关端口 / 与 /api/"| Nginx[Nginx 网关]
    Nginx -->|"/ 静态资源 + SPA 回退"| Web[web :80<br/>Vue + Nginx]
    Nginx -->|"/api/ 反向代理"| Server[server :8080<br/>Go]
    Nginx -.->|"/parse 显式 404"| Blocked((不对外))
    Server -->|"PARSER_BASE_URL"| Parser[parser :8090<br/>Python FastAPI]
    Server -->|"DATABASE_URL"| Postgres[(PostgreSQL 16<br/>+ pgvector)]
    Server -->|"S3_*"| MinIO[(MinIO<br/>S3 兼容)]
    Server -->|"LLM_API_KEY（远程 deepseek-flash）"| LLM[远程 LLM]
    Server -->|"EMBEDDING_* / RERANK_*"| Xinf[Xinference :9997<br/>BGE-M3 / BGE-Reranker]
    Worker[worker<br/>异步任务] -->|"领取 document_tasks"| Postgres
    Worker -->|"embedding"| Xinf
    Worker -->|"PARSER_BASE_URL"| Parser
    Worker -->|"S3_*"| MinIO
    Parser -.->|"解析临时文件"| DocData[(docdata 卷)]
```

要点：

- 浏览器只访问 Nginx（默认 `http://localhost:8080`）。
- `/api/` 全部转发到 server；`/` 提供 web 静态资源并做 Vue Router history 回退。
- parser 仅供 server 在内网通过 `PARSER_BASE_URL` 调用，**不通过网关暴露**。
- 健康检查：server 为 `GET /health`（根路径，`/api/v1` 分组内没有 health），parser 为 `GET /api/v1/health`，web 为 `GET /`，nginx 为 `GET /healthz`。
- PostgreSQL 与 MinIO 只绑定 `127.0.0.1`，方便本机调试，不暴露到公网。
- 本地模型由 Xinference 提供（`profile: models`，默认不随 `up -d` 启动），
  embedding 为 BGE-M3（1024 维）、rerank 为 BGE-Reranker-v2-M3；LLM 仍走远程 deepseek-flash。
- 当前架构**未引入 Redis**，如后续需要缓存，可在 compose 中启用 `redis` profile（已注释示例）。

## 目录结构

```text
ai-knowledge-deploy/
├── docker-compose.yml          # 单机编排：web/server/worker/parser/postgres/minio/nginx/xinference
├── .env.example                # 环境变量模板（复制为 .env 后修改）
├── nginx/
│   ├── nginx.conf              # 全局配置：gzip、上传上限、日志
│   └── conf.d/default.conf     # 路由：/、/api/、/parse、SSE 配置
├── postgres/init/
│   └── 01-extensions.sql       # 首次初始化时创建 vector / pg_trgm 扩展
├── helm/ai-knowledge/          # Kubernetes Chart（migrate hook、安全上下文、PDB/HPA/NP 等）
├── k8s/
│   ├── values-prod.yaml        # 生产基线 values（占位符需替换）
│   └── manifests/              # make k8s-render 生成的纯 YAML 快照（GENERATED）
├── Makefile                    # make k8s-render / chart-lint / validate
├── scripts/
│   ├── dev-up.sh               # 启动并等待健康检查
│   ├── dev-down.sh             # 停止（可选删除卷/镜像）
│   ├── db-migrate.sh           # 执行 server 的数据库迁移
│   ├── backup-db.sh            # pg_dump 备份并按份数保留
│   ├── check-env.sh            # 校验 .env 是否齐全、是否仍为占位符
│   ├── model-up.sh             # 启动 Xinference 并加载 BGE-M3 / Reranker
│   ├── model-status.sh         # 查看已加载模型与实测向量维度
│   ├── sql/embedding-dim.sql   # 调整 vector 列维度（空表安全）
│   └── validate-config.py      # 无 Docker 环境下的配置自检
├── docs/api-contract.md        # 网关路由与端口/健康检查约定
├── .github/workflows/ci.yml    # YAML 校验 + shellcheck + helm lint/template
└── README.md
```

## 首次部署

### 0. 前置条件

- 服务器或开发机安装 Docker 24+ 与 Docker Compose v2（`docker compose version` 可用）。
- 三个应用仓库已按统一版本构建并推送镜像：

  | 镜像 | 来源仓库 | 容器端口 |
  | --- | --- | --- |
  | `ai-knowledge-web:<tag>` | ai-knowledge-web | 80 |
  | `ai-knowledge-server:<tag>` | ai-knowledge-server | 8080 |
  | `ai-knowledge-parser:<tag>` | ai-knowledge-parser | 8090 |

- 若在本机联调且三个仓库与本仓库位于同级目录，可直接 `scripts/dev-up.sh --build-local` 构建，无需预先推送。

### 1. 准备环境变量

```bash
cp .env.example .env
# 修改所有 CHANGE_ME 占位符，尤其是 JWT_SECRET / POSTGRES_PASSWORD / MINIO_ROOT_PASSWORD
openssl rand -hex 32      # 生成 JWT_SECRET
openssl rand -base64 24   # 生成数据库/MinIO 密码
```

校验：

```bash
scripts/check-env.sh
```

该脚本会检查必需变量、数字型变量，以及是否仍有 `CHANGE_ME` 占位符；缺失时以非 0 退出。

#### 密钥放在仓库外（推荐）

按推荐顺序选择一种，不要把真实密钥写进会被提交的文件：

**1）shell 导出单个变量（推荐，零文件）**

已导出的环境变量会覆盖 `.env` 中的同名插值，未导出的仍来自 `.env`：

```bash
export LLM_API_KEY='sk-...'
export EMBEDDING_API_KEY='...'
scripts/dev-up.sh

# Podman 等价写法（只覆盖导出的项）
LLM_API_KEY='sk-...' python3 -m podman_compose up -d server worker
```

适合只补一两个敏感项；`export` 只在当前 shell 会话有效。

**2）完整 env 文件放仓库外**

```bash
mkdir -p ~/.config/ai-knowledge
cp .env ~/.config/ai-knowledge/secrets.env     # 必须先复制完整 .env
chmod 600 ~/.config/ai-knowledge/secrets.env
$EDITOR ~/.config/ai-knowledge/secrets.env

scripts/dev-up.sh --env-file ~/.config/ai-knowledge/secrets.env
# Podman：
python3 -m podman_compose --env-file ~/.config/ai-knowledge/secrets.env up -d
```

> 重要：`--env-file` 是**替代** `.env`，不是叠加。只放一个 `LLM_API_KEY` 的文件会让
> `DATABASE_URL`、`S3_BUCKET` 等全部变成空值，栈会直接不可用。`scripts/dev-up.sh`
> 会检查 `DATABASE_URL` / `POSTGRES_PASSWORD` / `JWT_SECRET` / `S3_BUCKET`，
> 缺失时直接报错退出。`scripts/check-env.sh --env-file` 同样是替代语义。

**3）直接写在 `.env`**

`.env` 已被 `.gitignore` 忽略，不会提交。可用以下命令确认：

```bash
git check-ignore -v .env          # 输出 .gitignore 命中行
git ls-files | grep -E '^\.env$' || echo ".env 未被 git 跟踪"
```

仍然建议 `chmod 600 .env`，并且不要把密钥粘贴到 issue/聊天/提交信息中。

**Kubernetes**：不要写进 `values.yaml`。使用 Secret（`kubectl create secret generic ...`，
chart 通过 `secret.existingSecret` 引用），生产建议配合 external-secrets / sealed-secrets
从密钥管理系统同步，详见「部署到 Kubernetes」章节。

### 2. 启动

```bash
scripts/dev-up.sh
```

脚本会：

1. 检查 Docker daemon 与 `.env`；
2. 确认三个应用镜像存在（或使用 `--build-local` 现场构建）；
3. `docker compose up -d`；
4. 轮询 `web / server / parser / postgres / minio / nginx` 的健康状态，超时（默认 240s）即失败。

访问：

- 前端：`http://localhost:8080`（`GATEWAY_PORT` 可改）
- API：`http://localhost:8080/api/`
- MinIO Console：`http://localhost:9001`（仅本机）
- PostgreSQL：`127.0.0.1:5432`（仅本机）

### 3. 创建对象存储桶

server 启动时默认会幂等确保桶存在（`S3_AUTO_CREATE_BUCKET=true`，失败只告警）。
如果关闭了自动创建或凭据没有 CreateBucket 权限，可手动执行一次
（K8s 使用 Helm 时另有 bucket-init Job，见下文）：

```bash
set -a; . ./.env; set +a
docker run --rm --network ai-knowledge \
  -e "MC_HOST_local=http://${MINIO_ROOT_USER}:${MINIO_ROOT_PASSWORD}@minio:9000" \
  minio/mc mb --ignore-existing "local/${S3_BUCKET}"
```

### 4. 执行数据库迁移

迁移文件由 server 仓库维护，脚本默认直接运行 server 镜像内的 `/usr/local/bin/migrate`
（读取 `DATABASE_URL`，执行镜像内 `/app/migrations`）：

```bash
scripts/db-migrate.sh
# 只打印将执行的命令：
scripts/db-migrate.sh --dry-run
# 使用宿主机上的迁移目录（挂载到容器 /migrations）：
scripts/db-migrate.sh --dir ../ai-knowledge-server/migrations
# 必须使用 golang-migrate 容器时（需可拉取 migrate/migrate）：
scripts/db-migrate.sh --runner golang-migrate --dir ../ai-knowledge-server/migrations
```

脚本会自动探测 `podman` 或 `docker`，也可用 `CONTAINER_RUNTIME=podman` 强制指定。

### 5. 配置模型服务

第一版默认组合：

| 用途 | 服务 | 默认值 |
| --- | --- | --- |
| 对话 LLM | 远程 deepseek-flash（OpenAI 兼容） | `LLM_BASE_URL` / `LLM_API_KEY` / `LLM_MODEL` |
| Embedding | 本地 Xinference + BGE-M3 | `http://xinference:9997/v1`，`bge-m3`，**1024 维** |
| Rerank | 本地 Xinference + BGE-Reranker-v2-M3 | `http://xinference:9997/v1`，`bge-reranker-v2-m3` |

```bash
# 1) 配置远程 LLM（密钥建议用 shell export，见「密钥放在仓库外」）
export LLM_API_KEY='sk-...'
# 2) 启动本地模型服务并加载两个模型（首次下载约 4.5GB）
scripts/model-up.sh
# 3) 校验维度与配置
scripts/model-status.sh
```

`LLM_API_STYLE` 选择对话协议：

- `chat`（默认）：调用 `POST /chat/completions`；
- `responses`：调用 `POST /responses`。

两种协议只影响 LLM 调用层，检索/入库逻辑不变。**Responses API 不提供 embedding**，
向量化仍需单独配置 `EMBEDDING_*`（否则文档会明确 failed）。

> `EMBEDDING_DIM` 必须与 embedding 模型输出维度、数据库向量列/索引一致。
> bge-m3 为 1024 维；server 初始迁移按 1536 建表，`scripts/db-migrate.sh` 会自检，
> 详见「本地模型服务（Xinference）」。

### 本地模型服务（Xinference）

compose 中的 `xinference` 服务使用 profile `models`，默认 `podman-compose up -d` 不会启动，
避免首次拉起就下载数 GB 权重：

```bash
scripts/model-up.sh                        # 启动 + 等待健康 + 加载两个模型
scripts/model-up.sh --no-launch            # 只启动容器
podman-compose --profile models up -d xinference   # 等价的手动启动
```

- 镜像：`XINFERENCE_IMAGE`，默认 `docker.m.daocloud.io/xprobe/xinference:latest`
  （镜像站加速）；生产可换成官方固定版本，如 `xprobe/xinference:v1.7.0`。
- 权重下载：容器设置 `HF_ENDPOINT=https://hf-mirror.com`（huggingface.co 在部分网络不可达）。
  bge-m3 约 2.2GB、bge-reranker-v2-m3 约 2.2GB，合计约 4.5GB。
- 缓存：命名卷 `xinference-cache` 挂到容器内 `/root/.xinference`（`XINFERENCE_HOME`），
  重启/重建容器不会重复下载；删除卷（`podman-compose down -v`）才会重新下载。
  Xinference 默认使用 `~/.xinference`，官方镜像以 root 运行时即 `/root/.xinference`；
  若你换用的镜像以非 root 用户运行，请把 `XINFERENCE_HOME` 与卷挂载改成该用户家目录
  （例如 `/home/xinference/.xinference`）。
- 网络：容器内监听 9997，仅 compose 内网可达，**不映射宿主机**。需要本机直连时把
  `docker-compose.yml` 中被注释的 `ports` 打开（仅绑定 `127.0.0.1`）。
- 依赖关系：`xinference` **不在** server/worker 的 `depends_on` 中。模型服务可能尚未加载，
  server 仍应能启动；embedding/rerank 调用失败会返回明确错误（文档入库为 failed）。

加载模型（`scripts/model-up.sh` 已自动执行，也可手动）：

```bash
cid=$(podman ps --filter name=xinference --format '{{.ID}}' | head -1)
podman exec "$cid" xinference launch --model-name bge-m3 --model-type embedding --model-uid bge-m3
podman exec "$cid" xinference launch --model-name bge-reranker-v2-m3 --model-type rerank --model-uid bge-reranker-v2-m3
podman exec "$cid" xinference list        # 确认 UID 与状态
```

> `--model-uid` 必须与 `.env` 的 `EMBEDDING_MODEL` / `RERANK_MODEL` 一致（默认 `bge-m3` /
> `bge-reranker-v2-m3`）。不同 Xinference 版本参数可能略有差异，以镜像文档为准。

验证接口（从 server 容器内访问，避免依赖宿主机端口）：

```bash
# Embedding：应返回 1024 个浮点数
podman exec ai-knowledge_server_1 wget -qO- --header='Content-Type: application/json' \
  --post-data='{"model":"bge-m3","input":["你好"]}' http://xinference:9997/v1/embeddings | head -c 160

# Rerank：应返回 results[].relevance_score
podman exec ai-knowledge_server_1 wget -qO- --header='Content-Type: application/json' \
  --post-data='{"model":"bge-reranker-v2-m3","query":"部署","documents":["Podman 部署","天气"]}' \
  http://xinference:9997/v1/rerank | head -c 240
```

也可以直接运行 `scripts/model-status.sh`（列出模型、实测维度、对比库中列类型）。

#### 维度与数据库迁移

server 的初始迁移把 `document_chunks.embedding` 建成 `vector(1536)`，切换到 bge-m3（1024）
时必须同步调整列与 HNSW 索引：

- `scripts/db-migrate.sh` 迁移后会自检：
  - 维度一致：跳过；
  - 不一致且表为空：自动执行 `scripts/sql/embedding-dim.sql`（安全）；
  - 不一致且表非空：输出警告，需要重新向量化历史文档。
- Helm：`config.embedding.dim != 1536` 时会额外渲染 `embedding-dim` Job（hook weight -4，
  在 migrate 之后），逻辑同上；表非空时 Job 失败并提示，避免静默丢向量。
- 手动执行：

```bash
podman exec ai-knowledge_postgres_1 psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -v ON_ERROR_STOP=1 -v dim=1024 -f /dev/stdin < scripts/sql/embedding-dim.sql
```

#### 资源与延迟预期

- `XINFERENCE_MEMORY_LIMIT` 默认 `4g`（**不得超过 Podman machine 内存**）。4C/6G 的 VM 建议 4g；16GB VM 可用 8g；
  容器 VM 内存不足时模型加载会 OOM，先调大 Podman machine 内存。
- CPU 推理的现实预期：短文本 embedding 单条约 50–300ms，rerank 10 条文档约 0.3–1s；
  并发能力有限，文档批量入库时 worker 会较慢，但不会失败。
- 有 GPU 时建议按 Helm 的 `xinference` 配置独立部署，或改用托管 embedding 服务。

#### 常见问题（Xinference）

| 现象 | 处理 |
| --- | --- |
| `expected 1536 dimensions, not 1024` | 数据库列与 `EMBEDDING_DIM` 不一致；执行 `scripts/db-migrate.sh` 查提示 |
| 权重下载失败 / 超时 | 确认 `HF_ENDPOINT=https://hf-mirror.com`；必要时用 `XINFERENCE_MODEL_SRC=modelscope` |
| `model not found` / UID 不存在 | `xinference list` 确认 UID；用 `--model-uid` 与 `.env` 对齐 |
| 加载时容器 OOM / 被杀 | 调大 Podman machine 内存与 `XINFERENCE_MEMORY_LIMIT` |
| 宿主机 curl 9997 无响应 | 默认不映射端口，属预期；用 `podman exec` 或临时打开 loopback 映射 |

## 环境变量

完整清单见 `.env.example`（含中文注释）。核心变量：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `IMAGE_TAG` | `latest` | 三个应用镜像的 tag，生产必须固定版本 |
| `GATEWAY_PORT` | `8080` | 宿主机对外端口，容器内 Nginx 固定 80 |
| `NGINX_IMAGE_TAG` | `1.27-alpine` | Nginx 镜像 tag |
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` | `ai_knowledge` / 占位符 / `ai_knowledge` | 数据库初始化账号 |
| `POSTGRES_PORT` | `5432` | 宿主机调试端口（仅 127.0.0.1） |
| `DATABASE_URL` | `postgres://...@postgres:5432/ai_knowledge?sslmode=disable` | server 连接串，改密码时需同步 |
| `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` | 占位符 | MinIO 管理员账号 |
| `MINIO_IMAGE_TAG` | `latest` | MinIO 镜像 tag，建议固定为 RELEASE.* |
| `MINIO_API_PORT` / `MINIO_CONSOLE_PORT` | `9000` / `9001` | 宿主机调试端口（仅 127.0.0.1） |
| `S3_ENDPOINT` | `http://minio:9000` | server 访问对象存储的地址；支持 `http://minio:9000` 与 `minio:9000` 两种写法（无 scheme 时 server 自动推断为 TLS） |
| `S3_BUCKET` | `ai-knowledge` | 桶名；server 默认会自动确保存在，见下 |
| `S3_AUTO_CREATE_BUCKET` | `true` | server 启动时幂等确保桶存在（失败只告警） |
| `S3_ACCESS_KEY` / `S3_SECRET_KEY` | 占位符 | 应用访问密钥 |
| `PARSER_BASE_URL` | `http://parser:8090` | server 调用 parser 的内网地址 |
| `JWT_SECRET` | 占位符 | 登录令牌签名密钥，**必须替换** |
| `LLM_BASE_URL` / `LLM_API_KEY` / `LLM_MODEL` | 空 | OpenAI 兼容的大模型接口 |
| `LLM_API_STYLE` | `chat` | 对话协议：`chat`（/chat/completions）或 `responses`（/responses） |
| `EMBEDDING_BASE_URL` | `http://xinference:9997/v1` | 向量化服务（Xinference 的 OpenAI 兼容端点） |
| `EMBEDDING_MODEL` | `bge-m3` | 模型 UID，需与 `xinference launch --model-uid` 一致 |
| `EMBEDDING_DIM` | `1024` | bge-m3 维度，必须与数据库 vector 列一致 |
| `RERANK_BASE_URL` | `http://xinference:9997/v1` | 重排服务 |
| `RERANK_MODEL` | `bge-reranker-v2-m3` | 重排模型 UID |
| `XINFERENCE_IMAGE` | `docker.m.daocloud.io/xprobe/xinference:latest` | 本地模型服务镜像 |
| `XINFERENCE_PORT` | `9997` | 容器内端口（仅内网） |
| `XINFERENCE_MEMORY_LIMIT` | `4g` | 容器内存上限（不要超过 VM 内存） |
| `HF_ENDPOINT` | `https://hf-mirror.com` | 权重下载源 |
| `PARSER_PORT` | `8090` | parser 容器端口，需与 `PARSER_BASE_URL`、健康检查一致 |
| `PARSER_MAX_FILE_SIZE_MB` | `100` | parser 单文件上限，需与 Nginx 的 `client_max_body_size` 一致 |
| `PARSER_ENABLE_DOCLING` | `false` | 是否启用 Docling 高级解析 |
| `PARSER_TEMP_DIR` | `/data/documents` | parser 临时目录（compose/Helm 均挂载 docdata 到此路径） |
| `PARSER_LOG_LEVEL` | `info` | parser 日志级别 |
| `BACKUP_DIR` / `BACKUP_KEEP` | `./data/backups` / `7` | 备份目录与保留份数 |

> parser 的 pydantic settings 使用 `env_prefix=PARSER_`，只识别上表中的 `PARSER_*` 变量；写成 `PORT` / `MAX_UPLOAD_MB` / `ENABLE_DOCLING` 会被静默忽略。

> 其余 server 运行时变量（`DATABASE_MAX_OPEN_CONNS` / `DATABASE_MAX_IDLE_CONNS`、
> `STORAGE_LOCAL_DIR`、`S3_REGION` / `S3_USE_SSL`、`PARSER_TIMEOUT_SECONDS`、
> `LLM_TIMEOUT_SECONDS`、`EMBEDDING_TIMEOUT_SECONDS`、`RERANK_TIMEOUT_SECONDS`、
> `JWT_TTL_HOURS`、`SERVER_MODE`、`TASK_POLL_INTERVAL_SECONDS`）见 `.env.example`，
> compose 与 Helm 均已转发。

## 日常运维

```bash
scripts/dev-up.sh                # 启动并等待健康
scripts/dev-down.sh              # 停止容器（保留数据卷）
scripts/dev-down.sh --volumes    # 停止并删除数据卷（危险）
scripts/backup-db.sh             # 备份数据库到 ./data/backups
scripts/backup-db.sh --dir /backup --keep 14
```

> 以上脚本面向 Docker。Podman 环境请使用 Podman 部署章节的 `podman-compose` 命令；
> 备份的等价写法：
>
> ```bash
> podman exec -T ai-knowledge_postgres_1 \
>   pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --clean --if-exists \
>   | gzip -9 > "backup-$(date +%Y%m%d-%H%M%S).sql.gz"
> ```

备份建议加入 cron（按服务器时区）：

```cron
0 3 * * * cd /opt/ai-knowledge-deploy && ./scripts/backup-db.sh >> ./data/backup.log 2>&1
```

对象存储数据不在 `backup-db.sh` 范围内。生产环境请使用云对象存储的版本控制/跨区域复制，或定期用 `mc mirror` 同步 MinIO 数据。

## Podman 部署（macOS，无 Docker）

已在 macOS + Podman 5.8.2（arm64 Podman machine）+ podman-compose 1.6.0 上实测跑通。
Docker 与 Podman 二选一即可，下面的命令不依赖 `docker`。

### 1. 安装 compose provider

```bash
python3 -m pip install --user podman-compose
export PATH="$HOME/Library/Python/3.9/bin:$PATH"     # 或直接使用 python3 -m podman_compose
podman-compose --version
```

`podman compose` 需要额外 provider；本仓库直接使用独立的 `podman-compose`。

### 2. 准备基础镜像（受限网络）

Docker Hub 不可达时，从可用镜像站拉取并打回原名，Dockerfile 与 compose 无需改动：

```bash
for img in golang:1.23-alpine alpine:3.20 node:20-alpine nginx:1.27-alpine python:3.12-slim; do
  podman pull "docker.m.daocloud.io/library/$img"
  podman tag "docker.m.daocloud.io/library/$img" "docker.io/library/$img"
done

podman pull docker.m.daocloud.io/pgvector/pgvector:pg16
podman tag docker.m.daocloud.io/pgvector/pgvector:pg16 docker.io/pgvector/pgvector:pg16
```

MinIO 官方镜像在实测镜像站不可用，Harbor 上的 `library/minio:latest` 只有 linux/amd64，
在 arm64 Podman machine 的 qemu 下会崩溃。本地联调可使用仓库提供的 arm64 回退镜像
（从 Bitnami legacy 镜像提取官方 MinIO 二进制）：

```bash
podman pull docker.m.daocloud.io/bitnamilegacy/minio:latest
podman build -f scripts/podman/minio-fallback.Dockerfile -t minio/minio:latest scripts/podman
```

生产环境请使用官方 `minio/minio` 镜像或云对象存储。

### 3. 构建应用镜像

compose 已为 web / server / parser 提供 build 段（context 指向同级仓库）：

```bash
podman-compose build
# 等价的手动方式：
podman build -t ai-knowledge-server:latest ../ai-knowledge-server
podman build -t ai-knowledge-parser:latest ../ai-knowledge-parser
podman build -t ai-knowledge-web:latest ../ai-knowledge-web
```

> server 构建默认走 `GOPROXY=https://goproxy.cn,direct`（见 server 仓库 Dockerfile），
> 无法直连 proxy.golang.org 时也能完成 `go mod download`。

### 4. 配置并启动

```bash
cp .env.example .env
# 修改 JWT_SECRET / POSTGRES_PASSWORD / MINIO_ROOT_PASSWORD，必要时改 GATEWAY_PORT
scripts/check-env.sh

podman-compose up -d --no-build
podman ps --format '{{.Names}}\t{{.Status}}'
```

> 密钥建议放在仓库外：使用 shell `export` 覆盖单项，或按「密钥放在仓库外」章节使用
> 完整的仓库外 `--env-file`。注意 podman-compose 的 `--env-file` 同样是**替代** `.env`，
> 需要完整文件。

`depends_on` 的 `condition: service_healthy` 在 podman-compose 1.6 中可用：
postgres/minio 健康后再启动 parser，随后 server/worker、web，最后 nginx。

### 5. 初始化数据库与对象桶

```bash
scripts/db-migrate.sh          # 自动探测 podman，使用 server 镜像内的 migrate
```

桶不会自动创建。没有 `mc` 镜像时可用 boto3（也可在 MinIO Console 手动创建）：

```bash
python3 -m pip install --user boto3
python3 - <<'PY'
import boto3
from pathlib import Path
env = dict(
    line.split("=", 1) for line in Path(".env").read_text().splitlines()
    if line and not line.startswith("#") and "=" in line
)
s3 = boto3.client(
    "s3", endpoint_url="http://127.0.0.1:9000",
    aws_access_key_id=env["S3_ACCESS_KEY"],
    aws_secret_access_key=env["S3_SECRET_KEY"],
    region_name="us-east-1",
)
try:
    s3.create_bucket(Bucket=env["S3_BUCKET"])
except s3.exceptions.BucketAlreadyOwnedByYou:
    pass
print(sorted(b["Name"] for b in s3.list_buckets()["Buckets"]))
PY
```

### 6. 访问与停止

- 前端：`http://localhost:8080`（`GATEWAY_PORT` 可改）
- 网关健康：`http://localhost:8080/healthz`
- MinIO Console：`http://localhost:9001`（仅本机）
- PostgreSQL：`127.0.0.1:5432`（仅本机）

> server 的存活探针是容器内 `GET /health`，不经过网关；网关 `/api/v1/health`
> 会返回 404（`/api/v1` 分组内没有 health 路由），这是符合当前 API 契约的行为。

停止：

```bash
podman-compose down        # 停止容器，保留 pgdata/miniodata/docdata 命名卷
podman-compose down -v     # 连同数据卷一起删除（不可恢复，先备份）
podman machine stop        # 停止 Podman 虚拟机；所有容器随之停止，再次使用需 podman machine start
```

> 本机 `podman machine list` 可能为空，但 `podman-machine-default` 连接仍可用；
> **不要重复执行 `podman machine init`**，否则会创建第二台虚拟机。

实测结果（Podman 5.8.2 / podman-compose 1.6.0）：7 个容器均为 healthy；
`db-migrate.sh` 幂等通过；数据库存在 `vector 0.8.7`、`pg_trgm`、11 张表与
HNSW 余弦索引；上传文档可从 `pending` 流转到 `ready`（配置 Embedding 时）或
明确失败（未配置 Embedding 时）；网关 SSE、静态资源与 SPA 回退均正常。

### 代理环境（Clash / 企业代理）

Podman Desktop 与宿主机代理软件（Clash、Surge、企业网关）会把
`HTTP_PROXY` / `HTTPS_PROXY` / `NO_PROXY` 注入容器。这会带来两个真实故障：

1. **健康检查被代理劫持**：容器里的 `NO_PROXY` 常写成 `127.0.0.0/8` 这类 CIDR，
   Python 的 `urllib` 不识别，探针请求被发到代理并返回 502，容器明明正常却 `unhealthy`。
2. **内部服务不可达**：`http://xinference:9997/v1`、`http://parser:8090`、`http://minio:9000`
   这类服务名不在 `NO_PROXY` 中，server/worker 的 embedding、解析、对象存储请求会全部走代理。

本仓库的处理：

- compose 为**每个服务**注入 `NO_PROXY` / `no_proxy`，包含
  `localhost,127.0.0.1,::1,xinference,parser,minio,postgres,server,worker,web,nginx`
  以及 `ai-knowledge_<service>_1` 容器名形式；
- `HTTP_PROXY` / `HTTPS_PROXY` **不在 compose 中声明**：容器继承 Podman machine /
  Podman Desktop 注入的代理，外部 LLM 网关才能访问。若显式写成空值，会覆盖注入值，
  导致外部请求无法解析（这是实测踩过的坑）；
- 追加企业域名：在 `.env` 中设置 `EXTRA_NO_PROXY=.corp.example,.svc.local`（逗号分隔、不带空格），
  compose 会自动拼到 `NO_PROXY` 末尾；
- 健康检查绕开代理：parser / xinference 使用 TCP 连接探测；server / web / nginx 的
  busybox `wget` 不支持 `--no-proxy`，因此用清空 `http_proxy` 等变量的方式直连；
  minio 使用 `curl --noproxy '*'`；
- Helm 侧：`global.proxy.extraNoProxy` 可追加域名，ConfigMap 与各 Deployment 会渲染
  `NO_PROXY`（含 `<fullname>-server` 等 Service 名与 `.svc.cluster.local` 后缀）。

验证是否生效：

```bash
# 容器内应包含内部服务名
podman exec ai-knowledge_server_1 sh -c 'echo "$NO_PROXY"'
# 直连（不经过代理）：xinference 未启动时应是 connection refused，而不是代理 502
podman exec ai-knowledge_server_1 sh -c 'http_proxy= HTTP_PROXY= wget -qO- -T 3 http://xinference:9997/v1/models'
```

> 如果公司代理要求内部域名也走代理（少见），请从 `EXTRA_NO_PROXY` 中移除对应域名；
> 反过来说，**不要**用宿主机的 `NO_PROXY` 覆盖容器内的值，否则会丢失上述内部服务名。

### Podman 已知问题

| 现象 | 原因 / 处理 |
| --- | --- |
| `podman compose` 报找不到 provider | 未安装 docker-compose；直接用 `podman-compose` 命令（本仓库方案） |
| 构建时报 `FROM ... docker.io` 超时 | 未给镜像站镜像打 `docker.io/...` 标签；按第 2 步补 tag，或用 `--pull=never` |
| MinIO 容器起不来 / 拉取被拒绝 | 官方镜像不可达；使用 `scripts/podman/minio-fallback.Dockerfile`，或改用云对象存储 |
| 上传的文档一直是 `pending` | 缺少 worker 进程；compose 已包含 `worker` 服务，确认其健康状态 |
| 文档状态 `failed`，错误含 `embedding: service is not configured` | 未配置 Embedding；配置 `EMBEDDING_*` 后重启 server 与 worker |
| nginx 启动报 `proxy_pass cannot have URI part ... in named location` | 已在 `nginx/conf.d/default.conf` 用 `rewrite ... break` 修复；旧版本配置需同步 |
| 旧版 podman-compose 忽略 `depends_on` 条件 | 升级到 1.6+，或按 postgres/minio → parser → server/worker → web → nginx 顺序分步启动 |

## 固定镜像版本

`IMAGE_TAG` 是唯一的版本开关：

```bash
# .env
IMAGE_TAG=2024.11.30-1        # 或 git commit sha
MINIO_IMAGE_TAG=RELEASE.2024-09-13T20-26-02Z
NGINX_IMAGE_TAG=1.27-alpine
```

CI 构建时把同一个 tag 推给三个镜像，部署侧只需改一行；`latest` 仅用于本地联调。

如果镜像位于私有仓库（如 `registry.example.com/ai`），在 `docker-compose.yml` 的 `image:` 前追加前缀，或先把镜像 `docker tag` 成同名本地镜像；不要改写 `ai-knowledge-*` 的基础命名，否则 Helm values 与文档会不一致。

## 常见问题

### SSE 不流式 / 回答一次性出现

1. 确认经过的是本仓库的 Nginx：`/api/` 已配置 `proxy_buffering off`、`proxy_cache off`、`proxy_read_timeout 3600s` 和 `X-Accel-Buffering: no`。
2. 若前置了云负载均衡/CDN，同样需要关闭响应缓冲、把空闲超时调到 ≥ 300s。
3. 不要对 `text/event-stream` 启用 gzip（本项目 gzip 类型中未包含它）。
4. server 侧需按事件 `Flush()`，否则 Nginx 无内容可推。
5. 浏览器开发者工具确认响应头 `Content-Type: text/event-stream`、`Cache-Control: no-cache`。

### 上传大文件报 413 Request Entity Too Large

- Nginx：`nginx/nginx.conf` 的 `client_max_body_size 100m`。
- parser：`.env` 的 `PARSER_MAX_FILE_SIZE_MB`（默认 100）。
- 若走云 LB / Ingress，还需同步其请求体上限；Helm 的 Ingress 注解已设置 `proxy-body-size: 100m`。
- 修改后执行 `docker compose restart nginx parser`（Helm 环境重新 `helm upgrade`）。

### 提示 `type "vector" does not exist` / pgvector 扩展缺失

初始化脚本 `postgres/init/01-extensions.sql` 只在**数据卷为空**时执行。已有数据时手动创建：

```bash
docker compose exec postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -c 'CREATE EXTENSION IF NOT EXISTS vector;'
docker compose exec postgres psql -U "$POSTGRES_USER" -d "$POSTGRES_DB" \
  -c "SELECT extversion FROM pg_extension WHERE extname='vector';"
```

同时确认使用的是 `pgvector/pgvector:pg16` 镜像；换成官方 `postgres:16` 会缺少扩展。

### 启动时报缺少镜像

```text
缺少镜像: ai-knowledge-server:latest
```

按提示在对应仓库构建并打标签，或使用 `scripts/dev-up.sh --build-local`，或从镜像仓库拉取后修改 `IMAGE_TAG`。

### MinIO 报 `NoSuchBucket`

server 默认会在启动时尝试创建桶（`S3_AUTO_CREATE_BUCKET=true`）；失败只告警。
请检查凭据是否有 CreateBucket 权限，或按「首次部署 → 创建对象存储桶」手动创建，
也可登录 MinIO Console 操作。

### 端口被占用

修改 `.env` 的 `GATEWAY_PORT` / `POSTGRES_PORT` / `MINIO_API_PORT` / `MINIO_CONSOLE_PORT` 后重启。

## 部署到 Kubernetes

本地开发用 Podman/compose；线上使用本 chart。两者使用相同的三个应用镜像，
但线上不包含 nginx 容器，网关由 Ingress Controller 承担。

### 两种落地方式

| 方式 | 数据库迁移 | 适用场景 |
| --- | --- | --- |
| Helm（`helm/ai-knowledge`） | `pre-install` / `pre-upgrade` hook Job 自动执行 | 生产推荐，支持升级/回滚/参数化 |
| 纯 YAML（`k8s/manifests/ai-knowledge.yaml`） | 需手动执行迁移 Job | 无法使用 Helm 的 GitOps/审计场景 |

### 前置条件

- Kubernetes >= 1.24（`autoscaling/v2`、`policy/v1` PDB）。
- Ingress Controller（默认假设 ingress-nginx；NetworkPolicy 依赖其 namespace 标签
  `kubernetes.io/metadata.name=ingress-nginx`，不同实现请改
  `networkPolicy.ingressControllerNamespaceSelector`）。
- StorageClass：开启 `server.persistence` 或内置 postgres/minio 时需要；server 多副本需 RWX。
- metrics-server：启用 HPA 时需要，且容器已设置 CPU requests。
- 私有仓库：提前创建 pull secret（`global.imagePullSecrets`）。
- 对象存储：**K8s 下必须配置 S3**（`minio.enabled=true` 自建 MinIO，或 `minio.external.endpoint` 外部 S3）；
  若确实要用本地盘，开启 `server.persistence.enabled=true` 并把 `/app/data` 挂到
  RWX PVC（server 与 worker 共用），否则 chart 渲染阶段会直接 `fail` 报错。

### Chart 已包含的生产能力

- 迁移 Job：`pre-install,pre-upgrade`、权重 `-5`、`hook-succeeded` 清理；
  入口 `/usr/local/bin/migrate -dir /app/migrations`（与 server 仓库 `cmd/migrate` 一致）。
- 共享 ServiceAccount（默认不挂载 API token，支持 IRSA/Workload Identity 注解）。
- `global.imagePullSecrets` 注入所有 Pod（含可选 postgres/minio 与迁移 Job）。
- Pod/容器安全上下文：`runAsNonRoot`、UID/GID 10001、`seccompProfile: RuntimeDefault`、
  禁止提权、drop ALL、`readOnlyRootFilesystem`；web 仅额外保留 `NET_BIND_SERVICE` 绑定 80。
- 分层探针：startup/readiness/liveness 分离；parser 冷启动阈值更大；worker 只有
  startup/readiness（无 liveness，避免误杀长任务）。
- 滚动更新 `maxUnavailable: 0 / maxSurge: 1`、`revisionHistoryLimit`、
  可调 `terminationGracePeriodSeconds`（server 60s、worker 90s，便于 SSE 排空）。
- `checksum/config`、`checksum/secret`：ConfigMap 或 chart 管理的 Secret 变化会触发滚动。
- 可选 PDB、HPA（`autoscaling/v2`，默认 server/worker）、topologySpreadConstraints、
  同组件 podAntiAffinity 预设。
- 可选 NetworkPolicy：默认拒绝 + 仅放行 Ingress→web/server、server/worker→parser、
  server/worker→postgres/minio、DNS 与 443/5432/9000 出站；支持 `extraEgress` 扩展。
- resources 默认值与可覆盖值（parser 内存上限 2Gi）；不使用 0 requests。
- 可选内置 PostgreSQL/MinIO（MinIO 使用 Recreate + RWO PVC，并由 bucket-init Job 自动建桶；
  仅适合测试/小规模，生产建议托管服务）。

### 自建 MinIO（不买云）

不需要购买云对象存储，chart 支持 `minio.enabled=true` 的单副本 MinIO：

- 凭据：未显式设置 `secret.data.s3AccessKey` / `s3SecretKey` 时，自动复用
  `minio.auth.rootUser` / `rootPassword`，避免默认值不一致导致 403；显式覆盖时必须保持一致。
- 桶：`buckets.init.enabled`（默认 true）会渲染 `post-install,post-upgrade` 的
  `minio/mc` Job，执行 `mc alias set` + `mc mb --ignore-existing`，失败保留 Job 供排查。
- server 在 `S3_AUTO_CREATE_BUCKET=true`（默认）时也会启动时确保桶存在，与 Job 双保险。
- 外部 S3（云对象存储）不会渲染桶 Job，桶由 IaC/云控制台创建。
- compose 路径 server 默认也会自动建桶；仅在关闭 `S3_AUTO_CREATE_BUCKET` 或权限不足时，
  按「首次部署 → 3. 创建对象存储桶」手动执行一次。
- MinIO 使用 `Recreate` 策略 + RWO PVC，避免滚动升级时新旧 Pod 争抢卷。

### 1. 创建 namespace 与 Secret

```bash
kubectl create namespace ai-knowledge

kubectl -n ai-knowledge create secret generic ai-knowledge-secret \
  --from-literal=DATABASE_URL='postgres://USER:PASSWORD@DBHOST:5432/ai_knowledge?sslmode=require' \
  --from-literal=JWT_SECRET="$(openssl rand -hex 32)" \
  --from-literal=S3_ACCESS_KEY='ACCESS_KEY' \
  --from-literal=S3_SECRET_KEY='SECRET_KEY' \
  --from-literal=LLM_API_KEY='' \
  --from-literal=EMBEDDING_API_KEY='' \
  --from-literal=RERANK_API_KEY=''
```

测试环境也可以 `--set secret.create=true` 让 chart 创建 Secret，但必须覆盖
`secret.data.*` 占位符，生产不建议把密钥写进 values。

### 2. 安装 / 升级 / 回滚

```bash
helm upgrade --install ai-knowledge helm/ai-knowledge \
  --namespace ai-knowledge \
  --set image.tag=2024.11.30-1 \
  --set secret.existingSecret=ai-knowledge-secret \
  --set minio.external.endpoint=https://s3.example.com \
  --set ingress.enabled=true \
  --set ingress.host=kb.example.com

# 生产基线示例（含 HPA/PDB/NetworkPolicy/Ingress/TLS）
helm upgrade --install ai-knowledge helm/ai-knowledge \
  --namespace ai-knowledge -f k8s/values-prod.yaml

helm history ai-knowledge -n ai-knowledge
helm rollback ai-knowledge <REVISION> -n ai-knowledge
```

> 数据库迁移只做向上迁移；`helm rollback` 不会回滚 SQL。回滚应用版本前请确认
> 数据库结构仍兼容。

### 3. 检查迁移 Job

```bash
kubectl -n ai-knowledge get jobs -l app.kubernetes.io/component=migrate
kubectl -n ai-knowledge logs job/ai-knowledge-migrate
```

成功时 Job 会被 `hook-succeeded` 自动删除；失败时保留，可查看日志与
`kubectl describe job`。注意 `pre-upgrade` 使用的是**升级前**的 Secret：
如果本次同时修改了 `DATABASE_URL`，请先手动更新 Secret 或单独执行迁移。

### 4. 验证与运维

```bash
kubectl -n ai-knowledge get pods,svc,ingress,hpa,pdb
kubectl -n ai-knowledge get networkpolicy          # 已启用时
kubectl -n ai-knowledge rollout status deploy/ai-knowledge-server
```

- 扩缩容：默认 HPA 只作用于 server/worker（`autoscaling.components` 可加 web/parser）；
  启用 HPA 的组件不再写死 `replicas`，升级不会覆盖副本数。手动扩容用
  `kubectl scale deploy/ai-knowledge-server --replicas=N`（会与 HPA 冲突，二选一）。
- PDB：`web/server/worker/parser.pdb.enabled` + `minAvailable`，滚动升级/节点维护时保护可用性。
- 备份：托管数据库用云快照/PITR；自建库可用
  `kubectl exec deploy/ai-knowledge-postgresql -- pg_dump ...`，PVC 可用 VolumeSnapshot；
  对象存储启用版本控制/跨区域复制。

### 5. 纯 YAML（不使用 Helm）

```bash
make k8s-render        # helm template -> k8s/manifests/ai-knowledge.yaml
kubectl apply -f k8s/manifests/ai-knowledge.yaml
```

生成文件顶部带 `GENERATED ... DO NOT EDIT` 提示，chart/values 变更后必须重新生成。
`kubectl apply` 不会执行 Helm hook，因此首次部署需手动跑迁移：

```bash
# 方式一：从 chart 渲染迁移 Job 并 apply（hook 注解对 kubectl 无效，会直接创建 Job）
helm template ai-knowledge helm/ai-knowledge -f k8s/values-prod.yaml \
  --show-only templates/migrate-job.yaml | kubectl -n ai-knowledge apply -f -

# 方式二：已有 CronJob 时
kubectl -n ai-knowledge create job --from=cronjob/<name> migrate-manual
```

纯 YAML 的取舍：没有 `helm rollback`/values 合并，Secret 与镜像 tag 需要自行维护；
`schema` 校验、HPA/PDB 行为与 Helm 方式一致。

### 6. 与 Podman 章节的关系

- 本地：Podman/compose（`docker-compose.yml`），自带 nginx 网关、MinIO、PostgreSQL。
- 线上：K8s + Helm，网关由 Ingress Controller 承担，数据库/对象存储建议托管。
- 两者共享同一组镜像与环境变量契约；本地验证通过的 API/SSE 行为可直接复用到线上。

### 7. 已知限制

- 本仓库没有真实集群，chart 仅通过 `helm lint/template` 与 Kubernetes JSON Schema 校验，
  未在集群中 `kubectl apply`。
- NetworkPolicy 在部分 CNI 下可能拦截 kubelet 探针；如遇探针失败，放行节点网段或调整策略。
- parser 使用 emptyDir 临时目录，Pod 重建后临时文件丢失（文档已完成入库）。
- server 多副本 + RWO PVC 无法跨节点挂载；需要共享本地盘时请使用 RWX StorageClass。
- `checksum/secret` 只能感知 chart 管理的 Secret；使用 `existingSecret` 时，Secret 内容变化
  不会自动触发滚动，需要手动 `kubectl rollout restart`。
- `secret.create=true` 时 Secret 属于 release 资源，而 pre-install 迁移 Job 早于 Secret 创建，
  首次安装会失败；生产请使用 `existingSecret`，测试时可先以 `migrations.enabled=false` 安装。
- NetworkPolicy 默认只放行 443/5432/9000 出站；使用 HTTP 模型服务或自定义端口时，
  用 `networkPolicy.extraEgress` 追加规则。
- `k8s/manifests` 由 Helm 渲染生成，不同 Helm 版本可能存在注释/顺序差异；以仓库快照为准，
  修改 chart 后重新执行 `make k8s-render`。
- 内置 postgres/minio 保留官方镜像默认用户（无法强制 UID 10001），仅建议测试环境使用。
- 开启 `PARSER_ENABLE_DOCLING=true` 时，Docling/模型缓存可能需要可写的 HOME 缓存目录；
  当前只挂载了 `/tmp` 与 `PARSER_TEMP_DIR`，如遇权限错误请追加 emptyDir 到 `~/.cache`。

## 配置自检（无需 Docker）

```bash
python3 -m pip install pyyaml
python3 scripts/validate-config.py   # YAML 解析、变量一致性、路由与健康检查
bash -n scripts/*.sh                # 脚本语法
shellcheck -x scripts/*.sh          # 可选，CI 会执行
helm lint helm/ai-knowledge && helm template ai-knowledge helm/ai-knowledge
```

CI（`.github/workflows/ci.yml`）会在每次 push/PR 执行上述检查。