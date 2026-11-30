#!/usr/bin/env bash
#
# 对 server 的数据库执行迁移。
#
# 用法:
#   scripts/db-migrate.sh [--dir DIR] [--version N] [--runner migrate|server] [--dry-run]
#
# 选项:
#   --dir DIR             迁移文件目录（默认 ./migrations，相对于仓库根目录）
#   --version N           仅迁移到指定版本（默认迁移到最新）
#   --runner migrate      使用 golang-migrate 容器执行（默认）
#   --runner server       调用 server 镜像内的迁移子命令（server migrate up）
#   --dry-run             只打印将执行的命令
#   -h, --help            显示帮助
#
# 说明:
#   - 数据库迁移文件由 server 仓库维护，本脚本只负责执行。
#   - 默认使用 migrate/migrate 镜像，并将迁移目录挂载到容器内 /migrations。
#   - DATABASE_URL 中的主机名（默认 postgres）需在 compose 网络内可解析。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

usage() {
  cat <<'EOF'
用法: scripts/db-migrate.sh [--dir DIR] [--version N] [--runner migrate|server] [--dry-run]

选项:
  --dir DIR        迁移文件目录（默认 ./migrations）
  --version N      仅迁移到指定版本
  --runner NAME    migrate（默认，golang-migrate 容器）或 server（server 内置迁移命令）
  --dry-run        只打印命令，不执行
  -h, --help       显示帮助

示例:
  scripts/db-migrate.sh
  scripts/db-migrate.sh --dir ./migrations --version 20240101000000
  scripts/db-migrate.sh --runner server
EOF
}

MIGRATIONS_DIR="./migrations"
TARGET_VERSION=""
RUNNER="migrate"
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
    --version)
      if [[ $# -lt 2 ]]; then
        echo "错误: --version 需要一个版本号" >&2
        exit 2
      fi
      TARGET_VERSION="$2"
      shift 2
      ;;
    --runner)
      if [[ $# -lt 2 ]]; then
        echo "错误: --runner 需要 migrate 或 server" >&2
        exit 2
      fi
      RUNNER="$2"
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

if [[ "${RUNNER}" != "migrate" && "${RUNNER}" != "server" ]]; then
  echo "错误: --runner 只支持 migrate 或 server，当前为 ${RUNNER}" >&2
  exit 2
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "错误: 未找到 docker。" >&2
  exit 1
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

postgres_id="$(docker compose --env-file .env -f docker-compose.yml ps -q postgres 2>/dev/null || true)"
if [[ -z "${postgres_id}" ]]; then
  echo "错误: postgres 容器未运行，请先执行 scripts/dev-up.sh。" >&2
  exit 1
fi

NETWORK_NAME="${COMPOSE_NETWORK:-ai-knowledge}"
MIGRATE_IMAGE="${MIGRATE_IMAGE:-migrate/migrate:v4.17.1}"

if [[ "${RUNNER}" == "migrate" ]]; then
  if [[ ! -d "${MIGRATIONS_DIR}" ]]; then
    echo "错误: 迁移目录不存在: ${MIGRATIONS_DIR}" >&2
    echo "请从 server 仓库复制迁移文件，或用 --dir 指定实际路径。" >&2
    exit 1
  fi
  abs_migrations="$(cd "${MIGRATIONS_DIR}" && pwd)"
  cmd=(docker run --rm
    --network "${NETWORK_NAME}"
    -v "${abs_migrations}:/migrations:ro"
    "${MIGRATE_IMAGE}"
    -path=/migrations
    -database "${DATABASE_URL}")
else
  cmd=(docker compose --env-file .env -f docker-compose.yml run --rm
    --entrypoint /app/server
    server migrate)
fi

if [[ -n "${TARGET_VERSION}" ]]; then
  cmd+=(goto "${TARGET_VERSION}")
else
  cmd+=(up)
fi

echo "迁移执行器: ${RUNNER}"
echo "数据库: ${DATABASE_URL%%\?*}"
echo "迁移目录: ${MIGRATIONS_DIR}"
echo "目标版本: ${TARGET_VERSION:-latest}"

if [[ ${DRY_RUN} -eq 1 ]]; then
  echo "将执行: ${cmd[*]}"
  exit 0
fi

"${cmd[@]}"

echo "迁移完成。"
