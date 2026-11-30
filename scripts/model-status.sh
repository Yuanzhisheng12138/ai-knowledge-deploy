#!/usr/bin/env bash
#
# 查看 Xinference 已加载模型，并实测 embedding 维度。
#
# 用法:
#   scripts/model-status.sh [--env-file PATH] [--embedding-uid UID]
#
# 输出:
#   - 已加载模型列表（xinference list）
#   - 当前 .env 中的 EMBEDDING_* / RERANK_* 配置
#   - 实测 embedding 维度（调用 /v1/embeddings）
#   - 与 EMBEDDING_DIM、数据库 vector 列维度的对比
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

usage() {
  cat <<'EOF'
用法: scripts/model-status.sh [--env-file PATH] [--embedding-uid UID]

查看 Xinference 已加载模型、当前 embedding/rerank 配置与实测向量维度。

选项:
  --env-file PATH      env 文件（默认 .env）
  --embedding-uid UID  查询用的模型 UID（默认取 EMBEDDING_MODEL）
  -h, --help           显示帮助
EOF
}

ENV_FILE=".env"
EMBEDDING_UID=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)
      [[ $# -ge 2 ]] || { echo "错误: --env-file 需要一个路径" >&2; exit 2; }
      ENV_FILE="$2"
      shift 2
      ;;
    --embedding-uid)
      [[ $# -ge 2 ]] || { echo "错误: --embedding-uid 需要一个 UID" >&2; exit 2; }
      EMBEDDING_UID="$2"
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

[[ -f "${ENV_FILE}" ]] || { echo "错误: env 文件不存在: ${ENV_FILE}" >&2; exit 1; }
if [[ "${ENV_FILE}" != /* ]]; then
  ENV_FILE="./${ENV_FILE}"
fi
set -a
# shellcheck source=/dev/null
source "${ENV_FILE}"
set +a

EMBEDDING_UID="${EMBEDDING_UID:-${EMBEDDING_MODEL:-bge-m3}}"

RUNTIME="${CONTAINER_RUNTIME:-}"
if [[ -z "${RUNTIME}" ]]; then
  if command -v podman >/dev/null 2>&1 && podman info >/dev/null 2>&1; then
    RUNTIME="podman"
  elif command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
    RUNTIME="docker"
  fi
fi
[[ -n "${RUNTIME}" ]] || { echo "错误: 未找到可用的 podman 或 docker。" >&2; exit 1; }

cid="$("${RUNTIME}" ps --filter "name=xinference" --format '{{.ID}}' | head -n 1)"
if [[ -z "${cid}" ]]; then
  echo "错误: 未找到运行中的 Xinference 容器，请先执行 scripts/model-up.sh。" >&2
  exit 1
fi

status="$("${RUNTIME}" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${cid}")"
echo "== 容器 =="
echo "ID: ${cid}"
echo "状态: ${status}"
echo

echo "== 已加载模型（xinference list）=="
"${RUNTIME}" exec "${cid}" xinference list || echo "（无法列出，可能尚未加载任何模型）"
echo

echo "== 当前配置 =="
echo "EMBEDDING_BASE_URL=${EMBEDDING_BASE_URL:-<未设置>}"
echo "EMBEDDING_MODEL=${EMBEDDING_MODEL:-<未设置>}"
echo "EMBEDDING_DIM=${EMBEDDING_DIM:-<未设置>}"
echo "RERANK_BASE_URL=${RERANK_BASE_URL:-<未设置>}"
echo "RERANK_MODEL=${RERANK_MODEL:-<未设置>}"
echo

echo "== 实测 embedding 维度（模型 UID=${EMBEDDING_UID}）=="
measured="$("${RUNTIME}" exec "${cid}" python -c "
import json, sys, urllib.request
uid = sys.argv[1]
req = urllib.request.Request(
    'http://127.0.0.1:9997/v1/embeddings',
    data=json.dumps({'model': uid, 'input': ['dimension probe']}).encode(),
    headers={'Content-Type': 'application/json'},
)
try:
    payload = json.load(urllib.request.urlopen(req, timeout=60))
    print(len(payload['data'][0]['embedding']))
except Exception as exc:
    print('ERROR: %s' % exc)
    sys.exit(1)
" "${EMBEDDING_UID}" 2>&1)" || true

if [[ "${measured}" =~ ^[0-9]+$ ]]; then
  echo "实测维度: ${measured}"
  if [[ -n "${EMBEDDING_DIM:-}" && "${measured}" != "${EMBEDDING_DIM}" ]]; then
    echo "警告: 实测维度与应用配置 EMBEDDING_DIM=${EMBEDDING_DIM} 不一致。" >&2
  fi
else
  echo "${measured}"
  echo "提示: 模型可能尚未加载（scripts/model-up.sh）或 UID 不正确。" >&2
fi

# 数据库列维度（可读时对比）
PG_IMAGE="${PG_IMAGE:-pgvector/pgvector:pg16}"
if [[ -n "${DATABASE_URL:-}" ]] && "${RUNTIME}" image exists "${PG_IMAGE}" >/dev/null 2>&1; then
  db_dim="$("${RUNTIME}" run --rm --pull=never --network "${COMPOSE_NETWORK:-ai-knowledge}" "${PG_IMAGE}" \
    psql "${DATABASE_URL}" -tAc \
    "SELECT format_type(atttypid, atttypmod) FROM pg_attribute WHERE attrelid='document_chunks'::regclass AND attname='embedding'" \
    2>/dev/null | tr -d '[:space:]' || true)"
  if [[ -n "${db_dim}" ]]; then
    echo "数据库列类型: ${db_dim}"
    if [[ "${db_dim}" != "vector(${measured})" ]]; then
      echo "警告: 数据库列与实测维度不一致，上传会因维度不匹配失败；执行 scripts/db-migrate.sh 查看处理建议。" >&2
    fi
  fi
fi
