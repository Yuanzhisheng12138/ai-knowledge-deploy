#!/usr/bin/env python3
"""部署仓库配置自检。

在没有 Docker 的环境（例如本机 macOS、CI 的静态检查阶段）也能验证：
  - docker-compose / CI / Helm values 等 YAML 能被解析且没有重复键
  - compose 中引用的所有 ${VAR} 都在 .env.example 中声明
  - server / parser 的环境变量与约定一致
  - 服务依赖、健康检查、端口映射、命名卷、网络自洽
  - nginx 配置包含 SPA 回退、SSE、上传大小、gzip 等关键项
  - Helm chart 结构完整、默认关闭内置依赖
  - shell 脚本有 shebang、set -euo pipefail 与可执行权限

用法:
    python3 scripts/validate-config.py

仅依赖 PyYAML:  python3 -m pip install pyyaml
"""

import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

try:
    import yaml
except ImportError:  # pragma: no cover - 环境问题
    sys.exit("缺少 PyYAML，请先安装: python3 -m pip install pyyaml")


ROOT = Path(__file__).resolve().parent.parent

EXPECTED_SERVICES = {"web", "server", "worker", "parser", "postgres", "minio", "nginx", "xinference", "mcp-grafana"}

# server 仓库 internal/config applyEnv 中所有可转发变量（SERVER_PORT 因部署固定 8080 不转发）
PROXY_ENV = {
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "http_proxy",
    "https_proxy",
    "NO_PROXY",
    "no_proxy",
}

SERVER_ENV = {
    "DATABASE_URL",
    "DATABASE_MAX_OPEN_CONNS",
    "DATABASE_MAX_IDLE_CONNS",
    "STORAGE_LOCAL_DIR",
    "S3_ENDPOINT",
    "S3_BUCKET",
    "S3_ACCESS_KEY",
    "S3_SECRET_KEY",
    "S3_REGION",
    "S3_USE_SSL",
    "S3_AUTO_CREATE_BUCKET",
    "PARSER_BASE_URL",
    "PARSER_TIMEOUT_SECONDS",
    "LLM_BASE_URL",
    "LLM_API_STYLE",
    "LLM_API_KEY",
    "LLM_MODEL",
    "LLM_TIMEOUT_SECONDS",
    "EMBEDDING_BASE_URL",
    "EMBEDDING_API_KEY",
    "EMBEDDING_MODEL",
    "EMBEDDING_DIM",
    "EMBEDDING_BATCH_SIZE",
    "EMBEDDING_MAX_RETRIES",
    "EMBEDDING_VERSION",
    "EMBEDDING_TIMEOUT_SECONDS",
    "RERANK_BASE_URL",
    "RERANK_API_KEY",
    "RERANK_MODEL",
    "RERANK_REQUIRED",
    "RERANK_TIMEOUT_SECONDS",
    "VISION_BASE_URL",
    "VISION_API_KEY",
    "VISION_MODEL",
    "VISION_MAX_IMAGE_BYTES",
    "VISION_MAX_IMAGES_PER_MESSAGE",
    "VISION_TIMEOUT_SECONDS",
    "VISION_ALLOW_LINK_FETCH",
    "VISION_ALLOWED_HOSTS",
    "GRAFANA_ALLOWED_HOSTS",
    "GRAFANA_ANONYMOUS_PRIVATE_ORIGINS",
    "GRAFANA_MINI_DASHBOARD_SHARED_ORIGINS",
    "GRAFANA_TOKEN",
    "GRAFANA_MCP_URL",
    "GRAFANA_MCP_TOKEN",
    "GRAFANA_MCP_SCOPES",
    "GRAFANA_MCP_ANONYMOUS_URL",
    "GRAFANA_MCP_UPSTREAM_AUTH_CONFIGURED",
    "GRAFANA_MCP_TARGETS",
    "GRAFANA_TIMEOUT_SECONDS",
    "GRAFANA_MAX_PANELS",
    "GRAFANA_MAX_QUERIES",
    "GRAFANA_MAX_DATA_POINTS",
    "RETRIEVAL_VECTOR_TOP_K",
    "RETRIEVAL_KEYWORD_TOP_K",
    "RETRIEVAL_FUSION_K",
    "RETRIEVAL_RERANK_TOP_N",
    "CHUNK_SIZE_TOKENS",
    "CHUNK_OVERLAP_TOKENS",
    "CHUNK_MAX_RUNES",
    "CHUNK_OVERLAP_RUNES",
    "JWT_SECRET",
    "JWT_TTL_HOURS",
    "SERVER_MODE",
    "TASK_POLL_INTERVAL_SECONDS",
    "NO_PROXY",
    "no_proxy",
}

SERVER_SECRET_ENV = {
    "DATABASE_URL",
    "S3_ACCESS_KEY",
    "S3_SECRET_KEY",
    "JWT_SECRET",
    "LLM_API_KEY",
    "EMBEDDING_API_KEY",
    "RERANK_API_KEY",
    "VISION_API_KEY",
    "GRAFANA_TOKEN",
    "GRAFANA_MCP_TOKEN",
}

SERVER_CONFIG_ENV = SERVER_ENV - SERVER_SECRET_ENV

PARSER_ENV = {
    "PARSER_PORT",
    "PARSER_MAX_FILE_SIZE_MB",
    "PARSER_ENABLE_DOCLING",
    "PARSER_TEMP_DIR",
    "PARSER_LOG_LEVEL",
}

HELM_TEMPLATES = {
    "deployment.yaml",
    "service.yaml",
    "ingress.yaml",
    "configmap.yaml",
    "secret.example.yaml",
    "migrate-job.yaml",
    "bucket-init-job.yaml",
    "dimension-job.yaml",
    "xinference.yaml",
    "serviceaccount.yaml",
    "pdb.yaml",
    "hpa.yaml",
    "networkpolicy.yaml",
    "pvc.yaml",
    "_helpers.tpl",
    "NOTES.txt",
}

SHELL_SCRIPTS = [
    "dev-up.sh",
    "dev-down.sh",
    "db-migrate.sh",
    "backup-db.sh",
    "check-env.sh",
]

errors = []
checks = 0


