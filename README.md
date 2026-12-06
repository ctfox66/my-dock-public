# Alpine Xray (VLESS+XHTTP) + Cloudflare Tunnel + Komari Agent

基于 Alpine Linux 的轻量镜像，内置 **Xray-core**（VLESS + XHTTP 节点，`$PORT` 由 health-proxy 监听）、
**komari-agent**（监控上报），外加容器内 **sshd** 与 **cloudflared 隧道**（SSH 直过 Cloudflare，不经 Access）。

设计目标是**在没有端口映射能力、只暴露 HTTP(S) 入站的容器平台上**跑一个可用节点，
典型场景是各类 Serverless / PaaS 容器服务；同样可以直接跑在普通 VPS 或本地 Docker 上。

> **v8 变更**：节点 **UUID 改为运行时注入**（`XRAY_UUID`），仓库里只留 `__UUID__` 占位符，
> 公开仓库不再暴露节点凭证；同时清掉 autossh 遗留的私钥/主机公钥，`.env.example` 全部换成占位符。

> **v7 变更**：**去掉 autossh 反向隧道**，SSH 入口改为 **Cloudflare Tunnel**。
> 容器内 `cloudflared tunnel run --token` 主动出站，把 sshd（22）以隧道暴露，
> 客户端用 `cloudflared access ssh` 登录，**不再依赖任何落地机/备用 VPS，也不需要 Zero Trust Access**。
> 代价：SSH 不再零配置，需在平台上注入 `CF_TUNNEL_TOKEN`。

> **v5 变更**：SSH **仅证书登录**（公钥固定、端口固定 22），登录公钥固化进镜像。
>
> **v4 变更**：曾把 SSH 入口换成 autossh 反向隧道（v7 已移除）。

> **v6 变更**：新增内置 Go 健康检查代理。XHTTP 入站对不匹配 path 或缺少 padding 的请求
> 一律返回 404/400，**永远不会对裸 `GET /` 返回 200**，导致平台健康探测判定离线。
> 现在 `$PORT` 由 health-proxy 监听（`/ws` 流量转发给回环 xray，其余路径一律 200），
> xray 退回 `127.0.0.1:8081`。

> **v3 变更**：移除 nginx，xray 直接监听 `$PORT`，省掉一层反向代理的拷贝与调度开销。

> **v2 变更**：节点核心由 sing-box（`my-box`）换成 **Xray-core**，传输协议由 `ws` 换成 **XHTTP**。

## 功能特性

- Alpine Linux 轻量基础镜像（压缩后约 34 MB）
- xray 监听 `127.0.0.1:8081`，`/ws` 路径承载 VLESS + XHTTP
- **health-proxy**（纯标准库 Go，约 6 MB）占据平台的 `$PORT`：`/ws` 转发给 xray，
  其余任意路径（`/`、`/healthz`、随机探测路径）一律返回 **200 OK**，同时支持 HTTP/1.1 与 h2c
- Xray-core 从上游 release 动态下载，支持 amd64 / arm64 / armv7 / 386
- 集成 Komari Agent 监控上报（自维护 fork `ctfox66/my-tz-kori-agent`；端点/令牌由环境变量传入，镜像内不固化）
- 容器内 sshd（22，**仅证书登录**）+ **cloudflared 隧道**：容器主动出站连 Cloudflare，SSH 经隧道暴露，不依赖平台端口映射，也不需要落地机
- **登录公钥固化**：SSH 登录公钥写死在镜像内，运行时不需要注入登录密钥
- 支持多架构构建（amd64 / arm64），自动推送 GitHub Container Registry

## 传输协议：VLESS + XHTTP

XHTTP（Xray 的 HTTP 传输，原 SplitHTTP）相对 WebSocket 的优势：

- 使用标准 HTTP 请求/响应，无 `Upgrade` 握手，行为更接近普通 HTTPS
- 支持流式下行与分包上行
- 在只接受标准 HTTP/1.1、HTTP/2 请求的边缘设备后面也能工作

