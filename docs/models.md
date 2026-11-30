# 模型配置

第一版组合：**本地 BGE-M3 做 embedding、本地 BGE-Reranker-v2-M3 做 rerank、
远程 deepseek-flash 做对话生成**。三者都通过 OpenAI 兼容协议接入，替换模型
不需要改业务代码，只改环境变量。

## 1. 组合与用途

| 用途 | 模型 | 部署 | 关键配置 |
| --- | --- | --- | --- |
| 对话生成 | deepseek-flash | 远程网关 | `LLM_BASE_URL` / `LLM_API_KEY` / `LLM_MODEL` / `LLM_API_STYLE` |
| 向量化 | BAAI/bge-m3 | 本地 Xinference | `EMBEDDING_BASE_URL` / `EMBEDDING_MODEL` / `EMBEDDING_DIM=1024` |
| 重排 | BAAI/bge-reranker-v2-m3 | 本地 Xinference | `RERANK_BASE_URL` / `RERANK_MODEL` |

在线备选：embedding 可用 text-embedding-v4，rerank 可用 qwen3-rerank；
切换时只需改 `*_BASE_URL` 与模型名，但**维度变化必须重新向量化**。

## 2. LLM

- 协议由 `LLM_API_STYLE` 决定：`chat`（默认，`POST /chat/completions`）
  或 `responses`（`POST /responses`）。
- `LLM_BASE_URL` 需包含版本前缀（如 `https://host/v1`）。
- 未配置 `LLM_BASE_URL`/`LLM_API_KEY` 时 server 回退本地 echo，仅用于验证
  SSE 链路，不产生真实回答。
- 超时由 `LLM_TIMEOUT_SECONDS` 控制（默认 120s），与网关的 SSE 读超时配合。

## 3. Embedding（BGE-M3，1024 维）

- 端点形如 `http://xinference:9997/v1`，服务端调用 `/embeddings`。
- 模型 UID 必须与 `xinference launch --model-uid` 一致（默认 `bge-m3`）。
- 批大小由 server 内部控制（`embeddingBatchSize`），超时 `EMBEDDING_TIMEOUT_SECONDS`。
- 维度必须满足：`EMBEDDING_DIM` = 模型输出维度 = `document_chunks.embedding` 列维度。

## 4. Rerank（BGE-Reranker-v2-M3）

- 调用 `POST {RERANK_BASE_URL}/rerank`，请求体
  `{model, query, documents, top_n}`，响应 `results[].relevance_score`。
- Rerank 失败或未配置时只记录告警，保留原检索顺序，不影响问答可用性。

## 5. Xinference 部署

### 5.1 容器（compose）

- 服务在 profile `models` 中，默认 `up -d` 不启动。
- 镜像 `XINFERENCE_IMAGE`，默认 `docker.m.daocloud.io/xprobe/xinference:latest`。
- 端口 9997 仅内网；本机调试可映射到 `127.0.0.1`。
- `HF_ENDPOINT=https://hf-mirror.com`（huggingface.co 在部分网络不可达）。
- 缓存卷 `xinference-cache` 挂到 `XINFERENCE_HOME`（默认 `/root/.xinference`）。
- 内存上限 `XINFERENCE_MEMORY_LIMIT`，**不得超过 Podman machine 内存**。

启动与加载：

```bash
scripts/model-up.sh
# 等价手动：
podman exec <cid> xinference launch --model-name bge-m3 --model-type embedding --model-uid bge-m3
podman exec <cid> xinference launch --model-name bge-reranker-v2-m3 --model-type rerank --model-uid bge-reranker-v2-m3
```

### 5.2 Kubernetes

`xinference.enabled=true` 渲染 StatefulSet + Service + PVC（默认关闭，
建议独立部署在有 GPU/大内存的节点）。关闭时通过
`xinference.external.baseUrl` 指向外部实例。

### 5.3 架构与性能实测（重要）

官方 `xprobe/xinference` 镜像为 **linux/amd64**。在 Apple Silicon 的 arm64
Podman machine（4C/6G）上经 qemu 转译的实测结果：

