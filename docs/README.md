# AI 知识库 文档中心

本目录汇总 AI 知识库平台的架构、技术选型、接口、部署、模型与进度记录。
平台由四个仓库组成：`ai-knowledge-web`、`ai-knowledge-server`、`ai-knowledge-parser`、`ai-knowledge-deploy`。

## 阅读顺序

| 文档 | 内容 | 适合谁 |
| --- | --- | --- |
| [architecture.md](architecture.md) | 系统拓扑、两条核心链路（入库 / 问答）、数据模型 | 所有人，先读这篇 |
| [tech-stack.md](tech-stack.md) | 技术栈清单与选型理由 | 开发、架构评审 |
| [api-contract.md](api-contract.md) | 网关路由、服务端口、对外 API 约定 | 前后端联调 |
| [deployment.md](deployment.md) | Podman 本地部署、Helm/K8s、代理、密钥、备份 | 运维、部署 |
| [models.md](models.md) | LLM / Embedding / Rerank 配置、维度迁移、模型评估 | 算法、后端 |
| [progress.md](progress.md) | 各仓库当前完成度与已验证项 | 项目跟踪 |
| [decisions.md](decisions.md) | 关键架构决策记录（ADR） | 需要了解「为什么」的人 |

## 快速导航

- 想在本机跑起来：见 [deployment.md](deployment.md) 的「本地开发（Podman）」。
- 想部署到 Kubernetes：见 [deployment.md](deployment.md) 的「Kubernetes / Helm」。
- 想换模型或调整向量维度：见 [models.md](models.md) 的「维度与迁移」。
- 想确认某功能是否已经可用：见 [progress.md](progress.md)。

## 维护约定

- 本目录只记录**跨仓库**的公共事实；单个仓库的内部实现细节留在各自仓库的 README 中。
- 接口以 `ai-knowledge-server/docs/api-contract.md` 为准，本目录的
  [api-contract.md](api-contract.md) 只做部署层与入口的汇总。
- 配置项的权威来源是 `.env.example` 与 `helm/ai-knowledge/values.yaml`，
  文档中的表格用于解释，不替代配置文件。
- 架构或技术选型发生实质变化时，在 [decisions.md](decisions.md) 追加一条记录，
  而不是改写旧决策。

> 说明：用户提供的完整架构规划原文仅在本地保留，不纳入版本管理；
> 本目录的文档是对其落地情况的整理与补充。
