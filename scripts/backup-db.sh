#!/usr/bin/env bash
#
# 备份 PostgreSQL 数据库（pg_dump + gzip），并按保留份数清理旧备份。
#
# 用法:
#   scripts/backup-db.sh [--dir DIR] [--keep N] [--no-compress]
#
# 选项:
#   --dir DIR       备份目录（默认取 .env 中的 BACKUP_DIR，否则 ./data/backups）
#   --keep N        保留最近 N 份备份（默认取 .env 中的 BACKUP_KEEP，否则 7）
#   --no-compress   生成未压缩的 .sql 文件
#   -h, --help      显示帮助
#
# 说明:
#   - 使用 docker compose exec 在 postgres 容器内执行 pg_dump，不会把密码写到命令行。
#   - 备份文件命名: ai-knowledge-YYYYmmdd-HHMMSS.sql.gz
#   - 建议配合 cron 使用，例如每天 03:00:
#       0 3 * * * cd /path/to/ai-knowledge-deploy && ./scripts/backup-db.sh >> ./data/backup.log 2>&1
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

usage() {
  cat <<'EOF'
用法: scripts/backup-db.sh [--dir DIR] [--keep N] [--no-compress]

选项:
  --dir DIR       备份目录（默认 .env 的 BACKUP_DIR 或 ./data/backups）
  --keep N        保留最近 N 份备份（默认 .env 的 BACKUP_KEEP 或 7）
  --no-compress   生成未压缩的 .sql 文件
  -h, --help      显示帮助
EOF
}

BACKUP_DIR_ARG=""
KEEP_ARG=""
COMPRESS=1

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dir)
      if [[ $# -lt 2 ]]; then
        echo "错误: --dir 需要一个路径参数" >&2
        exit 2
      fi
      BACKUP_DIR_ARG="$2"
      shift 2
      ;;
    --keep)
      if [[ $# -lt 2 ]]; then
        echo "错误: --keep 需要一个数字参数" >&2
        exit 2
      fi
      KEEP_ARG="$2"
      shift 2
      ;;
    --no-compress)
      COMPRESS=0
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

if ! command -v docker >/dev/null 2>&1; then
  echo "错误: 未找到 docker。" >&2
  exit 1
fi

# 尽力载入 .env 以获取 POSTGRES_* / BACKUP_* 默认值（缺失时使用下方兜底）
if [[ -f .env ]]; then
  set -a
  # shellcheck source=/dev/null
  source ./.env
  set +a
fi

POSTGRES_USER="${POSTGRES_USER:-ai_knowledge}"
POSTGRES_DB="${POSTGRES_DB:-ai_knowledge}"
BACKUP_DIR="${BACKUP_DIR_ARG:-${BACKUP_DIR:-./data/backups}}"
BACKUP_KEEP="${KEEP_ARG:-${BACKUP_KEEP:-7}}"

if ! [[ "${BACKUP_KEEP}" =~ ^[0-9]+$ ]] || [[ "${BACKUP_KEEP}" -lt 1 ]]; then
  echo "错误: --keep 必须是大于 0 的整数，当前为 ${BACKUP_KEEP}" >&2
  exit 2
fi

postgres_id="$(docker compose --env-file .env -f docker-compose.yml ps -q postgres 2>/dev/null || true)"
if [[ -z "${postgres_id}" ]]; then
  echo "错误: postgres 容器未运行，请先执行 scripts/dev-up.sh。" >&2
  exit 1
fi

mkdir -p "${BACKUP_DIR}"

timestamp="$(date '+%Y%m%d-%H%M%S')"
if [[ ${COMPRESS} -eq 1 ]]; then
  filename="ai-knowledge-${timestamp}.sql.gz"
else
  filename="ai-knowledge-${timestamp}.sql"
fi
target="${BACKUP_DIR%/}/${filename}"
tmp="${target}.part"

cleanup() {
  rm -f -- "${tmp}"
}
trap cleanup EXIT

echo "开始备份: ${POSTGRES_DB} -> ${target}"

dump_args=(pg_dump -U "${POSTGRES_USER}" -d "${POSTGRES_DB}" --no-owner --no-privileges --clean --if-exists)

if [[ ${COMPRESS} -eq 1 ]]; then
  if ! docker compose --env-file .env -f docker-compose.yml exec -T postgres "${dump_args[@]}" | gzip -9 >"${tmp}"; then
    echo "错误: pg_dump 执行失败。" >&2
    exit 1
  fi
else
  if ! docker compose --env-file .env -f docker-compose.yml exec -T postgres "${dump_args[@]}" >"${tmp}"; then
    echo "错误: pg_dump 执行失败。" >&2
    exit 1
  fi
fi

if [[ ! -s "${tmp}" ]]; then
  echo "错误: 备份文件为空，请检查数据库连接与权限。" >&2
  exit 1
fi

mv -- "${tmp}" "${target}"
trap - EXIT

size="$(wc -c <"${target}" | tr -d ' ')"
echo "备份完成: ${target} (${size} 字节)"

# 按文件名（时间戳）升序保留最近 BACKUP_KEEP 份
backups=()
while IFS= read -r file; do
  backups+=("${file}")
done < <(find "${BACKUP_DIR}" -maxdepth 1 -type f -name 'ai-knowledge-*.sql*' ! -name '*.part' | sort)

count=${#backups[@]}
if [[ ${count} -gt ${BACKUP_KEEP} ]]; then
  remove_count=$((count - BACKUP_KEEP))
  echo "清理旧备份 ${remove_count} 份（保留 ${BACKUP_KEEP} 份）"
  index=0
  while [[ ${index} -lt ${remove_count} ]]; do
    echo "  删除: ${backups[${index}]}"
    rm -f -- "${backups[${index}]}"
    index=$((index + 1))
  done
fi

echo "当前保留备份数: $(find "${BACKUP_DIR}" -maxdepth 1 -type f -name 'ai-knowledge-*.sql*' ! -name '*.part' | wc -l | tr -d ' ')"
