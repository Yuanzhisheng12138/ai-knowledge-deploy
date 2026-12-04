{{/*
基础名称与标签
*/}}
{{- define "ai-knowledge.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "ai-knowledge.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "ai-knowledge.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "ai-knowledge.labels" -}}
helm.sh/chart: {{ include "ai-knowledge.chart" . }}
{{ include "ai-knowledge.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- end }}

{{- define "ai-knowledge.selectorLabels" -}}
app.kubernetes.io/name: {{ include "ai-knowledge.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
镜像地址：支持 global.imageRegistry 前缀与组件级 tag 覆盖
用法：include "ai-knowledge.image" (dict "root" . "repository" .Values.web.image.repository "tag" .Values.web.image.tag)
*/}}
{{- define "ai-knowledge.image" -}}
{{- $tag := .tag | default .root.Values.image.tag | default .root.Chart.AppVersion -}}
{{- if .root.Values.global.imageRegistry -}}
{{- printf "%s/%s:%s" (trimSuffix "/" .root.Values.global.imageRegistry) .repository $tag -}}
{{- else -}}
{{- printf "%s:%s" .repository $tag -}}
{{- end -}}
{{- end }}

{{/*
应用使用的 Secret 名称：
  - secret.existingSecret 优先
  - 否则使用 <fullname>-secret（由 chart 创建或由运维手动创建）
*/}}
{{- define "ai-knowledge.secretName" -}}
{{- if .Values.secret.existingSecret -}}
{{- .Values.secret.existingSecret -}}
{{- else -}}
{{- printf "%s-secret" (include "ai-knowledge.fullname" .) -}}
{{- end -}}
{{- end }}

{{/*
DATABASE_URL：
  - 显式配置优先
  - 启用内置 postgresql 时拼出集群内连接串
  - 否则给出外部占位串（部署前必须替换）
*/}}
{{- define "ai-knowledge.databaseUrl" -}}
{{- if .Values.secret.data.databaseUrl -}}
{{- .Values.secret.data.databaseUrl -}}
{{- else if .Values.postgresql.enabled -}}
{{- printf "postgres://%s:%s@%s-postgresql:%v/%s?sslmode=disable" .Values.postgresql.auth.username .Values.postgresql.auth.password (include "ai-knowledge.fullname" .) .Values.postgresql.service.port .Values.postgresql.auth.database -}}
{{- else -}}
{{- printf "postgres://%s:%s@postgres.example.internal:5432/%s?sslmode=disable" .Values.postgresql.auth.username .Values.postgresql.auth.password .Values.postgresql.auth.database -}}
{{- end -}}
{{- end }}

{{/*
S3 端点：内置 MinIO 时指向集群内 Service，否则使用外部地址
*/}}
{{- define "ai-knowledge.s3Endpoint" -}}
{{- if .Values.minio.enabled -}}
{{- printf "http://%s-minio:%v" (include "ai-knowledge.fullname" .) .Values.minio.service.apiPort -}}
{{- else -}}
{{- .Values.minio.external.endpoint -}}
{{- end -}}
{{- end }}

{{/*
parser 内网地址：只供 server 调用，不通过 Ingress 暴露
*/}}
{{- define "ai-knowledge.parserBaseUrl" -}}
{{- printf "http://%s-parser:%v" (include "ai-knowledge.fullname" .) .Values.parser.port -}}
{{- end }}

{{/*
ServiceAccount 名称
*/}}
{{- define "ai-knowledge.serviceAccountName" -}}
{{- if .Values.serviceAccount.create -}}
{{- default (include "ai-knowledge.fullname" .) .Values.serviceAccount.name -}}
{{- else -}}
{{- default "default" .Values.serviceAccount.name -}}
{{- end -}}
{{- end }}

{{/*
Pod 注解：ConfigMap/Secret 内容变化时触发滚动更新
*/}}
{{- define "ai-knowledge.podAnnotations" -}}
checksum/config: {{ include (print $.Template.BasePath "/configmap.yaml") . | sha256sum }}
checksum/secret: {{ include (print $.Template.BasePath "/secret.example.yaml") . | sha256sum }}
{{- end }}

{{/*
私有仓库拉取凭据
*/}}
{{- define "ai-knowledge.imagePullSecrets" -}}
{{- with .Values.global.imagePullSecrets }}
imagePullSecrets:
{{- toYaml . | nindent 2 }}
{{- end }}
{{- end }}

{{/*
Pod 级安全上下文
*/}}
{{- define "ai-knowledge.podSecurityContext" -}}
securityContext:
  runAsNonRoot: true
  runAsUser: 10001
  runAsGroup: 10001
  fsGroup: 10001
  seccompProfile:
    type: RuntimeDefault
{{- end }}

{{/*
容器级安全上下文；通过 addCapabilities 追加能力（web 的 80 端口需要 NET_BIND_SERVICE）
用法：include "ai-knowledge.containerSecurityContext" (dict "addCapabilities" (list "NET_BIND_SERVICE"))
*/}}
{{- define "ai-knowledge.containerSecurityContext" -}}
securityContext:
  allowPrivilegeEscalation: false
  readOnlyRootFilesystem: true
  capabilities:
    drop:
      - ALL
    {{- with .addCapabilities }}
    add:
      {{- toYaml . | nindent 6 }}
    {{- end }}
{{- end }}

{{/*
topologySpreadConstraints 预设
用法：include "ai-knowledge.topologySpreadConstraints" (dict "root" . "component" "server")
*/}}
{{- define "ai-knowledge.topologySpreadConstraints" -}}
{{- $root := .root -}}
{{- with $root.Values.global.topologySpread }}
{{- if .enabled }}
topologySpreadConstraints:
  - maxSkew: {{ .maxSkew }}
    topologyKey: {{ .topologyKey }}
    whenUnsatisfiable: {{ .whenUnsatisfiable }}
    labelSelector:
      matchLabels:
        {{- include "ai-knowledge.selectorLabels" $root | nindent 8 }}
        app.kubernetes.io/component: {{ $.component }}
{{- end }}
{{- end }}
{{- end }}

{{/*
affinity：组件自定义 affinity + 可选的同组件反亲和预设
用法：include "ai-knowledge.affinity" (dict "root" . "component" "server" "affinity" .Values.server.affinity)
*/}}
{{- define "ai-knowledge.affinity" -}}
{{- $root := .root -}}
{{- $component := .component -}}
{{- $custom := .affinity -}}
{{- $anti := $root.Values.global.podAntiAffinity -}}
{{- if or $custom $anti.enabled }}
affinity:
  {{- with $custom }}
  {{- toYaml . | nindent 2 }}
  {{- end }}
  {{- if $anti.enabled }}
  podAntiAffinity:
    {{- if eq $anti.type "hard" }}
    requiredDuringSchedulingIgnoredDuringExecution:
      - labelSelector:
          matchLabels:
            {{- include "ai-knowledge.selectorLabels" $root | nindent 12 }}
            app.kubernetes.io/component: {{ $component }}
        topologyKey: kubernetes.io/hostname
    {{- else }}
    preferredDuringSchedulingIgnoredDuringExecution:
      - weight: 100
        podAffinityTerm:
          labelSelector:
            matchLabels:
              {{- include "ai-knowledge.selectorLabels" $root | nindent 14 }}
              app.kubernetes.io/component: {{ $component }}
          topologyKey: kubernetes.io/hostname
    {{- end }}
  {{- end }}
{{- end }}
{{- end }}

{{/*
S3 凭据：显式配置优先；自建 MinIO 时默认复用 root 账号，避免默认值不一致导致 403。
*/}}
{{- define "ai-knowledge.s3AccessKey" -}}
{{- $fallback := "CHANGE_ME_S3_ACCESS_KEY" -}}
{{- if .Values.minio.enabled -}}
{{- $fallback = .Values.minio.auth.rootUser -}}
{{- end -}}
{{- default $fallback .Values.secret.data.s3AccessKey -}}
{{- end }}

{{- define "ai-knowledge.s3SecretKey" -}}
{{- $fallback := "CHANGE_ME_S3_SECRET_KEY" -}}
{{- if .Values.minio.enabled -}}
{{- $fallback = .Values.minio.auth.rootPassword -}}
{{- end -}}
{{- default $fallback .Values.secret.data.s3SecretKey -}}
{{- end }}

{{/*
内置 MinIO 的 root 凭据 Secret 名称
*/}}
{{- define "ai-knowledge.minioSecretName" -}}
{{- .Values.minio.auth.existingSecret | default (printf "%s-minio" (include "ai-knowledge.fullname" .)) -}}
{{- end }}

{{/*
Embedding base URL：
  - config.embedding.baseUrl 显式配置优先
  - 否则自建 Xinference 时指向集群内 Service
  - 否则使用 xinference.external.baseUrl
*/}}
{{- define "ai-knowledge.embeddingBaseUrl" -}}
{{- if .Values.config.embedding.baseUrl -}}
{{- .Values.config.embedding.baseUrl -}}
{{- else if .Values.xinference.enabled -}}
{{- printf "http://%s-xinference:%v/v1" (include "ai-knowledge.fullname" .) .Values.xinference.service.port -}}
{{- else -}}
{{- .Values.xinference.external.baseUrl -}}
{{- end -}}
{{- end }}

{{/* Rerank base URL：逻辑同 embedding */}}
{{- define "ai-knowledge.rerankBaseUrl" -}}
{{- if .Values.config.rerank.baseUrl -}}
{{- .Values.config.rerank.baseUrl -}}
{{- else if .Values.xinference.enabled -}}
{{- printf "http://%s-xinference:%v/v1" (include "ai-knowledge.fullname" .) .Values.xinference.service.port -}}
{{- else -}}
{{- .Values.xinference.external.baseUrl -}}
{{- end -}}
{{- end }}

{{/*
NO_PROXY：集群内 Service 名 + 回环地址 + 通用集群后缀。
只包含集群后缀（.svc / .svc.cluster.local）即可覆盖 FQDN 形式，
短名按完整名字列出；额外域名可通过 global.proxy.extraNoProxy 追加。
*/}}
{{- define "ai-knowledge.noProxy" -}}
{{- $name := include "ai-knowledge.fullname" . -}}
{{- $ns := .Release.Namespace -}}
{{- $hosts := list "localhost" "127.0.0.1" "::1" "mcp-grafana"
    (printf "%s-server" $name) (printf "%s-worker" $name) (printf "%s-parser" $name)
    (printf "%s-web" $name) (printf "%s-postgresql" $name) (printf "%s-minio" $name)
    (printf "%s-xinference" $name) $name
    (printf "%s-server.%s.svc" $name $ns) (printf "%s-parser.%s.svc" $name $ns)
    (printf "%s-minio.%s.svc" $name $ns) (printf "%s-xinference.%s.svc" $name $ns)
    ".svc" ".svc.cluster.local" ".cluster.local" -}}
{{- $list := join "," $hosts -}}
{{- with .Values.global.proxy.extraNoProxy -}}
{{- $list = printf "%s,%s" $list . -}}
{{- end -}}
{{- $list -}}
{{- end }}

{{/*
代理环境变量（供非 envFrom 的容器使用；server/worker 从 ConfigMap 读取）
*/}}
{{- define "ai-knowledge.proxyEnv" -}}
- name: NO_PROXY
  value: {{ include "ai-knowledge.noProxy" . | quote }}
- name: no_proxy
  value: {{ include "ai-knowledge.noProxy" . | quote }}
{{- with .Values.global.proxy.httpProxy }}
- name: HTTP_PROXY
  value: {{ . | quote }}
- name: http_proxy
  value: {{ . | quote }}
{{- end }}
{{- with .Values.global.proxy.httpsProxy }}
- name: HTTPS_PROXY
  value: {{ . | quote }}
- name: https_proxy
  value: {{ . | quote }}
{{- end }}
{{- end }}
