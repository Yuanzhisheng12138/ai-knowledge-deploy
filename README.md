# ai-knowledge 部署仓库

本仓库负责 **AI 知识库平台** 的部署与基础设施：把 `ai-knowledge-web`、`ai-knowledge-server`、`ai-knowledge-parser` 三个应用镜像，与 PostgreSQL（pgvector）、MinIO、Nginx 组合成可运行的单机环境，并提供 Helm Chart 以支持后续迁移到 Kubernetes。

> 本仓库**不包含业务代码**，也不构建应用镜像。镜像由各自的代码仓库构建并推送，这里只引用固定版本。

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
    Server -->|"LLM / Embedding / Rerank"| Model[外部模型服务]
    Worker[worker<br/>异步任务] -->|"领取 document_tasks"| Postgres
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
- 当前架构**未引入 Redis**，如后续需要缓存，可在 compose 中启用 `redis` profile（已注释示例）。

## 目录结构

```text
ai-knowledge-deploy/
├── docker-compose.yml          # 单机编排：web/server/worker/parser/postgres/minio/nginx
├── .env.example                # 环境变量模板（复制为 .env 后修改）
├── nginx/
│   ├── nginx.conf              # 全局配置：gzip、上传上限、日志
│   └── conf.d/default.conf     # 路由：/、/api/、/parse、SSE 配置
├── postgres/init/
│   └── 01-extensions.sql       # 首次初始化时创建 vector / pg_trgm 扩展
├── helm/ai-knowledge/          # Kubernetes Chart（web/server/parser + 可选依赖）
├── scripts/
│   ├── dev-up.sh               # 启动并等待健康检查
│   ├── dev-down.sh             # 停止（可选删除卷/镜像）
│   ├── db-migrate.sh           # 执行 server 的数据库迁移
│   ├── backup-db.sh            # pg_dump 备份并按份数保留
│   ├── check-env.sh            # 校验 .env 是否齐全、是否仍为占位符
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

compose 不会自动创建桶，首次部署需执行一次：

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

`LLM_*`、`EMBEDDING_*`、`RERANK_*` 在 `.env` 中配置后重启 server：

```bash
docker compose restart server
```

> `EMBEDDING_DIM` 必须与 embedding 模型输出维度、数据库向量列/索引一致，默认 1536。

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
| `S3_BUCKET` | `ai-knowledge` | 桶名，需提前创建 |
| `S3_ACCESS_KEY` / `S3_SECRET_KEY` | 占位符 | 应用访问密钥 |
| `PARSER_BASE_URL` | `http://parser:8090` | server 调用 parser 的内网地址 |
| `JWT_SECRET` | 占位符 | 登录令牌签名密钥，**必须替换** |
| `LLM_BASE_URL` / `LLM_API_KEY` / `LLM_MODEL` | 空 | OpenAI 兼容的大模型接口 |
| `EMBEDDING_BASE_URL` / `EMBEDDING_API_KEY` / `EMBEDDING_MODEL` | 空 | 向量化服务 |
| `EMBEDDING_DIM` | `1536` | 向量维度 |
| `RERANK_BASE_URL` / `RERANK_API_KEY` / `RERANK_MODEL` | 空 | 重排服务（可选） |
| `PARSER_PORT` | `8090` | parser 容器端口，需与 `PARSER_BASE_URL`、健康检查一致 |
| `PARSER_MAX_FILE_SIZE_MB` | `100` | parser 单文件上限，需与 Nginx 的 `client_max_body_size` 一致 |
| `PARSER_ENABLE_DOCLING` | `false` | 是否启用 Docling 高级解析 |
| `PARSER_TEMP_DIR` | `/data/documents` | parser 临时目录（compose/Helm 均挂载 docdata 到此路径） |
| `PARSER_LOG_LEVEL` | `info` | parser 日志级别 |
| `BACKUP_DIR` / `BACKUP_KEEP` | `./data/backups` / `7` | 备份目录与保留份数 |

> parser 的 pydantic settings 使用 `env_prefix=PARSER_`，只识别上表中的 `PARSER_*` 变量；写成 `PORT` / `MAX_UPLOAD_MB` / `ENABLE_DOCLING` 会被静默忽略。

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

按「首次部署 → 创建对象存储桶」执行一次，或登录 MinIO Console 手动创建 `S3_BUCKET` 指定的桶。

### 端口被占用

修改 `.env` 的 `GATEWAY_PORT` / `POSTGRES_PORT` / `MINIO_API_PORT` / `MINIO_CONSOLE_PORT` 后重启。

## Kubernetes / Helm

`helm/ai-knowledge` 是等价的 K8s 部署骨架：

- 默认部署 web / server / parser 三个 Deployment + Service；
- `postgresql.enabled=false`、`minio.enabled=false` 时使用外部托管服务（生产推荐），通过 Secret 提供 `DATABASE_URL` 与 S3 凭据；
- 置为 `true` 时部署单副本 StatefulSet / Deployment，仅适合测试或小规模场景；此时需保证 Secret 中的 `S3_ACCESS_KEY` / `S3_SECRET_KEY` 与内置 MinIO 的 root 账号一致，并手动创建桶；
- Ingress 默认关闭，开启后 `/api` 转发 server、`/` 转发 web，parser 不暴露；
- Secret 默认不创建，避免占位符密码进入集群。

```bash
helm lint helm/ai-knowledge
helm template ai-knowledge helm/ai-knowledge > /tmp/rendered.yaml

helm upgrade --install ai-knowledge helm/ai-knowledge \
  --namespace ai-knowledge --create-namespace \
  --set image.tag=2024.11.30-1 \
  --set secret.existingSecret=ai-knowledge-secret \
  --set ingress.enabled=true \
  --set ingress.host=kb.example.com
```

迁移到 K8s 时注意：

- 数据库迁移建议做成独立的 Job/InitContainer，而不是放在 server 启动流程里；
- 镜像拉取私库需配置 `imagePullSecrets`（可自行扩展 chart）；
- PostgreSQL/MinIO 生产环境请使用云托管服务，并启用备份、监控与 TLS；
- 多副本 server 需保证会话/JWT 无状态（当前使用 `JWT_SECRET` 校验，天然无状态）。

## 配置自检（无需 Docker）

```bash
python3 -m pip install pyyaml
python3 scripts/validate-config.py   # YAML 解析、变量一致性、路由与健康检查
bash -n scripts/*.sh                # 脚本语法
shellcheck -x scripts/*.sh          # 可选，CI 会执行
helm lint helm/ai-knowledge && helm template ai-knowledge helm/ai-knowledge
```

CI（`.github/workflows/ci.yml`）会在每次 push/PR 执行上述检查。