`/ws` 这个路径名沿用了旧配置，方便客户端只改传输类型不改路径。

### 传输选型建议

挑选传输前，先确认目标平台放行什么。以下是常见约束与对应结论：

| 平台能力 | 可用传输 |
|---|---|
| 允许 HTTP/1.1 `Upgrade`（多数反代、CDN、VPS） | `xhttp`、`ws`、`httpupgrade` 皆可 |
| **只接受标准 HTTP 请求，不响应 `Upgrade`** | **仅 `xhttp`**（`ws` / `httpupgrade` 会握手失败） |
| 允许任意 TCP 端口 | 任意传输，甚至裸 `tcp` |
| 允许 UDP | 可另选 Hysteria2 / TUIC / mKCP |
| 平台侧终结 TLS（容器只收到明文 HTTP） | 不能用 AnyTLS / VLESS+Reality 等需要容器侧承载原始 TLS 的协议 |

判断方法：向容器域名发一次带 `Upgrade: websocket` 的请求，看边缘是否返回 `101`。
若返回普通状态码并带 `connection: close`，说明该平台不支持 `ws` / `httpupgrade`。

**XHTTP 的 `mode` 说明**：

| mode | 适用 |
|---|---|
| `auto`（默认） | 自动协商，通常落在 `packet-up`，兼容性最好 |
| `packet-up` | 分块上行，对边缘最友好 |
| `stream-up` | 单请求持续上行 |
| `stream-one` | 单条 HTTP/2 流内双向通信，CPU 最省，但要求边缘允许长连接双向流 |

若 `stream-one` 连不通，退回 `auto` 即可。

### UDP 支持

XHTTP 将 UDP 报文封装在 HTTP 请求体内，平台只看到 TCP，因此**无需平台放行 UDP**。
客户端需在 SOCKS / tun 入站开启 UDP（Xray 的 SOCKS 入站默认 `"udp": false`，需显式设为 `true`）。

## 平台相关注意事项

- **端口**：容器必须监听平台注入的 `$PORT`——本镜像由 health-proxy 监听，xray 固定听回环 `8081`。
- **健康检查**：XHTTP 入站对不匹配 path 或缺少 `x_padding` 的请求只会返回 404/400，
  裸 `GET /` **不可能**得到 200。因此健康探测必须打在不以 `/ws` 开头的路径上
  （任意路径均可，如 `/` 或 `/healthz`），这些路径由 health-proxy 直接回 200。
  若平台把探测路径硬编码成 `/ws`，会拿到 404——这种情况需退回不带 path 的配置。
- **单实例并发**：某些平台把单实例并发固定为较低值，而 XHTTP 会并发多个 HTTP 请求，可能成为瓶颈。
- **CPU 配额**：多数平台按 cgroup 限额，容器内 `nproc` / `free` 显示的是宿主值，**真实限制以 `memory.max` / `cpu.max` 为准**。
- **伸缩**：若平台支持缩容到 0，空闲后长连接会断开，隧道与 sshd 也会消失。需要常驻时把最小实例数设为 1。
- **改配置触发重建**：增减 CPU/内存配额通常会导致容器重建，cloudflared 隧道会短暂断开，属正常现象。
- **cloudflared 出站**：默认走 QUIC（UDP/443）。平台封 UDP 或 QUIC 不通时，把 `CF_TUNNEL_TRANSPORT=http2` 改用 TCP/443。

## 环境变量

SSH 登录公钥固定进镜像；**节点 UUID**、Komari 端点/令牌、SSH 入口 token 都必须运行时传入，仓库里只有占位符。

| 变量名 | 描述 | 默认值 |
|--------|------|--------|
| `XRAY_UUID` | VLESS 节点 UUID（**必填**），渲染进 Xray 配置，替代模板里的 `__UUID__` | 无 |
| `KORIMA_ENDPOINT` | Komari Agent 端点（**必填**） | 无 |
| `KORIMA_TOKEN` | Komari Agent 令牌；留空则不启动 agent | 无 |
| `KORIMA_ARGS` | 追加给 komari-agent 的参数，如 `--protocol-version 1 --disable-compression` | 空 |

