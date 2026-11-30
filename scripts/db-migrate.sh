#!/usr/bin/env bash
#
# 执行 server 仓库提供的数据库迁移。
#
# 默认直接运行 server 镜像内的 /usr/local/bin/migrate（cmd/migrate），
# 它读取 DATABASE_URL 并执行镜像内 /app/migrations 的 SQL；
# 也支持用 golang-migrate 容器执行（--runner golang-migrate，需要能拉取镜像）。
#
# 用法:
#   scripts/db-migrate.sh [--dir DIR] [--runner server|golang-migrate]
#                         [--image IMAGE] [--network NAME] [--dry-run]
#
# 选项:
#   --dir DIR              迁移文件目录（server runner 会挂载到容器 /migrations；
#                          不指定时使用镜像内置 /app/migrations）
#   --runner NAME          server（默认）或 golang-migrate
#   --image IMAGE          server 镜像（默认 ai-knowledge-server:${IMAGE_TAG:-latest}）
#   --network NAME         容器网络（默认 ai-knowledge）
#   --version N            仅 golang-migrate 支持：迁移到指定版本
#   --dry-run              只打印命令
#   -h, --help             显示帮助
#
# 环境变量:
#   CONTAINER_RUNTIME=podman|docker  强制指定运行时（默认自动探测）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

usage() {
  cat <<'EOF'
用法: scripts/db-migrate.sh [--dir DIR] [--runner server|golang-migrate] [--image IMAGE] [--network NAME] [--dry-run]

选项:
  --dir DIR        迁移文件目录（不指定则使用 server 镜像内置 /app/migrations）
  --runner NAME    server（默认）或 golang-migrate
  --image IMAGE    server 镜像（默认 ai-knowledge-server:<IMAGE_TAG>）
  --network NAME   容器网络（默认 ai-knowledge）
  --version N      golang-migrate 专用：迁移到指定版本
  --dry-run        只打印命令
  -h, --help       显示帮助

示例:
  scripts/db-migrate.sh
  scripts/db-migrate.sh --dir ../ai-knowledge-server/migrations
  CONTAINER_RUNTIME=podman scripts/db-migrate.sh --dry-run
EOF
}

RUNNER="server"
MIGRATIONS_DIR=""
TARGET_VERSION=""
SERVER_IMAGE=""
NETWORK_NAME="${COMPOSE_NETWORK:-ai-knowledge}"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)
      if [[ $# -lt 2 ]]; then
        echo "错误: --dir 需要一个路径参数" >&2
        exit 2
      fi
      MIGRATIONS_DIR="$2"
      shift 2
      ;;
    --runner)
      if [[ $# -lt 2 ]]; then
        echo "错误: --runner 需要 server 或 golang-migrate" >&2
        exit 2
      fi
      RUNNER="$2"
      shift 2
      ;;
    --image)
      if [[ $# -lt 2 ]]; then
        echo "错误: --image 需要一个镜像名" >&2
        exit 2
      fi
      SERVER_IMAGE="$2"
      shift 2
      ;;
    --network)
      if [[ $# -lt 2 ]]; then
        echo "错误: --network 需要一个网络名" >&2
        exit 2
      fi
      NETWORK_NAME="$2"
      shift 2
      ;;
    --version)
      if [[ $# -lt 2 ]]; then
        echo "错误: --version 需要一个版本号" >&2
        exit 2
      fi
      TARGET_VERSION="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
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

if [[ "${RUNNER}" != "server" && "${RUNNER}" != "golang-migrate" ]]; then
  echo "错误: --runner 只支持 server 或 golang-migrate，当前为 ${RUNNER}" >&2
  exit 2
fi

if [[ "${RUNNER}" == "server" && -n "${TARGET_VERSION}" ]]; then
  echo "错误: server 内置 migrate 不支持 --version，请使用 --runner golang-migrate" >&2
  exit 2
fi

"${SCRIPT_DIR}/check-env.sh"

env_path="./.env"
if [[ ! -f "${env_path}" ]]; then
  echo "错误: 未找到 .env，无法读取 DATABASE_URL。" >&2
  exit 1
fi
set -a
# shellcheck source=/dev/null
source "${env_path}"
set +a

if [[ -z "${DATABASE_URL:-}" ]]; then
  echo "错误: DATABASE_URL 为空。" >&2
  exit 1
fi

# 自动选择容器运行时（Podman 优先）
RUNTIME="${CONTAINER_RUNTIME:-}"
if [[ -z "${RUNTIME}" ]]; then
  if command -v podman >/dev/null 2>&1 && podman info >/dev/null 2>&1; then
    RUNTIME="podman"
  elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    RUNTIME="docker"
  fi
fi
if [[ -z "${RUNTIME}" ]]; then
  echo "错误: 未找到可用的 podman 或 docker。" >&2
  exit 1
fi

SERVER_IMAGE="${SERVER_IMAGE:-ai-knowledge-server:${IMAGE_TAG:-latest}}"
MIGRATE_IMAGE="${MIGRATE_IMAGE:-migrate/migrate:v4.17.1}"

if [[ "${RUNNER}" == "golang-migrate" ]]; then
  if [[ -z "${MIGRATIONS_DIR}" ]]; then
    MIGRATIONS_DIR="./migrations"
  fi
  if [[ ! -d "${MIGRATIONS_DIR}" ]]; then
    echo "错误: 迁移目录不存在: ${MIGRATIONS_DIR}" >&2
    exit 1
  fi
  abs_migrations="$(cd "${MIGRATIONS_DIR}" && pwd)"
  cmd=("${RUNTIME}" run --rm
    --network "${NETWORK_NAME}"
    -v "${abs_migrations}:/migrations:ro"
    "${MIGRATE_IMAGE}"
    -path=/migrations
    -database "${DATABASE_URL}")
  if [[ -n "${TARGET_VERSION}" ]]; then
    cmd+=(goto "${TARGET_VERSION}")
  else
    cmd+=(up)
  fi
else
  cmd=("${RUNTIME}" run --rm --pull=never
    --network "${NETWORK_NAME}"
    --env-file .env
    --entrypoint /usr/local/bin/migrate
    "${SERVER_IMAGE}")
  if [[ -n "${MIGRATIONS_DIR}" ]]; then
    if [[ ! -d "${MIGRATIONS_DIR}" ]]; then
      echo "错误: 迁移目录不存在: ${MIGRATIONS_DIR}" >&2
      exit 1
    fi
    abs_migrations="$(cd "${MIGRATIONS_DIR}" && pwd)"
    cmd+=(-v "${abs_migrations}:/migrations:ro" -dir /migrations)
  fi
fi

echo "运行时: ${RUNTIME}"
echo "执行器: ${RUNNER}"
echo "数据库: ${DATABASE_URL%%\?*}"
echo "网络: ${NETWORK_NAME}"

if [[ ${DRY_RUN} -eq 1 ]]; then
  echo "将执行: ${cmd[*]}"
  exit 0
fi

"${cmd[@]}"
echo "迁移完成。"