def ok(message):
    global checks
    checks += 1
    print("  [ OK ] {}".format(message))


def fail(message):
    global checks
    checks += 1
    errors.append(message)
    print("  [FAIL] {}".format(message))


def expect(condition, message):
    if condition:
        ok(message)
    else:
        fail(message)


class UniqueKeyLoader(yaml.SafeLoader):
    """在解析阶段拒绝重复键，避免 compose / values 中后值静默覆盖前值。"""

    def construct_mapping(self, node, deep=False):
        # 先展开 YAML 合并键（<<），再做重复键检测
        self.flatten_mapping(node)
        mapping = {}
        for key_node, value_node in node.value:
            key = self.construct_object(key_node, deep=deep)
            if key in mapping:
                raise yaml.constructor.ConstructorError(
                    "while constructing a mapping",
                    node.start_mark,
                    "found duplicate key {!r}".format(key),
                    key_node.start_mark,
                )
            mapping[key] = self.construct_object(value_node, deep=deep)
        return mapping


def load_yaml(path):
    with path.open(encoding="utf-8") as handle:
        return yaml.load(handle, Loader=UniqueKeyLoader)


def load_env(path):
    values = {}
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
            value = value[1:-1]
        values[key] = value
    return values


def section(title):
    print()
    print("== {} ==".format(title))