> **同一 token 只能给一个实例用**：两个容器共用一个 `KORIMA_TOKEN` 时，面板会把后连上的踢掉，
> 日志表现为 `WebSocket read error: close 1006` 每 2 秒重连一次。多开就给每个实例单独建节点/token。
| `CF_TUNNEL_TOKEN` | Cloudflare Tunnel token；留空则不开隧道（无 SSH 入口） | 无 |
| `CF_TUNNEL_TRANSPORT` | 隧道传输协议：`quic` 或 `http2` | `quic` |
| `PORT` | health-proxy 监听端口（平台通常自动注入） | `8080` |
| `XRAY_CONFIG` | Xray **配置模版**路径（渲染到 `/tmp/xray-config.json`，一般不用改） | `/etc/xray/config.json` |

### 固定进镜像、不再支持环境变量配置的项

| 项 | 固定值 | 镜像内文件 |
|---|---|---|
| SSH 登录公钥 | `ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIDRUXHwl3/THTlO3VeuUMHMDQajDzM0+neNlLCeRpuGz` | `ssh/authorized_keys` |
| SSH 端口 / 认证 | `22`，**仅证书登录**（`AuthenticationMethods publickey`） | `sshd_config` |
| 隧道客户端 | `cloudflared tunnel run --token $CF_TUNNEL_TOKEN`（`--no-autoupdate`） | `entrypoint.sh` |
| 隧道回源 | `127.0.0.1:22`（Cloudflare 侧 Public Hostname 指向它） | Cloudflare 控制台 |
| SSH 身份认证 | 仅 sshd 证书登录（不依赖 Cloudflare Access） | `sshd_config` |
| Komari Agent 二进制 | `ctfox66/my-tz-kori-agent` release 资产 `komari-agent-linux-<arch>`，启动参数 `--disable-auto-update` | `Dockerfile` / `entrypoint.sh` |

## 快速开始

```bash
docker run -d \
  -p 8080:8080 \
  -e PORT=8080 \
  -e XRAY_UUID="$(uuidgen)" \
  -e KORIMA_ENDPOINT=https://your-endpoint.com \
  -e KORIMA_TOKEN=your-token-here \
  -e CF_TUNNEL_TOKEN=your-cloudflare-tunnel-token \
  ghcr.io/ctfox66/my-dock-public:latest
```

`XRAY_UUID`、`KORIMA_ENDPOINT` 必填（不传容器直接退出）；`KORIMA_TOKEN` 留空则不上报。

Docker Compose 见 `docker-compose.yml`，变量样例见 `.env.example`。

## SSH 登录（Cloudflare Tunnel）

**Cloudflare 侧一次性配置**（Zero Trust 控制台，或 API）：

1. Networks → Tunnels → 创建 tunnel（如 `my-dock`），拿到 token（就是 `CF_TUNNEL_TOKEN`）。
2. 给该 tunnel 加 Public Hostname：`ssh.example.com` → 类型 **SSH** → URL `127.0.0.1:22`。

**不需要建 Access 应用**：没有 Access app 的 hostname，cloudflared 会直接把 SSH 流送到容器，
无登录、无跳转。真正的认证仍是 sshd 的**纯证书登录**（镜像内 `ssh/authorized_keys`）。

**客户端登录**：

```bash
# 方式一：cloudflared 直接拉起会话
cloudflared access ssh --hostname ssh.example.com

# 方式二：写进 ~/.ssh/config，之后 ssh my-dock 即可
echo 'Host my-dock
  HostName ssh.example.com
  User root
  ProxyCommand cloudflared access ssh --hostname %h' >> ~/.ssh/config
ssh my-dock -i ~/.ssh/my-dock_key
```

> 客户端只需 `cloudflared` + `ssh/authorized_keys` 对应的私钥。
> 如果日后想加一层身份认证，在 Zero Trust 里给同一 hostname 建 Access 应用，
> 客户端改用 `cloudflared access login` 即可，镜像侧无需任何改动。

