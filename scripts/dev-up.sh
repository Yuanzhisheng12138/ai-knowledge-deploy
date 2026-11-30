#!/usr/bin/env bash
#
# 一键启动本地/单机环境，并等待所有服务通过健康检查。
#
# 用法:
#   scripts/dev-up.sh [--build-local] [--no-wait] [--timeout SECONDS] [--env-file PATH]
#
# 选项:
#   --build-local     使用 compose build 段从同级仓库构建镜像（需三个仓库同级）
#   --no-wait         只启动，不等待健康检查
#   --timeout SECONDS 等待健康检查的超时时间（默认 240 秒）
#   --env-file PATH   指定完整 env 文件（默认 .env；会替代而非叠加 .env）
#   -h, --help        显示帮助
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${REPO_ROOT}"

usage() {
  cat <<'EOF'
用法: scripts/dev-up.sh [--build-local] [--no-wait] [--timeout SECONDS] [--env-file PATH]

选项:
  --build-local     使用 compose build 段从同级仓库构建镜像（需三个仓库同级）
  --no-wait         只启动，不等待健康检查
  --timeout SECONDS 等待健康检查的超时时间（默认 240 秒）
  --env-file PATH   指定完整 env 文件（默认 .env；会替代而非叠加 .env）
  -h, --help        显示帮助
EOF
}

BUILD_LOCAL=0
WAIT=1
TIMEOUT=240
ENV_FILE=".env"
ENV_FILE_EXPLICIT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --build-local)
      BUILD_LOCAL=1
      shift
      ;;
    --no-wait)
      WAIT=0
      shift
      ;;
    --timeout)
      if [[ $# -lt 2 ]]; then
        echo "错误: --timeout 需要一个秒数参数" >&2
        exit 2
      fi
      TIMEOUT="$2"
      shift 2
      ;;
    --env-file)
      if [[ $# -lt 2 ]]; then
        echo "错误: --env-file 需要一个路径参数" >&2
        exit 2
      fi
      ENV_FILE="$2"
      ENV_FILE_EXPLICIT=1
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

if ! [[ "${TIMEOUT}" =~ ^[0-9]+$ ]]; then
  echo "错误: --timeout 必须是正整数秒数" >&2
  exit 2
fi

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "错误: env 文件不存在: ${ENV_FILE}" >&2
  if [[ ${ENV_FILE_EXPLICIT} -eq 1 ]]; then
    echo "--env-file 会替代默认 .env（不是追加），必须传入完整文件。建议：" >&2
    echo "  cp .env /path/to/secrets.env && \$EDITOR /path/to/secrets.env" >&2
  else
    echo "请先执行: cp .env.example .env 并按提示修改。" >&2
  fi
  exit 1
fi

if [[ ${ENV_FILE_EXPLICIT} -eq 1 ]]; then
  required_env=(DATABASE_URL POSTGRES_PASSWORD JWT_SECRET S3_BUCKET)
  missing_env=()
  for key in "${required_env[@]}"; do
    if ! grep -qE "^[[:space:]]*(export[[:space:]]+)?${key}=.+" "${ENV_FILE}"; then
      missing_env+=("${key}")
    fi
  done
  if [[ ${#missing_env[@]} -gt 0 ]]; then
    echo "错误: ${ENV_FILE} 缺少关键变量: ${missing_env[*]}" >&2
    echo "--env-file 会替代默认 .env（不是叠加），需要完整文件；建议先复制再修改：" >&2
    echo "  cp .env /path/to/secrets.env && \$EDITOR /path/to/secrets.env" >&2
    exit 1
  fi
fi

if ! command -v docker >/dev/null 2>&1; then
  echo "错误: 未找到 docker，请先安装 Docker Desktop 或 Docker Engine。" >&2
  exit 1
fi

if ! docker info >/dev/null 2>&1; then
  echo "错误: Docker daemon 未运行，请先启动 Docker。" >&2
  exit 1
fi

"${SCRIPT_DIR}/check-env.sh" --env-file "${ENV_FILE}"

# 载入变量用于后续提示与镜像检查（check-env.sh 已校验过内容）
env_path="${ENV_FILE}"
if [[ "${env_path}" != /* ]]; then
  env_path="./${env_path}"
fi
set -a
# shellcheck source=/dev/null
source "${env_path}"
set +a

compose=(docker compose --env-file "${ENV_FILE}" -f docker-compose.yml)

# 本地构建时不需要预先检查镜像；否则镜像必须由各应用仓库构建并存在本地/仓库中
if [[ ${BUILD_LOCAL} -eq 0 ]]; then
  image_tag="${IMAGE_TAG:-latest}"
  missing=0
  for image in ai-knowledge-web ai-knowledge-server ai-knowledge-parser; do
    if ! docker image inspect "${image}:${image_tag}" >/dev/null 2>&1; then
      echo "缺少镜像: ${image}:${image_tag}" >&2
      missing=1
    fi
  done
  if [[ ${missing} -ne 0 ]]; then
    cat >&2 <<EOF
错误: 应用镜像不完整。

三种解决方式：
  1) 在三个应用仓库分别构建并打标签，例如：
       docker build -t ai-knowledge-server:${image_tag} ../ai-knowledge-server
  2) 从镜像仓库拉取固定版本，例如：
       docker pull <registry>/ai-knowledge-server:${image_tag}
       （同时修改 compose 中的 image 名称或 IMAGE_TAG）
  3) 本地联调：确保三个仓库与本仓库同级，然后执行：
       scripts/dev-up.sh --build-local
EOF
    exit 1
  fi
fi

echo
echo "启动服务..."
up_args=(up -d)
if [[ ${BUILD_LOCAL} -eq 1 ]]; then
  up_args+=(--build)
fi
"${compose[@]}" "${up_args[@]}"

if [[ ${WAIT} -eq 0 ]]; then
  echo "已启动（未等待健康检查）。"
  exit 0
fi

services=(postgres minio parser server worker web nginx)
echo
echo "等待健康检查（超时 ${TIMEOUT}s）..."

deadline=$((SECONDS + TIMEOUT))
while true; do
  pending=0
  for service in "${services[@]}"; do
    container_id="$("${compose[@]}" ps -q "${service}" 2>/dev/null || true)"
    if [[ -z "${container_id}" ]]; then
      pending=1
      continue
    fi
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${container_id}")"
    case "${status}" in
      healthy | running) ;;
      *)
        pending=1
        echo "  [等待] ${service}: ${status}"
        ;;
    esac
  done

  if [[ ${pending} -eq 0 ]]; then
    break
  fi

  if [[ ${SECONDS} -ge ${deadline} ]]; then
    echo "错误: 等待健康检查超时（${TIMEOUT}s）。" >&2
    "${compose[@]}" ps >&2
    echo "排查建议: scripts/dev-down.sh 后查看日志: docker compose logs --tail=200" >&2
    exit 1
  fi

  sleep 3
done

gateway_port="${GATEWAY_PORT:-8080}"
echo
echo "全部服务健康。"
echo "  网关:   http://localhost:${gateway_port}"
echo "  API:    http://localhost:${gateway_port}/api/"
echo "  MinIO:  http://localhost:${MINIO_CONSOLE_PORT:-9001} （仅本机可访问）"
echo "  数据库: 127.0.0.1:${POSTGRES_PORT:-5432} （仅本机可访问）"