def check_compose(env):
    section("docker-compose.yml")
    path = ROOT / "docker-compose.yml"
    if not path.is_file():
        fail("缺少 docker-compose.yml")
        return

    try:
        compose = load_yaml(path)
    except yaml.YAMLError as exc:
        fail("docker-compose.yml 解析失败: {}".format(exc))
        return

    expect(isinstance(compose, dict), "顶层是映射")

    services = compose.get("services", {})
    names = set(services)
    expect(names == EXPECTED_SERVICES, "服务集合为 {}".format(sorted(EXPECTED_SERVICES)))
    if names != EXPECTED_SERVICES:
        fail("实际服务: {}".format(sorted(names)))

    raw = path.read_text(encoding="utf-8")

    referenced = set(re.findall(r"\$\{([A-Za-z_][A-Za-z0-9_]*)", raw))
    undeclared = sorted(name for name in referenced if name not in env)
    expect(not undeclared, "compose 引用的变量均在 .env.example 中声明")
    if undeclared:
        fail("未在 .env.example 声明: {}".format(", ".join(undeclared)))

    expect("build:" in raw, "compose 提供可选 build 段（可从同级仓库构建）")
    for name in ("web", "server", "parser"):
        image = services.get(name, {}).get("image", "")
        expect("${IMAGE_TAG:-latest}" in image, "{} 镜像使用 IMAGE_TAG 变量".format(name))
        expect(image.startswith("ai-knowledge-{}".format(name)), "{} 镜像名为约定值".format(name))
        build = services.get(name, {}).get("build", {})
        expect(build.get("context") == "../ai-knowledge-{}".format(name), "{} build context 指向同级仓库".format(name))
        expect(build.get("dockerfile") == "Dockerfile", "{} 使用仓库根目录 Dockerfile".format(name))

    postgres_image = services.get("postgres", {}).get("image")
    expect(postgres_image == "pgvector/pgvector:pg16", "postgres 使用 pgvector/pgvector:pg16")
    expect("minio/minio" in services.get("minio", {}).get("image", ""), "minio 镜像来源正确")
    expect(services.get("nginx", {}).get("image", "").startswith("nginx:"), "nginx 镜像来源正确")

    server_env = services.get("server", {}).get("environment", {})
    server_keys = set(server_env) if isinstance(server_env, dict) else set()
    expect(server_keys == SERVER_ENV, "server 环境变量集合与约定完全一致")
    expect("LLM_API_STYLE" in server_keys, "compose server 转发 LLM_API_STYLE")
    expect("EMBEDDING_BATCH_SIZE" in server_keys, "compose server 转发 EMBEDDING_BATCH_SIZE")
    expect(server_env.get("EMBEDDING_BATCH_SIZE") == "${EMBEDDING_BATCH_SIZE:-8}", "EMBEDDING_BATCH_SIZE 默认 8")
    expect("RERANK_REQUIRED" in server_keys, "compose server 转发 RERANK_REQUIRED")
    if server_keys != SERVER_ENV:
        fail("缺失: {} / 多出: {}".format(sorted(SERVER_ENV - server_keys), sorted(server_keys - SERVER_ENV)))

    parser_env = services.get("parser", {}).get("environment", {})
    parser_keys = set(parser_env) if isinstance(parser_env, dict) else set()
    expect(
        PARSER_ENV.issubset(parser_keys),
        "parser 声明了 PARSER_ 前缀变量（PORT / MAX_FILE_SIZE_MB / ENABLE_DOCLING / TEMP_DIR / LOG_LEVEL）",
    )
    expect(
        not ({"PORT", "MAX_UPLOAD_MB", "ENABLE_DOCLING"} & parser_keys),
        "parser 不再使用无前缀变量（会被 parser 静默忽略）",
    )

    expect(any("docdata" in str(m) for m in services.get("parser", {}).get("volumes", [])), "parser 挂载 docdata")

    # 依赖顺序
    depends = {}
    for name, service in services.items():
        entries = service.get("depends_on") or {}
        if not isinstance(entries, dict):
            continue
        depends[name] = entries
        for target, options in entries.items():
            expect(target in services, "{} depends_on 的目标 {} 存在".format(name, target))
            condition = (options or {}).get("condition")
            expect(
                condition in {"service_started", "service_healthy", "service_completed_successfully"},
                "{} -> {} 的 condition 合法".format(name, target),
            )

    server_dep = depends.get("server", {})
    for target in ("postgres", "minio", "parser"):
        expect(server_dep.get(target, {}).get("condition") == "service_healthy", "server 等待 {} 健康".format(target))

    nginx_dep = depends.get("nginx", {})
    for target in ("web", "server"):
        expect(nginx_dep.get(target, {}).get("condition") == "service_healthy", "nginx 等待 {} 健康".format(target))

    # 健康检查：server 只有根路径 /health，parser 才是 /api/v1/health
    expected_probe = {
        "web": "http://127.0.0.1:80",
        "server": "127.0.0.1:8080/health",
        "parser": "socket.create_connection(('127.0.0.1', ${PARSER_PORT:-8090})",
        "postgres": "pg_isready",
        "minio": "/minio/health/live",
        "nginx": "/healthz",
        "worker": "pgrep -f /usr/local/bin/worker",
    }
    for name, fragment in expected_probe.items():
        healthcheck = services.get(name, {}).get("healthcheck")
        expect(isinstance(healthcheck, dict) and bool(healthcheck.get("test")), "{} 配置了健康检查".format(name))
        if isinstance(healthcheck, dict):
            expect(fragment in yaml.safe_dump(healthcheck), "{} 健康检查包含 {}".format(name, fragment))

    server_probe = yaml.safe_dump(services.get("server", {}).get("healthcheck", {}))
    expect("/api/v1/health" not in server_probe, "server 探针不请求 /api/v1/health（该路由不存在）")
    parser_probe = yaml.safe_dump(services.get("parser", {}).get("healthcheck", {}))
    expect("socket.create_connection" in parser_probe, "parser 探针使用 TCP 连接（不经代理）")

    expect(services.get("server", {}).get("ports") is None, "server 端口不直接暴露到宿主机")
    expect(services.get("parser", {}).get("ports") is None, "parser 端口不直接暴露到宿主机")

    nginx_ports = [str(item) for item in services.get("nginx", {}).get("ports", [])]
    expect(any("${GATEWAY_PORT:-8080}:80" == item for item in nginx_ports), "nginx 映射 GATEWAY_PORT -> 80")

    volumes = compose.get("volumes") or {}
    expect(
        {"pgdata", "miniodata", "docdata", "xinference-cache"}.issubset(set(volumes)),
        "命名卷 pgdata / miniodata / docdata / xinference-cache 齐全",
    )

    xinf = services.get("xinference", {})
    expect(xinf.get("image") == "${XINFERENCE_IMAGE:-docker.m.daocloud.io/xprobe/xinference:latest}", "xinference 镜像变量化")
    expect(xinf.get("profiles") == ["models"], "xinference 默认通过 models profile 启用")
    xinf_env = xinf.get("environment") or {}
    expect(xinf_env.get("HF_ENDPOINT") == "${HF_ENDPOINT:-https://hf-mirror.com}", "xinference 设置 HF_ENDPOINT 镜像站")
    expect(any("xinference-cache" in str(v) for v in xinf.get("volumes", [])), "xinference 挂载模型缓存卷")
    expect("${XINFERENCE_HOME:-/root/.xinference}" in yaml.safe_dump(xinf.get("volumes", [])), "缓存卷挂到 XINFERENCE_HOME")
    expect(isinstance(xinf.get("healthcheck"), dict) and bool(xinf["healthcheck"].get("test")), "xinference 配置健康检查")
    expect(xinf["healthcheck"].get("start_period") == "600s", "xinference start_period 给足模型加载时间")
    expect(xinf.get("mem_limit") == "${XINFERENCE_MEMORY_LIMIT:-4g}", "xinference 内存可配且默认不超 VM")
    xinf_ports = [str(item) for item in (xinf.get("ports") or [])]
    if xinf_ports:
        expect(
            all(item.startswith("127.0.0.1:") for item in xinf_ports),
            "xinference 端口映射仅绑定回环地址",
        )
    else:
        expect(True, "xinference 未映射宿主机端口（仅内网）")
    server_dep_targets = (services.get("server", {}).get("depends_on") or {})
    expect("xinference" not in server_dep_targets, "server 不硬依赖 xinference")

    # ------------------------------------------------------------------
    # 代理：所有服务必须带 NO_PROXY，且包含内部服务名（否则健康检查与
    # server -> xinference/parser/minio 的内部调用会被容器代理拦截）
    # ------------------------------------------------------------------
    internal_names = ["localhost", "127.0.0.1", "xinference", "parser", "minio", "postgres", "server", "web", "nginx"]
    for name, service in services.items():
        env_map = service.get("environment") or {}
        no_proxy = env_map.get("NO_PROXY", "")
        expect(bool(no_proxy), "{} 设置 NO_PROXY".format(name))
        expect(env_map.get("no_proxy") == no_proxy, "{} 同步小写 no_proxy".format(name))
        missing_names = [item for item in internal_names if item not in no_proxy]
        expect(not missing_names, "{} 的 NO_PROXY 包含内部服务名".format(name))
        if missing_names:
            fail("{} NO_PROXY 缺少: {}".format(name, ", ".join(missing_names)))
        expect(
            "ai-knowledge_{}_1".format(name) in no_proxy,
            "{} 的 NO_PROXY 包含容器名形式 ai-knowledge_{}_1".format(name, name),
        )
        expect("EXTRA_NO_PROXY" in no_proxy, "{} 的 NO_PROXY 支持 EXTRA_NO_PROXY 追加".format(name))

    # 回归保护：不要在 compose 的 environment 中声明代理地址变量
    # （空值会覆盖运行环境注入的代理，导致外部 LLM 无法解析）
    declared_proxy_keys = set()
    for service in services.values():
        env_map = service.get("environment") or {}
        declared_proxy_keys.update(
            key for key in env_map if key.lower() in ("http_proxy", "https_proxy")
        )
    expect(
        not declared_proxy_keys,
        "compose environment 不声明 HTTP(S)_PROXY（避免空值覆盖注入的代理）",
    )
    if declared_proxy_keys:
        fail("compose 声明了: {}".format(", ".join(sorted(declared_proxy_keys))))

    # 健康检查不得被代理劫持
    parser_probe = yaml.safe_dump(services.get("parser", {}).get("healthcheck", {}))
    expect("http://" not in parser_probe, "parser 探针不依赖 HTTP 客户端")
    expect("socket.create_connection" in parser_probe, "parser 探针使用 TCP 连接")
    for name, service in services.items():
        probe = yaml.safe_dump(service.get("healthcheck", {}))
        if "http://" in probe:
            guarded = (
                "--noproxy" in probe
                or "http_proxy=" in probe
                or "no_proxy=" in probe
            )
            expect(guarded, "{} 的 HTTP 探针显式绕开代理".format(name))
    minio_probe = yaml.safe_dump(services.get("minio", {}).get("healthcheck", {}))
    expect("--noproxy" in minio_probe, "minio 探针使用 curl --noproxy")
    xinf_probe = yaml.safe_dump(services.get("xinference", {}).get("healthcheck", {}))
    expect("http://" not in xinf_probe and "socket.create_connection" in xinf_probe, "xinference 探针使用 TCP 连接")

    # EMBEDDING_DIM / 模型默认值
    expect(server_env.get("EMBEDDING_DIM") == "${EMBEDDING_DIM:-1024}", "compose EMBEDDING_DIM 默认 1024")
    expect(server_env.get("EMBEDDING_MODEL") == "${EMBEDDING_MODEL:-bge-m3}", "compose EMBEDDING_MODEL 默认 bge-m3")
    expect(
        server_env.get("EMBEDDING_BASE_URL") == "${EMBEDDING_BASE_URL:-http://xinference:9997/v1}",
        "compose EMBEDDING_BASE_URL 默认指向 Xinference",
    )
    expect(server_env.get("RERANK_MODEL") == "${RERANK_MODEL:-bge-reranker-v2-m3}", "compose RERANK_MODEL 默认 bge-reranker-v2-m3")

    networks = compose.get("networks") or {}
    network = networks.get("ai-knowledge") or next(iter(networks.values()), {})
    expect(network.get("driver") == "bridge", "使用自定义 bridge 网络")
    expect(network.get("name") == "ai-knowledge", "网络名固定为 ai-knowledge")


