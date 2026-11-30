#!/usr/bin/env bash
#
# 校验部署所需的环境变量是否齐全、是否仍为占位符。
#
# 用法:
#   scripts/check-env.sh [--env-file PATH] [--strict]
#
# 选项:
#   --env-file PATH  指定 env 文件，默认优先 .env，不存在时回退到 .env.example
#   --strict         缺少 LLM / Embedding / Rerank 配置时也视为错误
#   -h, --help       显示帮助
#
# 说明:
#   - 当校验的是 .env.example 时，占位符只告警不报错，便于 CI 校验模板结构。
#   - 退出码: 0 全部通过; 1 存在缺失或占位符; 2 参数错误。
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

usage() {
  cat <<'EOF'
用法: scripts/check-env.sh [--env-file PATH] [--strict]

校验部署所需的环境变量是否齐全、是否仍为占位符。

选项:
  --env-file PATH  指定 env 文件（默认 .env，不存在时回退 .env.example）
  --strict         缺少 LLM / Embedding / Rerank 配置时也视为错误
  -h, --help       显示帮助

示例:
  cp .env.example .env && $EDITOR .env
  scripts/check-env.sh
EOF
}

ENV_FILE=""
STRICT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env-file)
      if [[ $# -lt 2 ]]; then
        echo "错误: --env-file 需要一个路径参数" >&2
        exit 2
      fi
      ENV_FILE="$2"
      shift 2
      ;;
    --strict)
      STRICT=1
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

if [[ -z "${ENV_FILE}" ]]; then
  if [[ -f "${REPO_ROOT}/.env" ]]; then
    ENV_FILE="${REPO_ROOT}/.env"
  else
    ENV_FILE="${REPO_ROOT}/.env.example"
    echo "提示: 未找到 .env，改用 .env.example 进行结构校验（占位符只告警）。" >&2
  fi
fi

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "错误: env 文件不存在: ${ENV_FILE}" >&2
  exit 1
fi

IS_EXAMPLE=0
case "$(basename "${ENV_FILE}")" in
  *.example) IS_EXAMPLE=1 ;;
esac

# 读取 .env（KEY=VALUE 格式，注释行会被忽略）
env_path="${ENV_FILE}"
if [[ "${env_path}" != /* ]]; then
  env_path="./${env_path}"
fi
set -a
# shellcheck source=/dev/null
source "${env_path}"
set +a
# 变量可能未定义，下面统一做存在性判断，临时关闭 nounset
set +u

required_vars=(
  IMAGE_TAG
  GATEWAY_PORT
  POSTGRES_USER
  POSTGRES_PASSWORD
  POSTGRES_DB
  DATABASE_URL
  MINIO_ROOT_USER
  MINIO_ROOT_PASSWORD
  S3_ENDPOINT
  S3_BUCKET
  S3_ACCESS_KEY
  S3_SECRET_KEY
  JWT_SECRET
  PARSER_BASE_URL
  PARSER_PORT
  PARSER_MAX_FILE_SIZE_MB
)

# 生产环境中绝对不能是占位符的变量
secret_vars=(
  POSTGRES_PASSWORD
  DATABASE_URL
  MINIO_ROOT_PASSWORD
  S3_SECRET_KEY
  JWT_SECRET
)

placeholder_pattern='CHANGE_ME|change-me|change_me|changeme|your-|example\.internal'

errors=0
warnings=0

fail() {
  echo "  [缺失] $1" >&2
  errors=$((errors + 1))
}

warn() {
  echo "  [警告] $1" >&2
  warnings=$((warnings + 1))
}

echo "校验文件: ${ENV_FILE}"
echo

for name in "${required_vars[@]}"; do
  value="${!name}"
  if [[ -z "${value}" ]]; then
    fail "${name} 未设置"
  fi
done

for name in "${secret_vars[@]}"; do
  value="${!name}"
  if [[ -n "${value}" ]] && [[ "${value}" =~ ${placeholder_pattern} ]]; then
    if [[ ${IS_EXAMPLE} -eq 1 ]]; then
      warn "${name} 仍是占位符（模板文件，忽略）"
    else
      fail "${name} 仍是占位符，请在 ${ENV_FILE} 中替换为真实值"
    fi
  fi
done

image_tag_lower="$(printf '%s' "${IMAGE_TAG-}" | tr '[:upper:]' '[:lower:]')"
if [[ "${image_tag_lower}" == "latest" ]]; then
  warn "IMAGE_TAG=latest，生产环境建议固定为具体版本号"
fi

if [[ -n "${LLM_API_STYLE-}" ]] && ! [[ "${LLM_API_STYLE}" =~ ^(chat|responses)$ ]]; then
  fail "LLM_API_STYLE 只支持 chat 或 responses，当前为 ${LLM_API_STYLE}"
fi

if [[ -n "${EMBEDDING_DIM-}" ]] && ! [[ "${EMBEDDING_DIM}" =~ ^[0-9]+$ ]]; then
  fail "EMBEDDING_DIM 必须是正整数，当前为 ${EMBEDDING_DIM}"
fi

if [[ -n "${GATEWAY_PORT-}" ]] && ! [[ "${GATEWAY_PORT}" =~ ^[0-9]+$ ]]; then
  fail "GATEWAY_PORT 必须是正整数，当前为 ${GATEWAY_PORT}"
fi

strict_vars=(
  LLM_BASE_URL
  LLM_API_KEY
  LLM_MODEL
  EMBEDDING_BASE_URL
  EMBEDDING_API_KEY
  EMBEDDING_MODEL
)

for name in "${strict_vars[@]}"; do
  value="${!name}"
  if [[ -z "${value}" ]]; then
    if [[ ${STRICT} -eq 1 ]]; then
      fail "${name} 未设置（--strict 模式）"
    else
      warn "${name} 为空，server 的问答/检索功能将不可用"
    fi
  fi
done

echo
if [[ ${errors} -gt 0 ]]; then
  echo "校验失败: ${errors} 项错误，${warnings} 项警告。" >&2
  echo "请参考 .env.example 补全后重试。" >&2
  exit 1
fi

echo "校验通过（${#required_vars[@]} 个必需变量），${warnings} 项警告。"
