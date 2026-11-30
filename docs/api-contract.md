# 网关路由与服务约定

本文档只描述**部署层**的约定：端口、路由、健康检查与内网调用关系。具体业务接口（请求体、响应结构）由 `ai-knowledge-server` 仓库维护。

## 1. 对外路由（Nginx / Ingress）

| 路径 | 上游 | 上游端口 | 行为 |
| --- | --- | --- | --- |
| `/` | `web` | `80` | Vue 静态资源；未知路径回退 `index.html`（history 模式） |
| `/api/` | `server` | `8080` | 原样转发，保留路径前缀 |
| `/parse` | — | — | 网关返回 `404`；parser 不对外暴露 |
| `/healthz` | `nginx` 自身 | `80` | 网关存活探针，返回 `ok` |

补充约定：

- 网关对外端口由 `GATEWAY_PORT` 控制（默认 `8080`），容器内固定监听 `80`。
- 转发头：`Host`、`X-Real-IP`、`X-Forwarded-For`、`X-Forwarded-Proto`。
- 上传体积上限：`client_max_body_size 100m`，与 parser 的 `PARSER_MAX_FILE_SIZE_MB` 保持一致。
- Kubernetes 下由 Ingress Controller 实现相同路由，见下方 Ingress 表；parser 仅 ClusterIP。

### K8s Ingress 路由（Helm / 纯 YAML 一致）

| 路径 | Backend Service | 端口 | pathType | 说明 |
| --- | --- | --- | --- | --- |
| `/api` | `<fullname>-server` | `8080` | `Prefix` | 原样转发，SSE 依赖 Ingress 注解关闭缓冲 |
| `/` | `<fullname>-web` | `80` | `Prefix` | 静态资源 + SPA（由 web 镜像内 nginx 回退） |

- `<fullname>` 来自 chart 的 fullname helper：release 名已包含 chart 名时等于 release 名，否则为 `<release>-ai-knowledge`。
- 不存在 nginx 容器：网关由 Ingress Controller 承担；`/healthz` 是 compose 网关专用，K8s 下用各服务探针。
- parser、worker 不在 Ingress 中暴露；parser 只接受 server/worker Pod 的入站流量（启用 NetworkPolicy 时）。
- 上传上限由 Ingress 注解 `nginx.ingress.kubernetes.io/proxy-body-size` 与
  `PARSER_MAX_FILE_SIZE_MB` 共同决定。
- SSE 需要 `proxy-buffering: off`、`proxy-read-timeout: 3600`（chart 默认已配置）。

## 2. 服务端口与健康检查

| 服务 | 容器端口 | 健康检查 | 说明 |
| --- | --- | --- | --- |
| `web` | `80` | `GET /` | Vue 构建产物 + Nginx |
| `server` | `8080` | `GET /health` | Go 后端；健康检查在根路径，`/api/v1` 分组内没有 health 路由 |
| `worker` | — | 进程检查 `pgrep -f /usr/local/bin/worker` | 异步文档处理（`cmd/worker`），无 HTTP 端口 |
| `parser` | `8090` | `GET /api/v1/health` | Python FastAPI（router 前缀 `/api/v1`），供 server 内网调用 |
| `postgres` | `5432` | `pg_isready -U $POSTGRES_USER -d $POSTGRES_DB` | PostgreSQL 16 + pgvector |
| `minio` | `9000`（API）/ `9001`（Console） | `GET /minio/health/live` | S3 兼容对象存储 |
| `xinference` | `9997` | `GET /v1/models`（回退 `/status`） | 可选本地模型服务（profile `models`），仅内网 |
| `nginx` | `80` | `GET /healthz` | 统一入口 |

`postgres` 与 `minio` 在 compose 中只绑定 `127.0.0.1`，仅用于本机调试，不作为对外服务。

## 3. 内网地址

| 变量 | 默认值 | 使用方 | 说明 |
| --- | --- | --- | --- |
| `DATABASE_URL` | `postgres://ai_knowledge:***@postgres:5432/ai_knowledge?sslmode=disable` | server | 容器网络内服务名 `postgres` |
| `S3_ENDPOINT` | `http://minio:9000` | server | MinIO API |
| `PARSER_BASE_URL` | `http://parser:8090` | server | 仅 server → parser |
| `LLM_BASE_URL` | 空 | server | OpenAI 兼容接口 |
| `EMBEDDING_BASE_URL` | `http://xinference:9997/v1` | server/worker | Xinference OpenAI 兼容端点 |
| `RERANK_BASE_URL` | `http://xinference:9997/v1` | server | Xinference rerank 端点 |
| `RERANK_BASE_URL` | 空 | server | 重排接口（可选） |

约定：

- parser 不通过网关暴露，也不应由浏览器直接访问。
- server 探针使用 `/health`，parser 探针使用 `/api/v1/health`；两者路径不同，不可互换。
- worker 与 server 共用同一镜像和环境变量（`DATABASE_URL`、`S3_*`、`PARSER_BASE_URL`、`EMBEDDING_*`），入口为 `/usr/local/bin/worker`；缺少 worker 时文档会停留在 `pending`。
- parser 的 pydantic settings 使用 `env_prefix=PARSER_`，只识别 `PARSER_PORT`、`PARSER_MAX_FILE_SIZE_MB`、`PARSER_ENABLE_DOCLING`、`PARSER_TEMP_DIR`、`PARSER_LOG_LEVEL`，无前缀变量会被静默忽略。
- `S3_ENDPOINT` 支持 `http://minio:9000` 与 `minio:9000` 两种写法（server 会从 scheme 推断是否使用 TLS）。
- server 与 parser 的端口在 compose、Helm values、健康检查和本文档中必须同时修改，保持四处一致。
- `EMBEDDING_DIM` 必须与 embedding 模型输出维度一致（默认 `1536`）。

## 4. SSE（流式响应）约定

流式接口位于 `/api/` 下（具体路径由 server 定义），网关侧要求：

| 配置 | 值 | 原因 |
| --- | --- | --- |
| `proxy_buffering` | `off` | 事件需立即下发，不能被攒批 |
| `proxy_cache` | `off` | 不缓存事件流 |
| `proxy_read_timeout` | `3600s` | 长回答不被 60s 默认值中断 |
| `X-Accel-Buffering` | `no` | 兼容上游中间层 |
| `Cache-Control` | `no-cache` | 浏览器/代理不缓存 |
| `Connection` | `""` | 清理逐跳头，保持 upstream keepalive |
| gzip | 不压缩 `text/event-stream` | 压缩会破坏流式与分块 |

服务端应返回 `Content-Type: text/event-stream`，并按事件及时 flush；建议每 15–30 秒发送注释心跳（`: ping`）以探测断线。

## 5. 状态码与错误约定（网关层）

| 场景 | 状态码 | 来源 |
| --- | --- | --- |
| `/parse` 直接访问 | `404` | Nginx `return 404` |
| 上游不可用 | `502` | Nginx |
| 上游超时 | `504` | Nginx |
| 请求体超限 | `413` | Nginx `client_max_body_size` |
| 业务错误 | 由 server 返回 | `/api/*` 原样透传 |

## 6. 版本与变更

- 路由前缀 `/api/` 不在网关做重写，server 需要自行处理版本前缀（现有约定为 `/api/v1/...`）。
- 新增对外路由时必须同步更新：`nginx/conf.d/default.conf`、`helm/ai-knowledge/templates/ingress.yaml`、`README.md` 与本文档。
- 健康检查路径变更属于破坏性变更，需要同时修改 compose、Helm 与探针配置。