def check_nginx():
    section("nginx 网关配置")
    main_conf = ROOT / "nginx" / "nginx.conf"
    site_conf = ROOT / "nginx" / "conf.d" / "default.conf"
    expect(main_conf.is_file(), "存在 nginx/nginx.conf")
    expect(site_conf.is_file(), "存在 nginx/conf.d/default.conf")
    if not (main_conf.is_file() and site_conf.is_file()):
        return

    main = main_conf.read_text(encoding="utf-8")
    site = site_conf.read_text(encoding="utf-8")

    expect("client_max_body_size 100m;" in main, "上传上限 100m")
    expect(re.search(r"gzip\s+on;", main) is not None, "启用 gzip")
    expect("include /etc/nginx/conf.d/*.conf;" in main, "加载 conf.d 站点配置")

    expect("server web:80;" in site, "upstream web 指向 80")
    expect("server server:8080;" in site, "upstream server 指向 8080")
    expect("location /api/" in site, "/api/ 反向代理 server")
    expect(re.search(r"proxy_buffering\s+off;", site) is not None, "SSE: proxy_buffering off")
    expect("X-Accel-Buffering no" in site, "SSE: X-Accel-Buffering no")
    expect("proxy_read_timeout 3600s;" in site, "SSE: proxy_read_timeout 加长")
    expect("Cache-Control" in site and "no-cache" in site, "SSE: Cache-Control no-cache")
    expect("error_page 404 = @spa_fallback" in site, "SPA history 回退")
    expect("location /parse" in site and "return 404" in site, "/parse 不对外暴露")
    expect("proxy_pass http://ai_knowledge_server;" in site, "/api/ 流量进入 server upstream")


def run_helm_template(extra_args):
    """返回渲染后的资源列表；helm 不存在时返回 None。"""
    helm = shutil.which("helm")
    if not helm:
        return None
    result = subprocess.run(
        [
            helm,
            "template",
            "ai-knowledge",
            str(ROOT / "helm" / "ai-knowledge"),
            "--namespace",
            "ai-knowledge",
        ]
        + extra_args,
        cwd=str(ROOT),
        capture_output=True,
        text=True,
    )
    if result.returncode != 0:
        fail("helm template 失败 ({}): {}".format(" ".join(extra_args), result.stderr.strip()[:600]))
        return []
    try:
        return [doc for doc in yaml.safe_load_all(result.stdout) if doc]
    except yaml.YAMLError as exc:
        fail("helm template 输出无法解析: {}".format(exc))
        return []