| 项目 | 实测 |
| --- | --- |
| 容器启动 | 成功，健康检查通过（TCP 9997） |
| 模型加载 | `bge-m3` 从 modelscope 加载，`launch_builtin_model` 约 65 秒（不含权重下载） |
| 输出维度 | 1024（与配置一致） |
| 单条 embedding | **33 秒 / 43 秒**（两次，短文本） |
| 5 chunk 文档入库 | 约 3 分钟，最终 `ready` |
| rerank | 尚未加载，延迟未测 |

结论：**能用，但只适合低频演示或批量导入**。每次检索/问答前的 query embedding
也要 30–40 秒，交互式体验不可接受。因此：

- 本地演示：保留容器方案即可（compose profile `models`）。
- 交互式开发或评估：推荐**宿主机原生运行** Xinference（macOS 原生进程），
  容器通过 `host.containers.internal` 访问：

```bash
# 宿主机（示例）
xinference-local -H 0.0.0.0 --port 9997
# .env（容器内访问宿主机）
EMBEDDING_BASE_URL=http://host.containers.internal:9997/v1
RERANK_BASE_URL=http://host.containers.internal:9997/v1
```

注意把 `host.containers.internal` 加到 `EXTRA_NO_PROXY`（compose 的
`NO_PROXY` 只列内部服务名与回环地址，不含宿主机别名）。

内存方面：`XINFERENCE_MEMORY_LIMIT` 默认 4g，**不得超过 Podman machine 内存**；
低于模型需求会导致加载被 OOM kill。

## 6. 维度与迁移

维度是强约束，换模型时必须同步三步：配置 → 数据库列/索引 → 历史数据。

1. **配置**：`EMBEDDING_DIM` 改成模型实际维度。
2. **数据库**：迁移 `0002_embedding_dim_1024` 已把 `document_chunks.embedding`
   改为 `vector(1024)` 并重建 HNSW；其他维度可使用
   `scripts/sql/embedding-dim.sql`（仅空表安全）。
3. **历史数据**：不同模型/维度的向量不可复用。`0002` 会清空向量、把文档重置为
   `pending` 并重新入队，由 worker 重新解析与向量化。

`document_chunks` 记录 `embedding_model`、`embedding_version`、
`embedding_dimension`，用于判断向量来源。

`scripts/db-migrate.sh` 与 Helm 的 `embedding-dim` Job 都会自检：
维度一致则跳过；不一致且表为空则自动调整；表非空则失败并提示重新向量化。

## 7. 效果评估

- 准备固定测试集：问题 + 期望命中的文档/段落（含设备型号、故障码等专有名词）。
- 关注指标：Recall@K、MRR、引用命中率、答案正确率、首字延迟与总耗时。
- 对比维度：是否启用 rerank、chunk 大小/重叠、Top-K、混合检索权重。
- 评估脚本骨架在 server 的 `internal/eval`，可按需扩展为离线批跑。

## 8. 常见问题

| 现象 | 原因 | 处理 |
| --- | --- | --- |
| `expected 1536 dimensions, not 1024` | 列维度与配置不一致 | 执行迁移或 `scripts/sql/embedding-dim.sql` |
| embedding 报 `lookup xinference ... no such host` | Xinference 未启动 | `scripts/model-up.sh` |
| embedding 返回 404 / model not found | UID 不一致 | `xinference list`，对齐 `EMBEDDING_MODEL` |
| 权重下载超时 | HF 不可达 | 确认 `HF_ENDPOINT`；或 `XINFERENCE_MODEL_SRC=modelscope` |
| 容器被 OOM kill | 内存上限超过 VM | 降低 `XINFERENCE_MEMORY_LIMIT` 或扩 VM |
| 宿主机 curl 9997 无响应 | 默认只在内网 | 用 `podman exec` 或临时映射回环端口 |
| LLM 请求 DNS 超时 | 容器代理被空值覆盖 | 不要声明空 `HTTP_PROXY`，见 [deployment.md](deployment.md) |
