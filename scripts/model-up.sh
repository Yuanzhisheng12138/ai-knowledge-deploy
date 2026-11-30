#!/usr/bin/env bash
#
# 启动本地 Xinference 并（可选）加载 BGE-M3 / BGE-Reranker-v2-M3。
#
# 首次运行会从 HF_ENDPOINT（默认 https://hf-mirror.com）下载模型权重，
# 合计约 4.5GB（bge-m3 约 2.2GB、bge-reranker-v2-m3 约 2.2GB），
# 缓存写入 xinference-cache 卷，重启不会重复下载。
#
# 用法:
#   scripts/model-up.sh [--env-file PATH] [--no-launch] [--timeout SECONDS]
#                       [--embedding-uid UID] [--rerank-uid UID]
#
# 选项:
#   --env-file PATH      env 文件（默认 .env）
#   --no-launch          只启动容器并等待健康，不加载模型
#   --timeout SECONDS    等待健康/加载的超时（默认 900 秒）
#   --embedding-uid UID  embedding 模型 UID（默认 bge-m3）
#   --rerank-uid UID     rerank 模型 UID（默认 bge-reranker-v2-m3）
#   -h, --help           显示帮助
#
# 环境变量:
#   CONTAINER_RUNTIME=podman|docker  强制指定运行时（默认自动探测）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

usage() {
  cat <<'EOF'
用法: scripts/model-up.sh [--env-file PATH] [--no-launch] [--timeout SECONDS]
                          [--embedding-uid UID] [--rerank-uid UID]

启动 Xinference 容器（profile: models），等待健康后加载模型。
首次启动会下载约 4.5GB 权重（HF_ENDPOINT 默认 hf-mirror.com）。

选项:
  --env-file PATH      env 文件（默认 .env）
  --no-launch          只启动，不加载模型
  --timeout SECONDS    超时秒数（默认 900）
  --embedding-uid UID  默认 bge-m3
  --rerank-uid UID     默认 bge-reranker-v2-m3
  -h, --help           显示帮助
EOF
}

