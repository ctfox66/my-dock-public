# 第一阶段：编译健康检查代理（仅标准库，CGO 关闭后约 6 MB）
FROM golang:1.24-alpine AS proxybuild
WORKDIR /src
COPY proxy/go.mod ./
COPY proxy/main.go ./
ARG TARGETARCH
RUN CGO_ENABLED=0 GOOS=linux GOARCH="${TARGETARCH:-amd64}" \
    go build -trimpath -ldflags="-s -w" -o /health-proxy .

FROM alpine:latest

ARG TARGETARCH

# 安装 openssh（容器内 sshd）、openssl、curl、bash、unzip
RUN apk update && \
    apk add --no-cache --repository=https://dl-cdn.alpinelinux.org/alpine/edge/community \
      openssl curl bash openssh unzip tzdata && \
    rm -rf /var/cache/apk/*

# 运行与日志目录
RUN mkdir -p /var/log /var/run/sshd /root/.ssh /etc/xray && \
    chmod 700 /root/.ssh

# 下载 Xray-core（支持 VLESS + XHTTP），按目标架构选择对应包
RUN TARGETARCH="${TARGETARCH:-amd64}"; case "${TARGETARCH}" in \
      amd64) XRAY_ARCH=64 ;; \
      arm64) XRAY_ARCH=arm64-v8a ;; \
      arm)   XRAY_ARCH=arm32-v7a ;; \
      386)   XRAY_ARCH=32 ;; \
      *)     XRAY_ARCH=64 ;; \
    esac && \
    curl -fsSL -o /tmp/xray.zip \
      "https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-${XRAY_ARCH}.zip" && \
    unzip -q /tmp/xray.zip -d /tmp/xray && \
    install -m 0755 /tmp/xray/xray /usr/local/bin/xray && \
    rm -rf /tmp/xray /tmp/xray.zip

# 不安装 geoip.dat / geosite.dat：outbound 只有 freedom、无路由规则，用不到这 10 MB
# 若日后需要按域名/IP 分流，再取消下面注释
# RUN mkdir -p /usr/local/share/xray

# 安装 cloudflared（SSH 入口隧道，按目标架构选择二进制）
RUN TARGETARCH="${TARGETARCH:-amd64}"; case "${TARGETARCH}" in \
      amd64) CF_ARCH=amd64 ;; \
      arm64) CF_ARCH=arm64 ;; \
      arm)   CF_ARCH=arm ;; \
      386)   CF_ARCH=386 ;; \
      *)     CF_ARCH=amd64 ;; \
    esac && \
    curl -fsSL -o /usr/local/bin/cloudflared \
      "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${CF_ARCH}" && \
    chmod +x /usr/local/bin/cloudflared && \
    /usr/local/bin/cloudflared --version

# 下载并安装 komari-agent（自维护 fork，按目标架构选择二进制）
# fork 的 release 资产名固定为 komari-agent-linux-<arch>，armv7 对应 arm
RUN TARGETARCH="${TARGETARCH:-amd64}"; case "${TARGETARCH}" in \
      amd64) ARCH=amd64 ;; \
      arm64) ARCH=arm64 ;; \
      arm)   ARCH=arm ;; \
      386)   ARCH=386 ;; \
      *)     ARCH=amd64 ;; \
    esac && \
    curl -fsSL "https://github.com/ctfox66/my-tz-kori-agent/releases/latest/download/komari-agent-linux-${ARCH}" \
      -o /usr/local/bin/komari-agent && \
    chmod +x /usr/local/bin/komari-agent && \
    /usr/local/bin/komari-agent --help >/dev/null && \
    mkdir -p /opt/komari/agent

# 预生成 sshd 主机密钥（保证容器重启后主机指纹稳定）
RUN ssh-keygen -A && \
    chmod 600 /etc/ssh/ssh_host_*_key

# 复制程序与配置（xray.json 是模版，UUID 为 __UUID__ 占位符，启动时由 XRAY_UUID 渲染）
COPY xray.json /etc/xray/config.json

# sshd 配置
COPY sshd_config /etc/ssh/sshd_config

# ---- 固定的 SSH 凭据（零配置：不在运行时注入）----
# authorized_keys：唯一允许登录容器的公钥
COPY ssh/authorized_keys /root/.ssh/authorized_keys
RUN chmod 700 /root/.ssh && \
    chmod 600 /root/.ssh/authorized_keys

# 入口脚本
COPY entrypoint.sh /start.sh
RUN chmod +x /start.sh

# 健康检查前置代理：$PORT 由它监听，/ws 流量转发给 xray，其余路径回 200
COPY --from=proxybuild /health-proxy /usr/local/bin/health-proxy

# 平台对外端口（Serverless Containers 注入 $PORT），由 health-proxy 监听；
# xray 固定监听回环 127.0.0.1:8081
# 22 = 容器内 sshd
EXPOSE 8080 22

CMD ["/start.sh"]
