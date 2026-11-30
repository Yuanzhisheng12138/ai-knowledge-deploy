# 受限网络下的本地 MinIO 回退镜像（仅用于联调，不用于生产）
#
# 背景：部分网络无法拉取 Docker Hub 上的 minio/minio，镜像站的 minio 也可能被
# 拒绝或只提供 linux/amd64（在 arm64 Podman machine 的 qemu 下会崩溃）。
# Bitnami 的 legacy 镜像包含可运行的 linux/arm64 MinIO 二进制，这里把它提取出来，
# 复刻官方镜像的运行形态（ENTRYPOINT minio，含 curl 供 healthcheck 使用）。
#
# 使用：
#   podman pull docker.m.daocloud.io/bitnamilegacy/minio:latest
#   podman build -f scripts/podman/minio-fallback.Dockerfile -t minio/minio:latest scripts/podman
#
# 生产环境请使用官方 minio/minio 镜像或云对象存储。
FROM alpine:3.20

RUN apk add --no-cache ca-certificates curl
COPY --from=docker.m.daocloud.io/bitnamilegacy/minio:latest /opt/bitnami/minio/bin/minio /usr/bin/minio

EXPOSE 9000 9001
ENTRYPOINT ["/usr/bin/minio"]
