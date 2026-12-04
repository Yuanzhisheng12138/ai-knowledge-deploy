# 部署指南

三种使用场景：

| 场景 | 方式 | 入口 |
| --- | --- | --- |
| 本机开发 / 演示 | Podman（或 Docker）Compose | [本地开发](#1-本地开发podman) |
| 生产 / 测试集群 | Helm Chart（推荐）或纯 YAML 快照 | [Kubernetes](#2-kubernetesk8s) |
| 无 Helm 的 GitOps | `k8s/manifests/ai-knowledge.yaml` | [纯 YAML](#3-纯-yaml-不使用-helm) |

镜像由三个应用仓库构建，本仓库只引用 `${IMAGE_TAG}`；本地联调可用
`docker-compose.yml` 内置的 build 段从同级仓库构建。

## 1. 本地开发（Podman）

### 1.1 前置

- Podman 5.x（macOS 需 `podman machine`），或 Docker 24+ 与 Compose v2。
- `python3 -m pip install --user podman-compose`（Podman 场景）。
- 三个应用仓库与本仓库同级：`ai-knowledge-web` / `ai-knowledge-server` /
  `ai-knowledge-parser` / `ai-knowledge-deploy`。

### 1.2 基础镜像与构建

```bash
for img in library/golang:1.23-alpine library/alpine:3.20 library/node:20-alpine \
           library/nginx:1.27-alpine library/python:3.12-slim; do
  podman pull "docker.m.daocloud.io/$img" && podman tag "docker.m.daocloud.io/$img" "docker.io/$img"
done
podman pull docker.m.daocloud.io/pgvector/pgvector:pg16
podman tag docker.m.daocloud.io/pgvector/pgvector:pg16 docker.io/pgvector/pgvector:pg16

# MinIO 官方镜像在受限网络不可达时使用回退镜像（见 scripts/podman/）
podman pull docker.m.daocloud.io/bitnamilegacy/minio:latest
podman build -f scripts/podman/minio-fallback.Dockerfile -t minio/minio:latest scripts/podman

python3 -m podman_compose build        # 构建 web/server/parser
```

> 本机实测：应用镜像构建可复用层缓存；server Dockerfile 默认
> `GOPROXY=https://goproxy.cn,direct`，受限网络下 `go mod download` 可完成。

### 1.3 配置与启动

```bash
cp .env.example .env      # 修改 JWT_SECRET / POSTGRES_PASSWORD / MINIO_ROOT_PASSWORD
scripts/check-env.sh
python3 -m podman_compose up -d
podman ps --format '{{.Names}}\t{{.Status}}'   # 期望 7 个 healthy
```

七个服务：`postgres`、`minio`、`parser`、`server`、`worker`、`web`、`nginx`。
`xinference` 属于 profile `models`，默认不启动。

### 1.4 初始化

```bash
scripts/db-migrate.sh          # 执行 0001 + 0002，并自检向量维度
```

- 迁移记录在 `schema_migrations`（`0001_init`、`0002_embedding_dim_1024`）。
- `document_chunks.embedding` 应为 `vector(1024)`，并存在
  `idx_chunks_embedding_hnsw`。
- 桶：server 默认 `S3_AUTO_CREATE_BUCKET=true` 会幂等创建；也提供
  `scripts/podman` 与 README 中的 `mc mb` / boto3 手动方式。

### 1.5 本地模型（可选）

```bash
scripts/model-up.sh            # 启动 Xinference 并加载 bge-m3 / bge-reranker-v2-m3
scripts/model-status.sh        # 查看已加载模型与实测维度
```

首次会下载约 4.5GB 权重（缓存卷 `xinference-cache`）。未启动模型时 server
仍可启动，上传文档会进入 `failed` 并给出明确错误。

> 实测（arm64 VM + qemu 转译）：amd64 镜像可用，但单条 embedding 约 30–40 秒，
> 交互式检索建议改用宿主机原生 Xinference，详见 [models.md](models.md) 5.3。

## 2. Kubernetes（K8s）

### 2.1 前置

- Kubernetes ≥ 1.24（`autoscaling/v2`、`policy/v1`）。
- Ingress Controller（默认假设 ingress-nginx）。
- StorageClass（server 本地盘或内置 postgres/minio 需要）。
- metrics-server（启用 HPA 时）。
- 私有仓库 pull secret。

### 2.2 Secret 外置

```bash
kubectl create namespace ai-knowledge
kubectl -n ai-knowledge create secret generic ai-knowledge-secret \
  --from-literal=DATABASE_URL='postgres://USER:PASS@HOST:5432/ai_knowledge?sslmode=require' \
  --from-literal=JWT_SECRET="$(openssl rand -hex 32)" \
  --from-literal=S3_ACCESS_KEY='...' \
  --from-literal=S3_SECRET_KEY='...' \
  --from-literal=LLM_API_KEY='...' \
  --from-literal=EMBEDDING_API_KEY='' \
  --from-literal=RERANK_API_KEY=''
```

生产建议配合 external-secrets / sealed-secrets；不要把密钥写进 `values.yaml`。

### 2.3 安装

```bash
helm upgrade --install ai-knowledge helm/ai-knowledge \
  --namespace ai-knowledge -f k8s/values-prod.yaml

kubectl -n ai-knowledge get pods,svc,ingress
kubectl -n ai-knowledge logs job/ai-knowledge-migrate   # 迁移 hook
```

chart 关键能力：

- 迁移 Job（`pre-install/pre-upgrade`，weight -5）；维度 Job（weight -4）。
- 共享 ServiceAccount（默认不挂载 token）、全局 imagePullSecrets。
- 非 root（UID 10001）、只读根文件系统、drop ALL、RuntimeDefault seccomp。
- startup / readiness / liveness 分层探针；worker 无 liveness。
- 滚动更新 `maxUnavailable: 0`、宽限期可调、checksum 触发滚动。
- 可选 PDB、HPA（autoscaling/v2）、topologySpread、反亲和、NetworkPolicy。
- 可选内置 PostgreSQL / MinIO（MinIO 带 bucket-init Job）。

### 2.4 回滚与迁移

- `helm rollback` 不会回滚 SQL；回滚应用版本前确认数据库结构兼容。
- 迁移只向前执行；`pre-upgrade` 使用升级前的 Secret。
- `secret.create=true` 时 Secret 属于 release 资源，pre-install Job 早于创建，
  首次安装会失败；生产请用 `existingSecret`。

需要 Grafana 按需取证时，见 [Grafana MCP 编排与配置](grafana-mcp.md)。

## 3. 纯 YAML（不使用 Helm）

```bash
make k8s-render        # helm template -> k8s/manifests/ai-knowledge.yaml
kubectl apply -f k8s/manifests/ai-knowledge.yaml
```

快照顶部带 `GENERATED ... DO NOT EDIT`，改 chart 后必须重新生成。
`kubectl apply` 不执行 Helm hook，迁移需要手动执行：

```bash
helm template ai-knowledge helm/ai-knowledge -f k8s/values-prod.yaml \
  --show-only templates/migrate-job.yaml | kubectl -n ai-knowledge apply -f -
```

## 4. 代理环境

容器可能被 Podman Desktop / Clash 注入 `HTTP_PROXY`、`HTTPS_PROXY`、`NO_PROXY`
（常见写法 `127.0.0.0/8`）。这会导致：

1. 健康检查被代理拦截（Python urllib 不识别 CIDR）→ 容器永远 unhealthy；
2. 内部服务名（xinference、parser、minio）不在 NO_PROXY → 本地调用失败。

处理方式：

- compose 为每个服务声明 `NO_PROXY` / `no_proxy`，包含回环、内部服务名与
  `ai-knowledge_<service>_1` 容器名；`EXTRA_NO_PROXY` 可追加企业域名。
- **不**在 compose 中声明 `HTTP_PROXY` 空值，否则会覆盖 Podman machine 注入的
  代理，导致外部 LLM 网关无法访问；外部代理继承自运行环境。
- 探针绕开代理：parser/xinference 用 TCP，minio 用 `curl --noproxy '*'`，
  wget 探针先清空代理变量（BusyBox wget 不支持 `--no-proxy`）。
- Helm 通过 `global.proxy.extraNoProxy` 追加域名，ConfigMap 与各工作负载渲染
  `NO_PROXY`（含 `.svc.cluster.local`）。

验证：

```bash
podman exec ai-knowledge_server_1 sh -c 'echo "$NO_PROXY"'
podman exec ai-knowledge_server_1 sh -c 'http_proxy= HTTP_PROXY= wget -qO- -T 3 http://xinference:9997/v1/models'
```

## 5. 密钥放在仓库外

按推荐顺序：

1. **shell 导出单项**（零文件）：`export LLM_API_KEY='...'`，未导出项仍来自 `.env`。
2. **仓库外完整 env 文件**：`cp .env ~/.config/ai-knowledge/secrets.env`，
   用 `scripts/dev-up.sh --env-file ...` 或
   `python3 -m podman_compose --env-file ... up -d`。
   注意 `--env-file` 是**替代**而非叠加；`dev-up.sh` 会检查四个关键变量。
3. **直接写 `.env`**：已被 `.gitignore` 忽略，可用
   `git check-ignore -v .env` 与 `git ls-files | grep '^.env$'` 验证。

## 6. 备份与恢复

- 数据库：`scripts/backup-db.sh --dir /backup --keep 14`（pg_dump + gzip）。
  Podman 下等价命令见 README。
- 对象存储：`backup-db.sh` 不覆盖；用云版本控制/跨区域复制，或 `mc mirror`。
- K8s：托管数据库用云快照/PITR；PVC 用 VolumeSnapshot。

## 7. 常见故障速查

| 现象 | 排查 |
| --- | --- |
| 容器 unhealthy | 看 `podman logs`；确认探针路径、代理与端口 |
| 文档一直 `pending` | worker 未运行或数据库任务未被领取 |
| 文档 `failed` 且提到 embedding | Xinference 未启动/模型未加载/维度不一致 |
| `expected 1536 dimensions, not 1024` | 数据库列与 `EMBEDDING_DIM` 不一致，见 [models.md](models.md) |
| 上传 413 | Nginx/Ingress 与 `PARSER_MAX_FILE_SIZE_MB` 不一致 |
| SSE 不流式 | 网关或中间层缓冲未关闭 |
| 外部 LLM 解析超时 | 容器缺少代理（compose 覆盖了注入值） |
| `type "vector" does not exist` | 使用了非 pgvector 镜像，或旧数据卷未初始化扩展 |
| 镜像拉取被拒绝 / 超时 | 用镜像站前缀拉取后打回原名；MinIO 用回退镜像 |

### 7.1 Podman 已知问题

| 现象 | 原因 / 处理 |
| --- | --- |
| `podman compose` 报找不到 provider | 未装 docker-compose；直接用 `python3 -m podman_compose` |
| 构建时 `FROM ... docker.io` 超时 | 未给镜像站镜像打 `docker.io/...` 标签，按 1.2 补 tag |
| MinIO 起不来 | 官方镜像不可达；用 `scripts/podman/minio-fallback.Dockerfile` |
| 上传文档一直 `pending` | 缺 worker；确认 `worker` 容器健康 |
| nginx 报 `proxy_pass cannot have URI part ... in named location` | `@spa_fallback` 需 `rewrite ... break`，当前配置已修复 |
| 旧版 podman-compose 忽略 `depends_on` 条件 | 升级到 1.6+，或按 postgres/minio → parser → server/worker → web → nginx 顺序启动 |

## 8. 环境变量参考

完整清单与注释见 `.env.example`；K8s 侧见 `helm/ai-knowledge/values.yaml`。
核心变量：

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `IMAGE_TAG` | `latest` | 三个应用镜像的 tag，生产必须固定 |
| `GATEWAY_PORT` | `8080` | 宿主机对外端口，容器内固定 80 |
| `POSTGRES_USER` / `POSTGRES_PASSWORD` / `POSTGRES_DB` | `ai_knowledge` / 占位符 / `ai_knowledge` | 数据库初始化账号 |
| `DATABASE_URL` | `postgres://...@postgres:5432/ai_knowledge` | server 连接串，改密码需同步 |
| `MINIO_ROOT_USER` / `MINIO_ROOT_PASSWORD` | 占位符 | MinIO 管理员账号 |
| `S3_ENDPOINT` | `http://minio:9000` | 支持带/不带 scheme；无 scheme 由 server 推断 TLS |
| `S3_BUCKET` | `ai-knowledge` | 桶名 |
| `S3_AUTO_CREATE_BUCKET` | `true` | 启动时幂等确保桶存在（失败只告警） |
| `S3_ACCESS_KEY` / `S3_SECRET_KEY` | 占位符 | 应用访问密钥 |
| `PARSER_BASE_URL` | `http://parser:8090` | server 调用 parser |
| `JWT_SECRET` | 占位符 | **必须替换** |
| `LLM_BASE_URL` / `LLM_API_KEY` / `LLM_MODEL` | 空 | OpenAI 兼容 LLM |
| `LLM_API_STYLE` | `chat` | `chat` 或 `responses` |
| `EMBEDDING_BASE_URL` | `http://xinference:9997/v1` | 向量化端点（含 `/v1`） |
| `EMBEDDING_MODEL` | `bge-m3` | 与 `--model-uid` 一致 |
| `EMBEDDING_DIM` | `1024` | 必须与数据库 `vector(N)` 一致 |
| `EMBEDDING_BATCH_SIZE` | `8` | 单次向量化条数；慢速环境建议 1–2 |
| `EMBEDDING_TIMEOUT_SECONDS` | `30` | 慢速环境可临时调大，见 [models.md](models.md) |
| `RERANK_BASE_URL` / `RERANK_MODEL` | Xinference / `bge-reranker-v2-m3` | 重排服务 |
| `RERANK_REQUIRED` | `false` | true 时重排失败即报错；false 降级保留召回顺序 |
| `RETRIEVAL_*` | 30/30/60/5 | 向量/关键词 Top-K、融合常数、重排保留数 |
| `CHUNK_*` | 512/64 | 切分大小与重叠；`*_RUNES` 非空时按字符覆盖 |
| `XINFERENCE_IMAGE` | `docker.m.daocloud.io/xprobe/xinference:latest` | 本地模型镜像 |
| `XINFERENCE_MEMORY_LIMIT` | `4g` | 不得超过 VM 内存 |
| `HF_ENDPOINT` | `https://hf-mirror.com` | 权重下载源 |
| `PARSER_MAX_FILE_SIZE_MB` | `100` | 与 Nginx/Ingress 上传上限一致 |
| `PARSER_TEMP_DIR` / `PARSER_LOG_LEVEL` | `/data/documents` / `info` | parser 临时目录与日志级别 |
| `BACKUP_DIR` / `BACKUP_KEEP` | `./data/backups` / `7` | 备份目录与保留份数 |
| `EXTRA_NO_PROXY` | 空 | 追加企业域名到 `NO_PROXY` |

> parser 只识别 `PARSER_` 前缀变量；写成 `PORT` / `MAX_UPLOAD_MB` 会被静默忽略。
> server 的全部 `applyEnv` 变量（44 个）均已转发，`SERVER_PORT` 因端口固定不转发。

## 9. 固定镜像版本

```bash
# .env
IMAGE_TAG=2024.11.30-1
MINIO_IMAGE_TAG=RELEASE.2024-09-13T20-26-02Z
NGINX_IMAGE_TAG=1.27-alpine
```

CI 把同一 tag 推给三个应用镜像，部署侧只改一行；`latest` 仅用于本地联调。
私有仓库可在 `image:` 前加前缀，或先 `docker tag` 成同名本地镜像；
不要改写 `ai-knowledge-*` 基础命名，否则 Helm values 与文档不一致。

## 10. 日常运维与备份

```bash
scripts/dev-up.sh                # 启动并等待健康（Docker）
scripts/dev-down.sh              # 停止（保留卷）
scripts/dev-down.sh --volumes    # 停止并删除卷（危险）
scripts/backup-db.sh             # 备份到 ./data/backups
scripts/backup-db.sh --dir /backup --keep 14
```

Podman 等价备份：

```bash
podman exec -T ai-knowledge_postgres_1 \
  pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --clean --if-exists \
  | gzip -9 > "backup-$(date +%Y%m%d-%H%M%S).sql.gz"
```

### 10.1 手动运行 worker / 迁移

server 镜像的 `ENTRYPOINT` 是 `["api"]`，所以**不能**把 `worker` 当作镜像参数
（`docker run <image> worker` 不会生效，`worker` 只会被当成 api 的参数）。
必须覆盖 entrypoint：

```bash
# 单独运行 worker（连同一套网络与环境变量）
# 注意：--env-file .env 不会套用 compose 的 ${VAR:-默认值}，模型地址需显式传入
podman run --rm --network ai-knowledge --env-file .env \
  -e EMBEDDING_BASE_URL=http://xinference:9997/v1 \
  -e RERANK_BASE_URL=http://xinference:9997/v1 \
  --entrypoint worker ai-knowledge-server:latest

# 手动执行迁移（与 scripts/db-migrate.sh 等价）
podman run --rm --network ai-knowledge --env-file .env \
  --entrypoint migrate ai-knowledge-server:latest -dir /app/migrations
```

K8s 中同理：worker Deployment 使用 `command: ["/usr/local/bin/worker"]`，
迁移 Job 使用 `command: ["/usr/local/bin/migrate"]`。

> compose 的 `worker` 服务使用 `entrypoint: ["/usr/local/bin/worker"]`；
> 已用 `podman inspect ai-knowledge_worker_1 --format '{{.Config.Entrypoint}}'`
> 验证实际生效（输出 `/usr/local/bin/worker`）。

cron 示例：

```cron
0 3 * * * cd /opt/ai-knowledge-deploy && ./scripts/backup-db.sh >> ./data/backup.log 2>&1
```

`backup-db.sh` 不覆盖对象存储；生产用云版本控制/跨区域复制，或定期 `mc mirror`。

## 11. 配置自检（无需集群）

```bash
python3 -m pip install pyyaml
python3 scripts/validate-config.py    # 结构、变量一致性、探针、chart 断言
bash -n scripts/*.sh
shellcheck -x scripts/*.sh
helm lint helm/ai-knowledge --strict
helm template ai-knowledge helm/ai-knowledge >/dev/null
```

CI 会额外对四组 values 渲染并做 Kubernetes 1.29 strict schema 校验。