## 客户端配置（VLESS + XHTTP）

| 项 | 值 |
|---|---|
| 协议 | `vless` |
| 地址 | 容器对外域名 |
| 端口 | `443`（平台提供 HTTPS）/ `8080`（直连） |
| UUID | 部署时传入的 `XRAY_UUID`（仓库里只有 `__UUID__` 占位符） |
| 流控 / flow | 留空 |
| 加密 | `none` |
| 传输 | `xhttp` |
| path | `/ws` |
| mode | `auto` |
| 传输层安全 | 平台提供 HTTPS 时选 `tls` |
| ALPN | 平台只支持 HTTP/2 时仅写 `h2`，避免协商到 h1 后失败 |

分享链接示例：

```
vless://<UUID>@<域名>:443?encryption=none&security=tls&sni=<域名>&fp=chrome&alpn=h2&type=xhttp&path=%2Fws&mode=auto&host=<域名>#节点名
```

**客户端须知**：只有 Xray-core 内核支持 XHTTP。sing-box、Clash.Meta/mihomo 均不支持该传输，导入会失败。

## 安全提示

- 节点 UUID 不写进仓库：`xray.json` 只是模版（`__UUID__`），容器启动时用 `XRAY_UUID` 渲染到 `/tmp/xray-config.json`。
  UUID 就是节点凭证，泄露等于别人可以白嫖你的节点，**每部署一台换一个**，不要提交、不要贴公开群。
- 容器内 sshd **只允许证书登录**，密码登录已完全关闭；唯一授权公钥固定为 `ssh/authorized_keys`。
- `CF_TUNNEL_TOKEN` 等价于该 tunnel 的凭证：泄露后他人可向你 tunnel 上已配置的 hostname 发起连接，
  但仍**需要持有 `ssh/authorized_keys` 对应的私钥**才能登录容器。建议每个容器单独建 tunnel，
  不再使用时删掉 tunnel；轮换方式是在 Cloudflare 侧刷新 token 后重建容器。
- **没配 Access 时 hostname 等于公开入口**：Cloudflare 为 hostname 签发的证书会进 CT 日志，
  子域名可被枚举出来，任何人装个 cloudflared 就能敲到容器 22 端口。安全依赖只有两点：
  sshd **只允许证书登录**（密码/键盘交互全关）、`ssh/authorized_keys` 里只有你的公钥。
  需要额外一层身份认证时再给该 hostname 建 Access 应用，镜像无需改动。
- 容器内 sshd 不依赖平台端口映射，22 端口只被 cloudflared 回源使用；
  不要把容器 22 端口映射到公网，否则直连暴露 sshd、绕过隧道。
- **Komari 端点/令牌不在镜像里**：`KORIMA_ENDPOINT` 必填、`KORIMA_TOKEN` 留空即不上报，
  pull 镜像的人拿不到你的面板地址与令牌。

## 构建

推送到 `main` 分支会由 GitHub Actions 自动构建并推送 `ghcr.io/ctfox66/my-dock-public:latest`（amd64 + arm64）。
Pull Request 只构建不推送。

## 文件结构

```
├── Dockerfile                     # 镜像构建（多阶段：先编 health-proxy）
├── entrypoint.sh                  # 容器入口（xray / sshd / cloudflared / komari / health-proxy）
├── xray.json                      # Xray 配置模版（VLESS + XHTTP，UUID 为 __UUID__ 占位符）
├── proxy/
│   ├── go.mod
│   └── main.go                    # 健康检查前置代理（$PORT）
├── sshd_config                    # 容器内 sshd 配置（仅证书登录，端口 22）
├── ssh/
│   └── authorized_keys            # 唯一允许登录容器的公钥（公开信息，不是秘密）
├── .env.example                   # 环境变量样例
├── docker-compose.yml
└── .github/workflows/docker-build.yml
```

## 许可证

MIT License
