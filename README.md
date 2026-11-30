# ai-knowledge 部署仓库

本仓库负责 **AI 知识库平台** 的部署与基础设施：把 `ai-knowledge-web`、
`ai-knowledge-server`、`ai-knowledge-parser` 三个应用镜像，与 PostgreSQL（pgvector）、
MinIO、Nginx、可选 Xinference 组合成可运行环境，并提供 Helm Chart 用于 Kubernetes。

> 本仓库**不包含业务代码**，也不构建应用镜像；镜像由各自仓库构建，这里按
> `${IMAGE_TAG}` 引用。本地开发用 Compose，线上用 Helm。

## 文档

| 文档 | 内容 |
| --- | --- |
| [docs/README.md](docs/README.md) | 文档中心与阅读顺序 |
| [docs/architecture.md](docs/architecture.md) | 拓扑、入库/问答链路、数据模型 |
| [docs/tech-stack.md](docs/tech-stack.md) | 技术栈与选型理由 |
| [docs/api-contract.md](docs/api-contract.md) | 网关路由、端口、业务接口概览 |
| [docs/deployment.md](docs/deployment.md) | 部署细节：环境变量、代理、K8s、密钥、备份、排错 |
| [docs/models.md](docs/models.md) | LLM/Embedding/Rerank、Xinference、维度迁移、FAQ |
| [docs/progress.md](docs/progress.md) | 当前完成度与已实测能力 |
| [docs/decisions.md](docs/decisions.md) | 架构决策记录（ADR） |

本 README 只保留**从零跑起来所需的命令**；细节与原理见上表。

## 拓扑

```mermaid
flowchart LR
    U[浏览器] -->|:8080| N[Nginx 网关]
    N -->|"/"| W[web :80]
    N -->|"/api/"| S[server :8080]
    S --> P[parser :8090]
    S --> DB[(PostgreSQL + pgvector)]
    S --> M[(MinIO)]
    S --> X[Xinference :9997]
    S -->|HTTPS| L[远程 LLM]
    WK[worker] --> DB
    WK --> P
    WK --> M
    WK --> X
```

- 只有网关对外；parser、Xinference、数据库、对象存储都在内网。
- `/api/` 转发 server，`/` 提供 web 静态资源并做 SPA 回退，`/parse` 返回 404。
- server 与 worker 共用镜像；worker 消费 `document_tasks`，缺失时文档会一直 `pending`。

## 目录结构

```text
ai-knowledge-deploy/
├── docker-compose.yml          # 7 个服务 + 可选 xinference（profile models）
├── .env.example                # 环境变量模板（复制为 .env）
├── nginx/                      # 网关配置（SPA、/api、SSE、上传上限）
├── postgres/init/              # 首次初始化：vector / pg_trgm 扩展
├── helm/ai-knowledge/          # Helm Chart（迁移 hook、探针、PDB/HPA/NP 等）
├── k8s/                        # values-prod.yaml + make k8s-render 快照
├── scripts/                    # 启停、迁移、备份、模型、校验脚本
├── docs/                       # 平台文档中心
└── Makefile
```

## 快速开始（Podman / macOS）

前置：Podman 5.x（macOS 已 `podman machine start`）、`podman-compose`、三个应用仓库
与本仓库同级。

### 1. 基础镜像与构建

```bash
python3 -m pip install --user podman-compose

for img in library/golang:1.23-alpine library/alpine:3.20 library/node:20-alpine \
           library/nginx:1.27-alpine library/python:3.12-slim; do
  podman pull "docker.m.daocloud.io/$img" && podman tag "docker.m.daocloud.io/$img" "docker.io/$img"
done
podman pull docker.m.daocloud.io/pgvector/pgvector:pg16
podman tag docker.m.daocloud.io/pgvector/pgvector:pg16 docker.io/pgvector/pgvector:pg16

# 受限网络下拉不到官方 MinIO 时（详见 docs/deployment.md）
podman pull docker.m.daocloud.io/bitnamilegacy/minio:latest
podman build -f scripts/podman/minio-fallback.Dockerfile -t minio/minio:latest scripts/podman

python3 -m podman_compose build
```

### 2. 配置

```bash
cp .env.example .env
# 至少替换 JWT_SECRET / POSTGRES_PASSWORD / MINIO_ROOT_PASSWORD；LLM 填真实网关
openssl rand -hex 32
scripts/check-env.sh
```