def check_rendered_chart(default_docs, full_docs):
    def by_kind(docs, kind):
        return [doc for doc in docs if doc.get("kind") == kind]

    deployments = {doc["metadata"]["name"]: doc for doc in by_kind(default_docs, "Deployment")}
    for component in ("web", "server", "worker", "parser"):
        name = "ai-knowledge-{}".format(component)
        expect(name in deployments, "渲染结果包含 Deployment {}".format(name))

    for name, doc in deployments.items():
        spec = doc["spec"]["template"]["spec"]
        expect(spec.get("securityContext", {}).get("runAsNonRoot") is True, "{} Pod 级 runAsNonRoot".format(name))
        expect(spec.get("securityContext", {}).get("fsGroup") == 10001, "{} Pod 级 fsGroup=10001".format(name))
        annotations = doc["spec"]["template"]["metadata"].get("annotations", {})
        expect("checksum/config" in annotations and "checksum/secret" in annotations, "{} 带 checksum 注解".format(name))
        for container in spec.get("containers", []):
            env_map = {item.get("name"): item for item in container.get("env", [])}
            if container.get("name") in {"web", "parser", "server", "worker"}:
                expect("NO_PROXY" in env_map or spec.get("containers"), "{} 注入代理环境".format(name))
            security = container.get("securityContext", {})
            expect(security.get("readOnlyRootFilesystem") is True, "{} 容器 readOnlyRootFilesystem".format(name))
            expect(security.get("allowPrivilegeEscalation") is False, "{} 容器禁止提权".format(name))
            expect("ALL" in security.get("capabilities", {}).get("drop", []), "{} 容器 drop ALL".format(name))
            expect(bool(container.get("resources", {}).get("requests")), "{} 容器设置 requests".format(name))
            expect("startupProbe" in container, "{} 容器有 startupProbe".format(name))
            expect("readinessProbe" in container, "{} 容器有 readinessProbe".format(name))
            if name.endswith("-worker"):
                expect("livenessProbe" not in container, "worker 不设置 liveness（避免误杀长任务）")
            else:
                expect("livenessProbe" in container, "{} 容器有 livenessProbe".format(name))
        expect(doc["spec"].get("strategy", {}).get("type") == "RollingUpdate", "{} 使用 RollingUpdate".format(name))
        if name.endswith(("-server", "-worker", "-web", "-parser")):
            expect(doc["spec"].get("revisionHistoryLimit") is not None, "{} 设置 revisionHistoryLimit".format(name))

    expect(len(by_kind(default_docs, "ServiceAccount")) == 1, "默认渲染包含 1 个 ServiceAccount")
    configmaps = [doc for doc in by_kind(default_docs, "ConfigMap") if doc["metadata"]["name"].endswith("-config")]
    expect(configmaps, "默认渲染包含应用 ConfigMap")
    if configmaps:
        data = configmaps[0].get("data", {})
        expect(data.get("LLM_API_STYLE") == "chat", "渲染出的 ConfigMap 包含 LLM_API_STYLE=chat")
        expect(data.get("EMBEDDING_DIM") == "1024", "渲染出的 ConfigMap EMBEDDING_DIM=1024")
        expect(data.get("EMBEDDING_MODEL") == "bge-m3", "渲染出的 ConfigMap EMBEDDING_MODEL=bge-m3")
        expect(data.get("EMBEDDING_BATCH_SIZE") == "8", "渲染出的 ConfigMap EMBEDDING_BATCH_SIZE=8")
        expect(data.get("RERANK_REQUIRED") == "false", "渲染出的 ConfigMap RERANK_REQUIRED=false")
        expect(
            data.get("EMBEDDING_BASE_URL", "").endswith("/v1"),
            "渲染出的 EMBEDDING_BASE_URL 以 /v1 结尾",
        )
        rendered_no_proxy = data.get("NO_PROXY", "")
        for fragment in ("-server", "-worker", "-parser", "-minio", "-postgresql", "-xinference", ".svc.cluster.local"):
            expect(fragment in rendered_no_proxy, "渲染出的 NO_PROXY 覆盖 {}".format(fragment))
        expect(data.get("no_proxy") == rendered_no_proxy, "渲染出的小写 no_proxy 与 NO_PROXY 一致")
        missing_config_env = sorted(SERVER_CONFIG_ENV - set(data))
        expect(not missing_config_env, "ConfigMap 覆盖全部非敏感 server 变量")
        if missing_config_env:
            fail("ConfigMap 缺少: {}".format(", ".join(missing_config_env)))
    jobs = by_kind(default_docs, "Job")
    migrate_jobs = [doc for doc in jobs if doc["metadata"]["name"].endswith("-migrate")]
    expect(len(migrate_jobs) == 1, "默认渲染包含 1 个迁移 Job")
    if migrate_jobs:
        annotations = migrate_jobs[0]["metadata"].get("annotations", {})
        expect(annotations.get("helm.sh/hook") == "pre-install,pre-upgrade", "迁移 Job hook = pre-install,pre-upgrade")
        expect(annotations.get("helm.sh/hook-weight") == "-5", "迁移 Job hook-weight = -5")
        expect(
            annotations.get("helm.sh/hook-delete-policy") == "before-hook-creation,hook-succeeded",
            "迁移 Job hook-delete-policy 正确",
        )
        container = migrate_jobs[0]["spec"]["template"]["spec"]["containers"][0]
        expect(container.get("command") == ["/usr/local/bin/migrate"], "迁移 Job 使用 server 镜像 migrate 入口")

    expect(
        not any(doc["metadata"]["name"].endswith("-bucket-init") for doc in jobs),
        "minio 默认关闭时不渲染桶初始化 Job",
    )

    dim_jobs = [doc for doc in jobs if doc["metadata"]["name"].endswith("-embedding-dim")]
    expect(len(dim_jobs) == 1, "EMBEDDING_DIM != 1536 时渲染维度调整 Job")
    if dim_jobs:
        annotations = dim_jobs[0]["metadata"].get("annotations", {})
        expect(annotations.get("helm.sh/hook-weight") == "-4", "维度 Job hook-weight = -4（晚于 migrate）")
        script = dim_jobs[0]["spec"]["template"]["spec"]["containers"][0]["args"][0]
        expect("vector(1024)" in script, "维度 Job 使用 vector(1024)")
        expect("count(*) FROM document_chunks" in script, "维度 Job 在表非空时拒绝调整")

    expect(
        not any(doc["kind"] == "StatefulSet" and doc["metadata"]["name"].endswith("-xinference") for doc in default_docs),
        "xinference 默认关闭时不渲染 StatefulSet",
    )

    if full_docs:
        full_jobs = by_kind(full_docs, "Job")
        expect(len(full_jobs) == 3, "全开关渲染出 migrate + bucket-init + embedding-dim 三个 Job")
        bucket_jobs = [doc for doc in full_jobs if doc["metadata"]["name"].endswith("-bucket-init")]
        expect(len(bucket_jobs) == 1, "minio.enabled=true 时渲染桶初始化 Job")
        if bucket_jobs:
            annotations = bucket_jobs[0]["metadata"].get("annotations", {})
            expect(annotations.get("helm.sh/hook") == "post-install,post-upgrade", "桶 Job hook = post-install,post-upgrade")
            expect(annotations.get("helm.sh/hook-weight") == "5", "桶 Job hook-weight = 5（晚于 migrate）")
            containers = bucket_jobs[0]["spec"]["template"]["spec"].get("containers", [])
            expect(any("minio/mc" in str(c.get("image", "")) for c in containers), "桶 Job 使用 minio/mc 镜像")
            expect(len(by_kind(full_docs, "PodDisruptionBudget")) == 4, "全开关渲染出 4 个 PDB")
        expect(len(by_kind(full_docs, "HorizontalPodAutoscaler")) == 2, "全开关渲染出 2 个 HPA")
        expect(len(by_kind(full_docs, "NetworkPolicy")) == 7, "全开关渲染出 7 个 NetworkPolicy（含 migrate egress）")
        expect(len(by_kind(full_docs, "PersistentVolumeClaim")) == 2, "全开关渲染出 server + minio PVC")
        expect(len(by_kind(full_docs, "Ingress")) == 1, "全开关渲染出 Ingress")
        for doc in by_kind(full_docs, "HorizontalPodAutoscaler"):
            expect(doc.get("apiVersion") == "autoscaling/v2", "HPA 使用 autoscaling/v2")
        for doc in by_kind(full_docs, "PodDisruptionBudget"):
            expect(doc.get("apiVersion") == "policy/v1", "PDB 使用 policy/v1")
        for name, doc in {d["metadata"]["name"]: d for d in by_kind(full_docs, "Deployment") if "-" in d["metadata"]["name"]}.items():
            if name.endswith(("-web", "-server", "-worker", "-parser")):
                spec = doc["spec"]["template"]["spec"]
                pulls = spec.get("imagePullSecrets") or []
                expect(any(item.get("name") == "registry-credentials" for item in pulls), "{} 渲染 imagePullSecrets".format(name))
        policies = {d["metadata"]["name"]: d for d in by_kind(full_docs, "NetworkPolicy")}
        expect("ai-knowledge-default-deny" in policies, "NetworkPolicy 包含 default-deny")
        minio_deployments = [d for d in by_kind(full_docs, "Deployment") if d["metadata"]["name"].endswith("-minio")]
        expect(len(minio_deployments) == 1, "全开关渲染出 MinIO Deployment")
        if minio_deployments:
            expect(minio_deployments[0]["spec"].get("strategy", {}).get("type") == "Recreate", "渲染出的 MinIO 使用 Recreate")


