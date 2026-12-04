# Grafana 接入

## 匿名 Grafana

匿名取数从粘贴的链接读取实例地址。后端在建立连接时校验 DNS 解析结果并直接连接通过校验的公网 IP，阻止内网、回环和链路本地目标，禁止跟随重定向。

在知识库详情的 **Grafana 监控 → 管理 mini Dashboard → 新建 mini Dashboard** 粘贴完整看板链接，勾选最多 50 个面板，填写组名和关键词。对话中粘贴外层看板链接并描述问题。系统先按 Grafana 实例地址、看板 UID 和组织筛选 mini Dashboard，再根据问题从匹配的面板组中选择一组。相同 UID 的跨区域看板可各自保存基础链接。后端使用链接中的设备变量和时间范围，并校验模板固定的数据桶等变量。

匿名取数直接调用 Grafana HTTP API，适用于已开放匿名只读的看板和 InfluxDB 数据源。

Kubernetes 启用默认拒绝 NetworkPolicy 时，HTTP、非标准端口或 IPv6 需要按实际目标 IP 和端口配置 `networkPolicy.extraEgress`。

## 认证 Grafana MCP

认证场景可以继续使用固定 MCP 服务及原有看板授权。由部署端提供 MCP 服务地址和凭证，外部 MCP 部署在知识库侧设置 `mcpUpstreamAuthConfigured: true`（环境变量为 `GRAFANA_MCP_UPSTREAM_AUTH_CONFIGURED=true`）。Grafana 上游只授予所需只读权限。

## 本地 Podman / Compose

已有 `.env` 中附加了空配置。以下为认证 MCP 的配置格式。知识库 UUID 可以在详情页复制。MCP caller token 是独立的共享凭证，应设置随机值。

```dotenv
GRAFANA_MCP_URL=http://mcp-grafana:8000/mcp
GRAFANA_MCP_TOKEN=
GRAFANA_MCP_UPSTREAM_URL=https://grafana.example.internal
GRAFANA_MCP_UPSTREAM_TOKEN=
GRAFANA_ALLOWED_HOSTS=grafana.example.internal
# 仅用于尚未迁移到页面的旧授权配置
GRAFANA_MCP_SCOPES='[{"knowledge_base_id":"00000000-0000-0000-0000-000000000001","url":"https://grafana.example.internal/d/pcs/pcs?var-deviceId=dev3"}]'
# 固定面板可留空，等待在页面中添加；以下仅为示例
GRAFANA_MCP_TARGETS='[{"knowledge_base_id":"00000000-0000-0000-0000-000000000001","alias":"pcs-status","url":"https://grafana.example.internal/d/pcs/pcs?viewPanel=7&var-deviceId=dev3"}]'
```

上游地址也可使用内网可达的 Grafana 地址，但必须指向面板链接对应的同一个实例和组织。若已有独立 MCP Server，只填写知识库侧的 URL、token 和面板绑定。

```bash
podman-compose --profile grafana-mcp up -d mcp-grafana
podman-compose up -d --no-deps --force-recreate server
```

然后刷新知识库页面，粘贴看板链接创建 mini Dashboard。这个入口按 MCP 的 `get_dashboard_by_uid` 返回的面板 ID 列出选项。回答附带的证据链接会保留实际查询的起止时间和固定变量。若显示取数失败，首先检查 MCP 容器日志与 Grafana 数据源权限。

## Kubernetes

编排见 [mcp-grafana.yaml](../k8s/manifests/mcp-grafana.yaml)。部署在知识库 API 所在命名空间，Service 为 ClusterIP，NetworkPolicy 允许同命名空间的知识库 API Pod 访问。示例使用现有知识库 Helm chart 的标签；如另行编排，请相应调整 Pod 选择器。编排启用了只读看板和面板查询工具，Grafana 服务账号和数据源账号也应限制为所需的只读权限。

1. 创建目标命名空间。通过现有 Secret 管理方式在该命名空间创建 `mcp-grafana-secret`，包含 `GRAFANA_URL`、`MCP_GRAFANA_SERVER_TOKEN` 和可选的 `GRAFANA_SERVICE_ACCOUNT_TOKEN`。
2. 应用编排并检查 Pod 就绪。

   ```bash
   kubectl -n ai-knowledge apply -f k8s/manifests/mcp-grafana.yaml
   kubectl -n ai-knowledge rollout status deployment/mcp-grafana
   ```

3. 在知识库现有 Secret 中添加 `GRAFANA_MCP_TOKEN`，值与上面的 caller token 相同。在生产 Helm values 中配置以下内容，并使用已构建的新 server 和 web 镜像升级。

   ```yaml
   config:
     grafana:
       mcpUrl: http://mcp-grafana:8000/mcp
       allowedHosts: grafana.example.internal
       mcpUpstreamAuthConfigured: true
       mcpScopes: >-
         [{"knowledge_base_id":"00000000-0000-0000-0000-000000000001","url":"https://grafana.example.internal/d/pcs/pcs?var-deviceId=dev3"}]
       mcpTargets: >-
         [{"knowledge_base_id":"00000000-0000-0000-0000-000000000001","alias":"pcs-status","url":"https://grafana.example.internal/d/pcs/pcs?viewPanel=7&var-deviceId=dev3"}]
   ```

启用该配置时，知识库 chart 会为本命名空间的 MCP Pod 放行 TCP 8000。MCP Pod 还需能访问配置的 Grafana 上游地址。探针 `/healthz` 只验证 MCP 进程就绪；应再用知识库页面执行一次真实面板查询。