密钥不要写进仓库：可用 shell `export` 单项覆盖，或把完整 `.env` 复制到仓库外后用
`--env-file`（注意是**替代**而非叠加）。详见
[docs/deployment.md](docs/deployment.md)。

### 3. 启动

```bash
python3 -m podman_compose up -d
podman ps --format '{{.Names}}\t{{.Status}}'    # 期望 7 个 healthy
```

### 4. 初始化数据库

```bash
scripts/db-migrate.sh
```

会执行 `0001` 与 `0002`，并自检 `document_chunks.embedding` 是否为 `vector(1024)`。

### 5. 本地模型（可选）

```bash
scripts/model-up.sh        # 启动 Xinference 并加载 bge-m3（首次约 4.5GB 权重）
scripts/model-status.sh    # 查看模型与实测维度
```

未启动模型时 server 仍可运行，上传文档会 `failed` 并给出明确错误。
慢速（qemu）环境需要调大 `EMBEDDING_TIMEOUT_SECONDS` 并减小 `EMBEDDING_BATCH_SIZE`，
见 [docs/models.md](docs/models.md)。

### 6. 访问

- 前端：`http://localhost:8080`
- 网关健康：`http://localhost:8080/healthz`
- MinIO Console：`http://localhost:9001`（仅本机）
- 数据库：`127.0.0.1:5432`（仅本机）

## 常用命令

```bash
python3 -m podman_compose up -d            # 启动
python3 -m podman_compose down             # 停止（保留卷）
python3 -m podman_compose --profile models up -d xinference

scripts/db-migrate.sh                      # 迁移 + 维度自检
scripts/backup-db.sh --dir ./backups --keep 14
scripts/model-up.sh / scripts/model-status.sh
# 手动跑 worker（ENTRYPOINT 是 api，必须覆盖 entrypoint）
podman run --rm --network ai-knowledge --env-file .env \
  -e EMBEDDING_BASE_URL=http://xinference:9997/v1 \
  --entrypoint worker ai-knowledge-server:latest
python3 scripts/validate-config.py         # 配置自检（无需集群）
```

## 部署到 Kubernetes

```bash
kubectl create namespace ai-knowledge
kubectl -n ai-knowledge create secret generic ai-knowledge-secret \
  --from-literal=DATABASE_URL='postgres://USER:PASS@HOST:5432/ai_knowledge?sslmode=require' \
  --from-literal=JWT_SECRET="$(openssl rand -hex 32)" \
  --from-literal=S3_ACCESS_KEY='...' --from-literal=S3_SECRET_KEY='...' \
  --from-literal=LLM_API_KEY='...'

helm upgrade --install ai-knowledge helm/ai-knowledge \
  --namespace ai-knowledge -f k8s/values-prod.yaml

kubectl -n ai-knowledge get pods,svc,ingress
kubectl -n ai-knowledge logs job/ai-knowledge-migrate
```

不使用 Helm 时：

```bash
make k8s-render && kubectl apply -f k8s/manifests/ai-knowledge.yaml
```

迁移 hook、Secret 方案、回滚注意事项、自建 MinIO 与已知限制见
[docs/deployment.md](docs/deployment.md)。

## 常见问题

| 现象 | 处理 |
| --- | --- |
| 容器 unhealthy | 看 `podman logs`；确认探针路径与容器代理设置 |
| 文档一直 `pending` | worker 未运行或任务未被领取 |
| 文档 `failed` 且提到 embedding | Xinference 未启动/模型未加载/维度不一致 |
| 上传 413 | Nginx/Ingress 限制与 `PARSER_MAX_FILE_SIZE_MB` 不一致 |
| SSE 不流式 | 中间层缓冲未关闭 |
| 外部 LLM DNS 超时 | compose 不应声明空 `HTTP_PROXY`，否则覆盖注入代理 |

完整排错、代理与备份说明见 [docs/deployment.md](docs/deployment.md) 与
[docs/models.md](docs/models.md)。

## 配置自检

```bash
python3 -m pip install pyyaml
python3 scripts/validate-config.py
bash -n scripts/*.sh && shellcheck -x scripts/*.sh
helm lint helm/ai-knowledge --strict
helm template ai-knowledge helm/ai-knowledge >/dev/null
```

CI 对四组 values 渲染并做 Kubernetes 1.29 strict schema 校验。