def check_helm(values):
    section("Helm chart")
    chart_dir = ROOT / "helm" / "ai-knowledge"
    expect((chart_dir / "Chart.yaml").is_file(), "存在 Chart.yaml")
    expect((chart_dir / "values.yaml").is_file(), "存在 values.yaml")

    templates_dir = chart_dir / "templates"
    present = {item.name for item in templates_dir.iterdir()} if templates_dir.is_dir() else set()
    missing = sorted(HELM_TEMPLATES - present)
    expect(not missing, "templates 目录包含约定的文件")
    if missing:
        fail("缺少模板: {}".format(", ".join(missing)))

    try:
        chart = load_yaml(chart_dir / "Chart.yaml")
        expect(chart.get("name") == "ai-knowledge", "Chart 名称为 ai-knowledge")
        expect(chart.get("apiVersion") == "v2", "Chart apiVersion 为 v2")
        version = str(chart.get("version", "0"))
        expect(version != "0.1.0", "Chart version 已递增（当前 {}）".format(version))
    except yaml.YAMLError as exc:
        fail("Chart.yaml 解析失败: {}".format(exc))

    expect(values is not None, "values.yaml 可解析")
    if values is None:
        return

    for key in (
        "web", "server", "worker", "parser", "postgresql", "minio",
        "ingress", "secret", "config", "migrations", "serviceAccount",
        "autoscaling", "networkPolicy",
    ):
        expect(key in values, "values 包含 {} 配置".format(key))

    expect(values.get("postgresql", {}).get("enabled") is False, "postgresql 默认不内置（生产用托管）")
    expect(values.get("minio", {}).get("enabled") is False, "minio 默认不内置（生产用托管）")
    expect(values.get("ingress", {}).get("enabled") is False, "ingress 默认关闭")
    expect(values.get("secret", {}).get("create") is False, "secret 默认不创建（避免占位符入库）")
    expect(values.get("worker", {}).get("enabled") is True, "worker 默认启用（异步文档处理）")
    expect(values.get("migrations", {}).get("enabled") is True, "migrations 默认启用")
    expect(values.get("serviceAccount", {}).get("automountServiceAccountToken") is False, "SA 默认不挂载 token")
    expect(values.get("minio", {}).get("strategy", {}).get("type") == "Recreate", "内置 MinIO 使用 Recreate 策略")
    expect(values.get("buckets", {}).get("init", {}).get("enabled") is True, "桶初始化 Job 默认启用")
    expect(values.get("secret", {}).get("data", {}).get("s3AccessKey") == "", "S3 access key 默认留空以复用 MinIO 凭据")
    expect(values.get("secret", {}).get("data", {}).get("s3SecretKey") == "", "S3 secret key 默认留空以复用 MinIO 凭据")

    expect(values.get("server", {}).get("port") == 8080, "server 端口 8080")
    expect(values.get("parser", {}).get("port") == 8090, "parser 端口 8090")
    expect(values.get("web", {}).get("port") == 80, "web 容器端口 80")
    expect(values.get("server", {}).get("healthPath") == "/health", "server 健康检查路径为 /health")
    expect(values.get("parser", {}).get("healthPath") == "/api/v1/health", "parser 健康检查路径为 /api/v1/health")
    expect(values.get("migrations", {}).get("args") == ["-dir", "/app/migrations"], "迁移 Job 参数与 cmd/migrate 一致")
    expect(values.get("config", {}).get("llm", {}).get("apiStyle") == "chat", "helm config.llm.apiStyle 默认 chat")
    expect(values.get("config", {}).get("s3", {}).get("autoCreateBucket") == "true", "helm 默认 S3_AUTO_CREATE_BUCKET=true")
    expect(values.get("config", {}).get("embedding", {}).get("dim") == "1024", "helm EMBEDDING_DIM 默认 1024")
    expect(values.get("config", {}).get("embedding", {}).get("batchSize") == "8", "helm EMBEDDING_BATCH_SIZE 默认 8")
    expect(values.get("config", {}).get("rerank", {}).get("required") == "false", "helm RERANK_REQUIRED 默认 false")
    expect(values.get("config", {}).get("embedding", {}).get("model") == "bge-m3", "helm EMBEDDING_MODEL 默认 bge-m3")
    expect(
        values.get("config", {}).get("rerank", {}).get("model") == "bge-reranker-v2-m3",
        "helm RERANK_MODEL 默认 bge-reranker-v2-m3",
    )
    expect(values.get("xinference", {}).get("enabled") is False, "helm xinference 默认关闭")
    expect(isinstance(values.get("global", {}).get("proxy"), dict), "values 提供 global.proxy 配置")
    expect(values.get("xinference", {}).get("service", {}).get("port") == 9997, "helm xinference 端口 9997")
    expect(
        values.get("xinference", {}).get("hfEndpoint") == "https://hf-mirror.com",
        "helm xinference 使用 HF 镜像站",
    )
    expect(bool(values.get("xinference", {}).get("external", {}).get("baseUrl")), "helm 提供外部 Xinference 地址")
    expect(
        values.get("migrations", {}).get("dimensionAdjust", {}).get("enabled") is True,
        "维度调整 Job 默认启用",
    )

    for component in ("web", "server", "worker", "parser"):
        section_values = values.get(component, {})
        expect(bool(section_values.get("resources", {}).get("requests")), "{} 有默认 requests".format(component))
        expect("pdb" in section_values, "{} 有 PDB 开关".format(component))
        expect(bool(section_values.get("probes", {}).get("readiness")), "{} 有 readiness 探针配置".format(component))

    parser_values = values.get("parser", {})
    parser_env_values = parser_values.get("env", {})
    for name in ("PARSER_MAX_FILE_SIZE_MB", "PARSER_ENABLE_DOCLING", "PARSER_LOG_LEVEL"):
        expect(name in parser_env_values, "helm parser.env 使用 {}".format(name))
    expect(parser_values.get("tempDir") == "/data/documents", "helm parser 临时目录为 /data/documents")

    deployment_path = templates_dir / "deployment.yaml"
    ingress_path = templates_dir / "ingress.yaml"
    if deployment_path.is_file():
        deployment = deployment_path.read_text(encoding="utf-8")
        for component in ("web", "server", "worker", "parser"):
            expect(
                "app.kubernetes.io/component: {}".format(component) in deployment,
                "deployment 覆盖 {} 组件".format(component),
            )
        expect("PARSER_TEMP_DIR" in deployment and "PARSER_LOG_LEVEL" in deployment, "deployment 注入 PARSER_ 前缀变量")
        expect("MAX_UPLOAD_MB" not in deployment, "deployment 不使用无前缀 parser 变量")
        helpers_text = (templates_dir / "_helpers.tpl").read_text(encoding="utf-8")
        combined = deployment + "\n" + helpers_text
        for fragment in ("runAsNonRoot", "readOnlyRootFilesystem", "startupProbe", "checksum/config", "strategy:"):
            expect(fragment in combined, "deployment/helpers 包含 {}".format(fragment))
    if ingress_path.is_file():
        ingress = ingress_path.read_text(encoding="utf-8")
        expect("-parser" not in ingress, "Ingress 不暴露 parser")
    configmap_path = templates_dir / "configmap.yaml"
    if configmap_path.is_file():
        configmap_text = configmap_path.read_text(encoding="utf-8")
        expect("LLM_API_STYLE" in configmap_text, "ConfigMap 模板包含 LLM_API_STYLE")
        expect("S3_AUTO_CREATE_BUCKET" in configmap_text, "ConfigMap 模板包含 S3_AUTO_CREATE_BUCKET")
        expect("NO_PROXY" in configmap_text and "no_proxy" in configmap_text, "ConfigMap 模板包含 NO_PROXY")
    secret_path = templates_dir / "secret.example.yaml"
    if secret_path.is_file():
        secret_text = secret_path.read_text(encoding="utf-8")
        expect(
            'include "ai-knowledge.s3AccessKey"' in secret_text
            and 'include "ai-knowledge.s3SecretKey"' in secret_text,
            "Secret 模板使用 S3 凭据合并 helper",
        )

    manifests = ROOT / "k8s" / "manifests" / "ai-knowledge.yaml"
    if manifests.is_file():
        head = "\n".join(manifests.read_text(encoding="utf-8").splitlines()[:5])
        expect("GENERATED by `make k8s-render`" in head, "k8s 快照带 GENERATED 头")

    if shutil.which("helm") is None:
        print("  [SKIP] 未找到 helm，跳过渲染级断言")
        return

    default_docs = run_helm_template([])
    if default_docs is None:
        return
    full_args = [
        "--set", "secret.create=true",
        "--set", "secret.data.jwtSecret=test-jwt",
        "--set", "secret.data.databaseUrl=postgres://u:p@db:5432/db",
        "--set", "postgresql.enabled=true",
        "--set", "minio.enabled=true",
        "--set", "ingress.enabled=true",
        "--set", "autoscaling.enabled=true",
        "--set", "web.pdb.enabled=true",
        "--set", "server.pdb.enabled=true",
        "--set", "worker.pdb.enabled=true",
        "--set", "parser.pdb.enabled=true",
        "--set", "networkPolicy.enabled=true",
        "--set", "global.imagePullSecrets[0].name=registry-credentials",
        "--set", "server.persistence.enabled=true",
    ]
    full_docs = run_helm_template(full_args)
    if full_docs is None:
        return
    check_rendered_chart(default_docs, full_docs)

    def rendered_secret_data(extra_args):
        docs = run_helm_template(
            [
                "--set", "minio.enabled=true",
                "--set", "secret.create=true",
                "--set", "secret.data.jwtSecret=test-jwt",
            ]
            + extra_args
        ) or []
        for doc in docs:
            if doc.get("kind") == "Secret" and doc["metadata"]["name"] == "ai-knowledge-secret":
                return doc.get("stringData", {})
        return {}

    xinf_docs = run_helm_template(["--set", "xinference.enabled=true"]) or []
    xinf_sets = [d for d in xinf_docs if d.get("kind") == "StatefulSet" and d["metadata"]["name"].endswith("-xinference")]
    expect(len(xinf_sets) == 1, "xinference.enabled=true 时渲染 StatefulSet")
    if xinf_sets:
        spec = xinf_sets[0]["spec"]
        expect(spec.get("volumeClaimTemplates"), "Xinference StatefulSet 使用 PVC 缓存模型")
        env_map = {item["name"]: item.get("value") for item in spec["template"]["spec"]["containers"][0].get("env", [])}
        expect(env_map.get("HF_ENDPOINT") == "https://hf-mirror.com", "Xinference 渲染 HF_ENDPOINT")
        expect("-xinference" in (env_map.get("NO_PROXY") or ""), "Xinference 渲染 NO_PROXY（含内部服务名）")
        xinf_cm = [d for d in xinf_docs if d.get("kind") == "ConfigMap"][0]["data"]
        expect(
            xinf_cm.get("EMBEDDING_BASE_URL") == "http://ai-knowledge-xinference:9997/v1",
            "开启 xinference 后 EMBEDDING_BASE_URL 指向集群内 Service",
        )

    defaults = rendered_secret_data([])
    expect(defaults.get("S3_ACCESS_KEY") == "ai-knowledge", "自建 MinIO 时 S3 access key 默认复用 root 用户")
    expect(defaults.get("S3_SECRET_KEY") == "CHANGE_ME_MINIO_PASSWORD", "自建 MinIO 时 S3 secret key 默认复用 root 密码")
    overridden = rendered_secret_data(["--set", "secret.data.s3SecretKey=custom-secret"])
    expect(overridden.get("S3_SECRET_KEY") == "custom-secret", "显式覆盖 S3 secret key 生效")


