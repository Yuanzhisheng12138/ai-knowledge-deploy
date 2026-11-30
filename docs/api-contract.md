# 接口与路由约定

本文档描述**部署层**的约定：端口、路由、健康检查与内网调用关系，并给出对外
API 的概览。业务接口的权威定义（请求体、响应结构、错误码细节）在
`ai-knowledge-server/docs/api-contract.md`；前端与 parser 的契约见各自仓库的
`docs/api-contract.md`。

相关文档：[architecture.md](architecture.md) · [deployment.md](deployment.md) ·
[models.md](models.md)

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

约定：

- parser 不通过网关暴露，也不应由浏览器直接访问。
- server 探针使用 `/health`，parser 探针使用 `/api/v1/health`；两者路径不同，不可互换。
- worker 与 server 共用同一镜像和环境变量（`DATABASE_URL`、`S3_*`、`PARSER_BASE_URL`、`EMBEDDING_*`），入口为 `/usr/local/bin/worker`；缺少 worker 时文档会停留在 `pending`。
- parser 的 pydantic settings 使用 `env_prefix=PARSER_`，只识别 `PARSER_PORT`、`PARSER_MAX_FILE_SIZE_MB`、`PARSER_ENABLE_DOCLING`、`PARSER_TEMP_DIR`、`PARSER_LOG_LEVEL`，无前缀变量会被静默忽略。
- `S3_ENDPOINT` 支持 `http://minio:9000` 与 `minio:9000` 两种写法（server 会从 scheme 推断是否使用 TLS）。
- server 与 parser 的端口在 compose、Helm values、健康检查和本文档中必须同时修改，保持四处一致。
- `EMBEDDING_DIM` 必须与 embedding 模型输出维度、`document_chunks.embedding` 列一致
  （当前默认 `1024`，对应 BGE-M3；迁移 `0002` 已把列改为 `vector(1024)`）。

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

---

## 7. 业务接口概览（v1）

前缀 `/api/v1`，除注册/登录外均需 `Authorization: Bearer <token>`。
完整字段定义以 `ai-knowledge-server/docs/api-contract.md` 为准。

### 7.1 认证

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| POST | `/auth/register` | 注册（username 3–64，password ≥ 6） |
| POST | `/auth/login` | 登录，返回 `token` 与 `user` |
| GET | `/auth/me` | 当前用户 |

### 7.2 知识库

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET / POST | `/knowledge-bases` | 列表 / 创建 |
| GET / PUT / DELETE | `/knowledge-bases/:id` | 详情 / 更新 / 删除 |
| POST | `/knowledge-bases/:id/documents` | 上传文档（multipart 字段 `file`） |
| GET | `/knowledge-bases/:id/documents` | 文档列表 |
| POST | `/knowledge-bases/:id/search` | 检索 `{query, top_k}` |

### 7.3 文档

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/documents/:id` | 详情，含 `status` 与 `error_message` |
| DELETE | `/documents/:id` | 删除 |

状态流转：`pending → parsing → chunking → embedding → ready`，失败为 `failed`。
任务最多重试 3 次，最终失败时 `error_message` 会保留可读原因
（例如 embedding 服务不可达时包含 `xinference` 与 DNS 错误）。

### 7.4 对话（SSE）

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| POST | `/chat/sessions` | 创建会话 `{knowledge_base_id, title}` |
| GET | `/chat/sessions` | 会话列表 |
| GET | `/chat/sessions/:id/messages` | 历史消息 |
| POST | `/chat/sessions/:id/messages` | 提问，返回 `text/event-stream` |

事件序列：

```text
event: citations
data: {"citations":[...]}

event: delta
data: {"content":"字"}

event: done
data: {"message_id":"..."}
```

失败时为 `event: error`，`data.message` 为可读原因。未配置 LLM 时走本地
echo 降级，仅用于验证流式链路。

### 7.5 错误结构

```json
{"error": {"code": "not_found", "message": "route not found"}}
```

| HTTP | 场景 |
| --- | --- |
| 400 | 请求体不合法 |
| 401 | 缺少或无效 token |
| 404 | 路由/资源不存在（含网关 `/parse`） |
| 409 | 用户名已存在 |
| 413 | 上传超过限制 |
| 500 | 服务内部错误 |
| 502 / 504 | 网关转发失败 / 超时 |

## 8. 内部调用契约

| 调用方 | 被调方 | 地址 | 协议 |
| --- | --- | --- | --- |
| server / worker | parser | `PARSER_BASE_URL` + `/api/v1/parse` | multipart，字段 `file` |
| server / worker | embedding | `EMBEDDING_BASE_URL` + `/embeddings` | OpenAI 兼容 |
| server | rerank | `RERANK_BASE_URL` + `/rerank` | `{model, query, documents, top_n}` |
| server | LLM | `LLM_BASE_URL` + `/chat/completions` 或 `/responses` | 由 `LLM_API_STYLE` 决定 |

- `EMBEDDING_BASE_URL` / `RERANK_BASE_URL` 必须包含版本前缀（例如
  `http://xinference:9997/v1`），服务端只追加具体路径。
- 内部调用必须绕过容器代理：所有服务都注入 `NO_PROXY`（含内部服务名）。
