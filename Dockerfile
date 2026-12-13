# syntax=docker/dockerfile:1

# 公网中继镜像。配置由部署时挂载，不打进镜像。
FROM --platform=$BUILDPLATFORM golang:1.26.2-alpine AS build

WORKDIR /src

# Buildx 会传入目标平台。在构建机上交叉编译，避免用 QEMU 跑编译器。
ARG TARGETOS
ARG TARGETARCH

COPY go.mod go.sum ./
RUN go mod download

COPY cmd/macbridge-relay ./cmd/macbridge-relay
COPY internal ./internal

RUN CGO_ENABLED=0 GOOS=${TARGETOS} GOARCH=${TARGETARCH} \
    go build -trimpath -ldflags='-s -w' -o /out/macbridge-relay ./cmd/macbridge-relay

FROM alpine:3.22

# 8443 是非特权端口，不需要 NET_BIND_SERVICE。
RUN adduser -D -H -u 65532 -s /sbin/nologin relay

COPY --from=build /out/macbridge-relay /usr/local/bin/macbridge-relay

# 健康检查里的 wget 若写临时文件，写到可写的 /tmp，而不是只读根文件系统。
ENV HOME=/tmp

USER relay

EXPOSE 8443

# 进程默认听 127.0.0.1:8443。Compose 使用 host 网络时，这就是宿主机回环。
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
    CMD ["/usr/bin/wget", "-q", "-O", "-", "http://127.0.0.1:8443/healthz"]

ENTRYPOINT ["/usr/local/bin/macbridge-relay"]
CMD ["-config", "/etc/macbridge/relay.json"]