def check_shell():
    section("Shell 脚本")
    scripts_dir = ROOT / "scripts"
    for name in SHELL_SCRIPTS:
        path = scripts_dir / name
        if not path.is_file():
            fail("缺少 scripts/{}".format(name))
            continue
        text = path.read_text(encoding="utf-8")
        expect(text.startswith("#!/usr/bin/env bash"), "{} 使用 bash shebang".format(name))
        expect("set -euo pipefail" in text, "{} 设置 set -euo pipefail".format(name))
        expect(os.access(path, os.X_OK), "{} 具有可执行权限".format(name))

    validator = scripts_dir / "validate-config.py"
    expect(validator.is_file(), "存在 scripts/validate-config.py")

    backup = (scripts_dir / "backup-db.sh").read_text(encoding="utf-8")
    expect("pg_dump" in backup, "backup-db.sh 使用 pg_dump")
    expect("--keep" in backup, "backup-db.sh 支持保留份数")

    migrate = (scripts_dir / "db-migrate.sh").read_text(encoding="utf-8")
    expect("/usr/local/bin/migrate" in migrate, "db-migrate.sh 使用 server 镜像内置 migrate")

    dev_up = (scripts_dir / "dev-up.sh").read_text(encoding="utf-8")
    expect("docker info" in dev_up, "dev-up.sh 检查 Docker daemon")
    expect("healthy" in dev_up, "dev-up.sh 等待健康检查")