ENV_FILE=".env"
LAUNCH=1
TIMEOUT=900
EMBEDDING_UID="bge-m3"
RERANK_UID="bge-reranker-v2-m3"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)
      [[ $# -ge 2 ]] || { echo "错误: --env-file 需要一个路径" >&2; exit 2; }
      ENV_FILE="$2"
      shift 2
      ;;
    --no-launch)
      LAUNCH=0
      shift
      ;;
    --timeout)
      [[ $# -ge 2 ]] || { echo "错误: --timeout 需要一个秒数" >&2; exit 2; }
      TIMEOUT="$2"
      shift 2
      ;;
    --embedding-uid)
      [[ $# -ge 2 ]] || { echo "错误: --embedding-uid 需要一个 UID" >&2; exit 2; }
      EMBEDDING_UID="$2"
      shift 2
      ;;
    --rerank-uid)
      [[ $# -ge 2 ]] || { echo "错误: --rerank-uid 需要一个 UID" >&2; exit 2; }
      RERANK_UID="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      echo "错误: 未知参数 $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

[[ "${TIMEOUT}" =~ ^[0-9]+$ ]] || { echo "错误: --timeout 必须是正整数" >&2; exit 2; }
[[ -f "${ENV_FILE}" ]] || { echo "错误: env 文件不存在: ${ENV_FILE}" >&2; exit 1; }

RUNTIME="${CONTAINER_RUNTIME:-}"
if [[ -z "${RUNTIME}" ]]; then
  if command -v podman >/dev/null 2>&1 && podman info >/dev/null 2>&1; then
    RUNTIME="podman"
  elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    RUNTIME="docker"
  fi
fi
[[ -n "${RUNTIME}" ]] || { echo "错误: 未找到可用的 podman 或 docker。" >&2; exit 1; }

# compose 命令：podman 用 podman-compose，docker 用 docker compose
compose=()
if [[ "${RUNTIME}" == "podman" ]]; then
  if command -v podman-compose >/dev/null 2>&1; then
    compose=(podman-compose --env-file "${ENV_FILE}" --profile models -f docker-compose.yml)
  else
    compose=(python3 -m podman_compose --env-file "${ENV_FILE}" --profile models -f docker-compose.yml)
  fi
else
  compose=(docker compose --env-file "${ENV_FILE}" --profile models -f docker-compose.yml)
fi

if [[ "${ENV_FILE}" != /* ]]; then
  ENV_FILE="./${ENV_FILE}"
fi
set -a
# shellcheck source=/dev/null
source "${ENV_FILE}"
set +a

echo "启动 Xinference（profile: models）..."
"${compose[@]}" up -d xinference

container_id() {
  "${RUNTIME}" ps --filter "name=xinference" --format '{{.ID}}' | head -n 1
}

cid="$(container_id)"
[[ -n "${cid}" ]] || { echo "错误: Xinference 容器未启动。" >&2; exit 1; }

echo "等待健康检查（超时 ${TIMEOUT}s，首次拉取镜像可能较慢）..."
deadline=$((SECONDS + TIMEOUT))
while true; do
  status="$("${RUNTIME}" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${cid}" 2>/dev/null || echo "unknown")"
  case "${status}" in
    healthy)
      break
      ;;
    exited | dead)
      echo "错误: Xinference 容器状态为 ${status}，请查看日志：" >&2
      echo "  ${RUNTIME} logs --tail=200 ${cid}" >&2
      exit 1
      ;;
  esac
  if [[ ${SECONDS} -ge ${deadline} ]]; then
    echo "错误: 等待 Xinference 健康超时。" >&2
    echo "  ${RUNTIME} logs --tail=200 ${cid}" >&2
    exit 1
  fi
  sleep 5
done
echo "Xinference 已就绪: http://xinference:${XINFERENCE_PORT:-9997}（仅 compose 内网）"

launch_model() {
  local uid="$1" name="$2" type="$3"

  # 幂等：已加载则跳过（用 UID 精确匹配 launch 输出）
  if "${RUNTIME}" exec "${cid}" xinference list 2>/dev/null | awk -v u="${uid}" '$0 ~ u {found=1} END {exit !found}'; then
    echo "模型已加载，跳过: ${uid}"
    return 0
  fi

  echo "加载模型: ${name} (${type})，UID=${uid} ..."
  if ! "${RUNTIME}" exec "${cid}" xinference launch \
    --model-name "${name}" --model-type "${type}" --model-uid "${uid}"; then
    echo "错误: 模型 ${name} 加载失败。" >&2
    echo "排查: ${RUNTIME} logs --tail=200 ${cid}；确认 HF_ENDPOINT 可访问、模型名有效。" >&2
    exit 1
  fi
}

if [[ ${LAUNCH} -eq 1 ]]; then
  launch_model "${EMBEDDING_UID}" "${EMBEDDING_MODEL:-bge-m3}" embedding
  launch_model "${RERANK_UID}" "${RERANK_MODEL:-bge-reranker-v2-m3}" rerank
fi

cat <<EOF

请在 .env 中确认以下配置（server/worker 重启后生效）：

  EMBEDDING_BASE_URL=http://xinference:${XINFERENCE_PORT:-9997}/v1
  EMBEDDING_MODEL=${EMBEDDING_UID}
  EMBEDDING_DIM=1024          # bge-m3 为 1024 维，必须与数据库向量列一致
  RERANK_BASE_URL=http://xinference:${XINFERENCE_PORT:-9997}/v1
  RERANK_MODEL=${RERANK_UID}

提示：首次切换维度需调整数据库列/索引，执行 scripts/db-migrate.sh 会做自检
（表为空时自动调整，表非空会给出重新向量化提示）。验证：scripts/model-status.sh
EOF
