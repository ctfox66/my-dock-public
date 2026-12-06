#!/bin/sh
# 容器入口：xray（回环监听，$PORT 由 health-proxy 占据）+ sshd + cloudflared 隧道 + komari-agent
#
# SSH 入口：cloudflared 主动出站连 Cloudflare，把容器 22 端口以隧道方式暴露；
# 客户端用 `cloudflared access ssh` 登录（不依赖 Cloudflare Access）。
# 运行时变量：PORT、KORIMA_ENDPOINT、KORIMA_TOKEN、CF_TUNNEL_TOKEN
# （可选 CF_TUNNEL_TRANSPORT=quic|http2）。
set -u

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }
die() { echo "ERROR: $*" >&2; exit 1; }

# 运行时变量
PORT="${PORT:-8080}"
XRAY_TEMPLATE="${XRAY_CONFIG:-/etc/xray/config.json}"
# 渲染后的实际配置（UUID 由环境变量注入）
XRAY_CONF=/tmp/xray-config.json
CF_TUNNEL_TOKEN="${CF_TUNNEL_TOKEN:-}"
CF_TUNNEL_TRANSPORT="${CF_TUNNEL_TRANSPORT:-quic}"
# VLESS 节点的 UUID，必须运行时传入（镜像内只有模板占位符 __UUID__）
XRAY_UUID="${XRAY_UUID:-}"
# Komari 端点/令牌一律运行时传入，镜像内不固化
KORIMA_ENDPOINT="${KORIMA_ENDPOINT:-}"
KORIMA_TOKEN="${KORIMA_TOKEN:-}"
# 追加给 komari-agent 的参数，如 "--protocol-version 1 --disable-compression"
KORIMA_ARGS="${KORIMA_ARGS:-}"

# ---------------------------------------------------------------- 固定常量
SSH_PORT=22
# xray 固定只听回环，平台端口由 health-proxy 占据
XRAY_PORT=8081
AUTHORIZED_KEYS=/root/.ssh/authorized_keys

# ---------------------------------------------------------------- 基础检查
[ -n "$XRAY_UUID" ] || die "XRAY_UUID is required (VLESS client id)"
[ -n "$KORIMA_ENDPOINT" ] || die "KORIMA_ENDPOINT is required"
[ -f "$XRAY_TEMPLATE" ] || die "xray config template missing in image: $XRAY_TEMPLATE"
[ -f "$AUTHORIZED_KEYS" ] || die "authorized_keys missing in image: $AUTHORIZED_KEYS"

mkdir -p /run/sshd /root/.ssh /var/log
chmod 700 /root/.ssh
chmod 600 "$AUTHORIZED_KEYS"

# ---------------------------------------------------------------- 渲染 xray 配置
# 模板里 UUID 是 __UUID__ 占位符，避免把节点凭证写进仓库/镜像
[ -f "$XRAY_TEMPLATE" ] && sed "s|__UUID__|${XRAY_UUID}|g" "$XRAY_TEMPLATE" > "$XRAY_CONF" || die "failed to render xray config"

# ---------------------------------------------------------------- 端口说明
# xray.json 里已写死 127.0.0.1:8081，$PORT 由 health-proxy 监听
log "xray will listen on 127.0.0.1:${XRAY_PORT}, health-proxy on 0.0.0.0:${PORT}"

# ---------------------------------------------------------------- sshd
# 证书登录已写死在 sshd_config，这里不再处理密码 / 公钥注入
[ -f /etc/ssh/ssh_host_ed25519_key ] || ssh-keygen -A >/dev/null 2>&1 || true
log "starting sshd on ${SSH_PORT} (publickey only)"
/usr/sbin/sshd -e -p "$SSH_PORT" || log "WARN: sshd failed to start"

# ---------------------------------------------------------------- cloudflared 隧道
# 把容器 22 端口暴露给 Cloudflare 隧道；没有 token 时跳过（节点本身仍可用）
start_tunnel() {
    [ -n "$CF_TUNNEL_TOKEN" ] || return 0
    log "cloudflared: tunnel run (transport=${CF_TUNNEL_TRANSPORT}) -> 127.0.0.1:${SSH_PORT}"
    nohup cloudflared tunnel --no-autoupdate \
        --protocol "$CF_TUNNEL_TRANSPORT" \
        run --token "$CF_TUNNEL_TOKEN" \
        >>/var/log/tunnel.log 2>&1 &
    echo $! > /run/cloudflared.pid
}

if [ -z "$CF_TUNNEL_TOKEN" ]; then
    log "WARN: CF_TUNNEL_TOKEN not set, cloudflared tunnel disabled (no SSH access)"
else
    start_tunnel
fi

# cloudflared 自带重连，这里只做进程存活兜底
(
    while sleep 30; do
        [ -n "$CF_TUNNEL_TOKEN" ] || continue
        PID=$(cat /run/cloudflared.pid 2>/dev/null || echo 0)
        if ! kill -0 "$PID" 2>/dev/null; then
            log "cloudflared died, restarting"
            start_tunnel
        fi
    done
) &

# ---------------------------------------------------------------- komari-agent
if [ -n "${KORIMA_TOKEN:-}" ]; then
    log "starting komari-agent"
    # shellcheck disable=SC2086
    nohup /usr/local/bin/komari-agent -e "$KORIMA_ENDPOINT" -t "$KORIMA_TOKEN" \
        --disable-auto-update $KORIMA_ARGS >/var/log/komari-agent.log 2>&1 &
fi

# ---------------------------------------------------------------- xray + health-proxy
if ! /usr/local/bin/xray run -test -c "$XRAY_CONF" >/dev/null 2>&1; then
    echo "ERROR: xray config invalid: ${XRAY_CONF}" >&2
    /usr/local/bin/xray run -test -c "$XRAY_CONF" 2>&1 | tail -5
    exit 1
fi
log "starting xray on 127.0.0.1:${XRAY_PORT}"
/usr/local/bin/xray run -c "$XRAY_CONF" &
XRAY_PID=$!

# 等 xray 监听就绪（最多 10 秒）；失败也继续，由 xray 自身日志报错
for _ in $(seq 1 20); do
    nc -z 127.0.0.1 "$XRAY_PORT" 2>/dev/null && break
    sleep 0.5
done

# health-proxy 占住平台注入的 $PORT：/ws 转发给 xray，其余路径一律 200
log "starting health-proxy on 0.0.0.0:${PORT}"
/usr/local/bin/health-proxy &
PROXY_PID=$!

TUNNEL_PID=$(cat /run/cloudflared.pid 2>/dev/null || echo 0)

shutdown() {
    trap - TERM INT
    kill "$PROXY_PID" "$XRAY_PID" "$TUNNEL_PID" 2>/dev/null
    wait "$PROXY_PID" "$XRAY_PID" 2>/dev/null
    exit 0
}
trap shutdown TERM INT

# 任一进程退出就整体退出，交给平台重启
while :; do
    if ! kill -0 "$PROXY_PID" 2>/dev/null; then
        log "health-proxy died, shutting down"
        kill "$XRAY_PID" "$TUNNEL_PID" 2>/dev/null
        exit 1
    fi
    if ! kill -0 "$XRAY_PID" 2>/dev/null; then
        log "xray died, shutting down"
        kill "$PROXY_PID" "$TUNNEL_PID" 2>/dev/null
        exit 1
    fi
    sleep 5
done