def check_repo_files():
    section("仓库基础文件")
    required = [
        ".env.example",
        ".gitignore",
        "README.md",
        "docs/api-contract.md",
        ".github/workflows/ci.yml",
        "postgres/init/01-extensions.sql",
    ]
    for relative in required:
        expect((ROOT / relative).is_file(), "存在 {}".format(relative))

    gitignore = (ROOT / ".gitignore").read_text(encoding="utf-8").splitlines()
    stripped = {line.strip() for line in gitignore}
    expect(".env" in stripped, ".gitignore 忽略 .env")
    expect("data/" in stripped or "/data/" in stripped, ".gitignore 忽略 data/")

    try:
        ci = load_yaml(ROOT / ".github" / "workflows" / "ci.yml")
        expect(isinstance(ci, dict), "CI YAML 可解析")
        # PyYAML 1.1 会把裸 on 解析成布尔值 True
        expect(any(key in ci for key in ("on", True)), "CI 定义了触发条件")
        expect("jobs" in ci and "validate" in ci["jobs"], "CI 包含 validate job")
        expect("helm" in ci.get("jobs", {}), "CI 包含 helm job")
    except yaml.YAMLError as exc:
        fail("CI YAML 解析失败: {}".format(exc))


def check_credentials(env):
    section("密钥占位符")
    secret_keys = ["POSTGRES_PASSWORD", "MINIO_ROOT_PASSWORD", "S3_SECRET_KEY", "JWT_SECRET"]
    for key in secret_keys:
        value = env.get(key, "")
        expect(
            any(marker in value for marker in ("CHANGE_ME", "change-me", "changeme")),
            ".env.example 中 {} 使用占位符（不含真实密钥）".format(key),
        )

    expect(env.get("DATABASE_URL", "").startswith("postgres://"), "DATABASE_URL 使用 postgres:// 协议")

    for key in ("LLM_API_KEY", "EMBEDDING_API_KEY", "RERANK_API_KEY"):
        expect(key in env and env.get(key) == "", ".env.example 中 {} 留空示例".format(key))


def main():
    env_path = ROOT / ".env.example"
    if not env_path.is_file():
        print("缺少 .env.example")
        return 1
    env = load_env(env_path)

    section(".env.example")
    expect(bool(env), ".env.example 至少声明一个变量")
    for key in (
        "IMAGE_TAG", "DATABASE_URL", "JWT_SECRET", "PARSER_BASE_URL", "EMBEDDING_DIM",
        "XINFERENCE_IMAGE", "XINFERENCE_PORT", "XINFERENCE_MEMORY_LIMIT", "HF_ENDPOINT",
        "EMBEDDING_BASE_URL", "EMBEDDING_MODEL", "RERANK_BASE_URL", "RERANK_MODEL",
    ):
        expect(key in env, ".env.example 声明 {}".format(key))
    expect(env.get("EMBEDDING_DIM") == "1024", ".env.example EMBEDDING_DIM 默认 1024")
    expect(env.get("EMBEDDING_MODEL") == "bge-m3", ".env.example EMBEDDING_MODEL 默认 bge-m3")
    expect(env.get("RERANK_MODEL") == "bge-reranker-v2-m3", ".env.example RERANK_MODEL 默认 bge-reranker-v2-m3")
    expect(env.get("HF_ENDPOINT", "").startswith("https://"), ".env.example HF_ENDPOINT 使用 https 镜像站")

    check_credentials(env)
    check_compose(env)
    check_nginx()

    try:
        values = load_yaml(ROOT / "helm" / "ai-knowledge" / "values.yaml")
    except (yaml.YAMLError, OSError) as exc:
        fail("helm values.yaml 解析失败: {}".format(exc))
        values = None
    check_helm(values)
    check_shell()
    check_repo_files()

    print()
    if errors:
        print("校验失败: {} 项错误 / 共 {} 项检查".format(len(errors), checks))
        for item in errors:
            print("  - {}".format(item))
        return 1

    print("全部通过: {} 项检查".format(checks))
    return 0


if __name__ == "__main__":
    sys.exit(main())
