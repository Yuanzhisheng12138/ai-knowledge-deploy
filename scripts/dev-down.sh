#!/usr/bin/env bash
#
# 停止（并可选清理）本地/单机环境。
#
# 用法:
#   scripts/dev-down.sh [--volumes] [--images] [--env-file PATH]
#
# 选项:
#   --volumes, -v  同时删除数据卷（pgdata / miniodata / docdata，数据不可恢复）
#   --images       同时删除本项目的本地镜像
#   --env-file     指定 env 文件（默认 .env）
#   -h, --help     显示帮助
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

usage() {
  cat <<'EOF'
用法: scripts/dev-down.sh [--volumes] [--images] [--env-file PATH]

选项:
  --volumes, -v  同时删除数据卷（数据不可恢复，请先备份）
  --images       同时删除本项目的本地镜像
  --env-file     指定 env 文件（默认 .env）
  -h, --help     显示帮助
EOF
}

REMOVE_VOLUMES=0
REMOVE_IMAGES=0
ENV_FILE=".env"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --volumes | -v)
      REMOVE_VOLUMES=1
      shift
      ;;
    --images)
      REMOVE_IMAGES=1
      shift
      ;;
    --env-file)
      if [[ $# -lt 2 ]]; then
        echo "错误: --env-file 需要一个路径参数" >&2
        exit 2
      fi
      ENV_FILE="$2"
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

if ! command -v docker >/dev/null 2>&1; then
  echo "错误: 未找到 docker。" >&2
  exit 1
fi

if [[ ${REMOVE_VOLUMES} -eq 1 ]]; then
  echo "警告: 将删除所有数据卷（数据库、对象存储、解析临时文件）。" >&2
  echo "如有数据请先执行: scripts/backup-db.sh" >&2
fi

compose=(docker compose --env-file "${ENV_FILE}" -f docker-compose.yml)
down_args=(down --remove-orphans)
if [[ ${REMOVE_VOLUMES} -eq 1 ]]; then
  down_args+=(--volumes)
fi
if [[ ${REMOVE_IMAGES} -eq 1 ]]; then
  down_args+=(--rmi local)
fi

"${compose[@]}" "${down_args[@]}"

echo "环境已停止。"
