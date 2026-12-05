# AIBox — 极简、安全优先的多用户 Docker AI Agent 沙箱

[English](README.md) | **简体中文**

[![Build and Publish Sandbox Base Image](https://github.com/joyportal/aibox/actions/workflows/build-image.yml/badge.svg)](https://github.com/joyportal/aibox/actions/workflows/build-image.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Container Image](https://img.shields.io/badge/ghcr.io-joyportal%2Faibox%3Alatest-brightgreen)](https://github.com/joyportal/aibox/pkgs/container/aibox)

极简、安全优先的**多租户 Docker AI Agent 沙箱**项目：在单台 Linux VPS 上同时运行 **2~3+ 个互不相关的独立用户**，实现 **VPS 0 业务端口对外暴露**，通过 **Cloudflare Tunnel (`cloudflared`) + Cloudflare Zero Trust Access** 提供安全的 Web 桌面（及可选 SSH）访问。

项目已通过 GitHub Actions 自动构建并发布预构建镜像（附带 SLSA 构建溯源签名），**部署时直接从 GHCR 拉取 `ghcr.io/joyportal/aibox:latest` 即可，无需在 VPS 上本地编译构建**。

---

## 核心特性与架构

| 维度 | 方案 |
| :--- | :--- |
| **共享只读基础镜像** | `ghcr.io/joyportal/aibox:latest` — `Ubuntu 24.04`（`@sha256:` 摘要锁定）+ `XFCE4` + `KasmVNC`（强制 HTTPS/WSS，无明文 VNC） |
| **预装浏览器 & IDE** | Google Chrome Stable、Google Antigravity IDE（官方 GPG 签名 APT 源）与 **Orca IDE**（`stablyai/orca` 官方 `.deb` + SHA256 校验），均带 `--no-sandbox --disable-dev-shm-usage` 包装脚本并注册为 `x-www-browser` 与 OAuth 深链处理器 |
| **预装 AI Agent 与工具** | **Claude Code (`claude`)**、**OpenCode (`opencode`)**、**Codex CLI (`codex`)**、**Pi (`pi`)**、**Antigravity IDE (`antigravity`) + `agy` CLI**、**Herdr (`herdr`) + Herdr Core (`hc`)**、**Tailscale**，另含 Node.js 22 LTS、Python 3、Git、`ripgrep`、`fd`、`tmux`、`jq`、`bubblewrap`（`bwrap`）、`socat` |
| **Cloudflare 组织方式** | **每用户独立 Compose 实例 + 独立轻量 `cloudflared` Sidecar**（单个仅约 30MB 内存，`read_only: true`、`cap_drop: [ALL]`、零卷挂载）；增删重启单用户完全不影响他人 |
| **多租户网络隔离** | 每用户独立 Docker 网桥（`br-sg<uid>`，专属 `172.30.<N>.0/28` 子网）+ 宿主机 `DOCKER-USER` / `INPUT` 防火墙，阻断跨租户互访、云元数据（`169.254.169.254`）、宿主机全端口与私有内网 |
| **权限与磁盘配额隔离** | 每用户独立宿主机 UID/GID（`2001`、`2002`、`2003`...）+ `0700` 主目录 + 固定上限 Sparse ext4 Loop 配额盘；运行时永久降权非 root（`CapEff=0`、`NoNewPrivs=1`、无 `sudo`） |

### 架构拓扑

```text
Internet
  │
  ├─► [Cloudflare Access: alice.example.com]  (仅放行 alice@...)
  │        └─► Tunnel A ──► sg-alice-cloudflared (read_only, 0 mounts, cap_drop ALL)
  │                              └─► br-sg2001 (172.30.1.0/28) ──► sg-alice-sandbox:6901 (HTTPS, UID 2001, ext4 配额盘)
  │
  ├─► [Cloudflare Access: bob.example.com]    (仅放行 bob@...)
  │        └─► Tunnel B ──► sg-bob-cloudflared   (read_only, 0 mounts, cap_drop ALL)
  │                              └─► br-sg2002 (172.30.2.0/28) ──► sg-bob-sandbox:6901   (HTTPS, UID 2002, ext4 配额盘)
  │
  └─► [Cloudflare Access: carol.example.com]  (仅放行 carol@...)
           └─► Tunnel C ──► sg-carol-cloudflared (read_only, 0 mounts, cap_drop ALL)
                                 └─► br-sg2003 (172.30.3.0/28) ──► sg-carol-sandbox:6901 (HTTPS, UID 2003, ext4 配额盘)

宿主机 DOCKER-USER / INPUT 防火墙：
  ✘ 禁止 172.30.0.0/16 跨租户互通
  ✘ 禁止访问云厂商元数据 (169.254.0.0/16, fd00:ec2::254, fe80::/10)
  ✘ 禁止访问宿主机任何端口 (br-sg+ INPUT DROP) 及 RFC1918 / Tailscale 内网
  ✔ 仅放行公网出站 (LLM API / GitHub / npm / Cloudflare Edge)
```

---

## 项目目录结构

```text
.
├── Dockerfile                              # 单一共享只读基础镜像（Ubuntu 24.04 + XFCE4 + KasmVNC + IDE + Agents）
├── docker-compose.yml                      # 参数化单用户模板（sandbox + cloudflared sidecar）
├── docker-compose.ssh.yml                  # 可选叠加：加固仅公钥 OpenSSH（ENABLE_SSH=true 时自动加载）
├── docker-compose.tailscale.yml            # 可选叠加：Tailscale 内核 TUN 模式（TAILSCALE_MODE=tun 时自动加载）
├── sandbox.sh                              # 极简运维脚本（封装 `docker compose -p sg-<user>`）
├── users/user.env.example                  # 租户配置模板（真实 users/*.env 已加入 .gitignore）
├── rootfs/
│   ├── etc/kasmvnc/kasmvnc.yaml            # KasmVNC 强制 HTTPS 配置（每实例动态生成自签 TLS 证书）
│   ├── etc/ssh/sshd_config.d/              # 加固 sshd 配置（端口 2222、仅公钥、禁 root 登录）
│   ├── etc/xdg/xfce4/.../xfwm4.xml         # 关闭 XFCE 窗口合成器以降低 CPU/内存占用
│   └── usr/local/bin/
│       ├── entrypoint.sh                   # 短暂 root 初始化 UID/GID/VNC/SSH/Tailscale -> exec setpriv 永久降权
│       ├── start-session.sh                # 非 root 会话启动（清锁、生成证书、前台启动 KasmVNC + XFCE4）
│       ├── chrome-sandbox-wrapper          # Google Chrome 容器安全包装脚本（已注册为 x-www-browser）
│       ├── antigravity-sandbox-wrapper     # Antigravity IDE Electron 包装脚本
│       └── orca-sandbox-wrapper            # Orca IDE Electron 包装脚本
├── scripts/
│   ├── setup-host-firewall.sh              # 宿主机 DOCKER-USER + INPUT 多租户隔离防火墙（含 systemd 持久化）
│   ├── manage-quota-disk.sh                # 每用户固定上限 Sparse ext4 Loop 磁盘配额管理
│   └── update-pins.sh                      # 上游 SHA256 校验值拉取辅助脚本
└── .github/workflows/build-image.yml       # GitHub Actions 校验、严格构建、GHCR 推送与 SLSA 溯源签名
```

---

## 快速开始（直接从 GHCR 拉取镜像，免构建）

### 1. VPS 基础环境准备（全机执行一次）

在 Ubuntu 24.04 (`amd64`) VPS 上执行：

```bash
# 安装基础依赖与 Docker
sudo apt-get update && sudo apt-get install -y ca-certificates curl gnupg openssl ufw iptables jq fail2ban git
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sudo sh
sudo systemctl enable --now docker

# 克隆项目
sudo git clone https://github.com/joyportal/aibox.git /opt/aibox
cd /opt/aibox
```

### 2. 宿主机安全加固（全机执行一次）

```bash
# 推荐：创建 4GB swapfile 防 OOM
if ! swapon --show | grep -q .; then
  sudo fallocate -l 4G /swapfile && sudo chmod 600 /swapfile
  sudo mkswap /swapfile && sudo swapon /swapfile
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
fi

# 关闭除管理 SSH 外的所有公网入站端口（先放行 22 再 enable，防止失联）
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw limit 22/tcp comment 'Host Admin SSH'
sudo ufw --force enable

# 应用多租户 DOCKER-USER + INPUT 隔离防火墙（并安装 systemd 开机自启）
sudo ./scripts/setup-host-firewall.sh apply --install-systemd
sudo ./scripts/setup-host-firewall.sh status
```

> **宿主机 SSH 建议**：在 `/etc/ssh/sshd_config.d/00-hardening.conf` 中设置 `PermitRootLogin prohibit-password` 与 `PasswordAuthentication no`（仅公钥登录），并启用 `fail2ban` 保护 `sshd`。

### 3. 直接从 GHCR 拉取预构建共享镜像

```bash
cd /opt/aibox
./sandbox.sh pull
```

*（可选）验证 GitHub Actions 官方 SLSA 构建溯源签名：*

```bash
gh attestation verify oci://ghcr.io/joyportal/aibox:latest --owner joyportal
```

*（可选）如需自行裁剪 Agent 或在本地构建：*

```bash
./scripts/update-pins.sh        # 可选：刷新上游 SHA256 校验
./sandbox.sh build --strict     # 本地严格校验构建并打标 ghcr.io/joyportal/aibox:latest
```

### 4. 创建租户并启动

```bash
# 1. 创建独立租户（自动分配 UID 2001、子网 172.30.1.0/28、24 位随机强密码、50G ext4 配额盘）
sudo ./sandbox.sh add alice --quota 50G

# 2. 将 Cloudflare Zero Trust 后台生成的专属 Tunnel Token 填进 TUNNEL_TOKEN=
sudo nano users/alice.env

# 3. 启动该用户独立栈并执行实时安全隔离自检
./sandbox.sh up alice
./sandbox.sh verify alice
```

---

## Cloudflare Tunnel + Zero Trust Access 逐用户配置

> **核心安全原则**：
> - 每个用户分配**独立子域名**（`alice.example.com`、`bob.example.com`、`carol.example.com`）。
> - 每个用户创建**独立 Cloudflare Tunnel**（各自独占 `TUNNEL_TOKEN`，仅注入其专属 `cloudflared` Sidecar）。
> - 每个子域名配置**独立 Cloudflare Access Application**，仅放行该用户本人邮箱——**严禁使用 `*.example.com` 通配符策略让不同用户互通**。

以 `alice` 为例：

1. **创建专属 Tunnel**：登录 [Cloudflare Zero Trust](https://one.dash.cloudflare.com/) → **Networks** → **Tunnels** → **Create a tunnel**（选 `Cloudflared`，命名 `aibox-alice`），复制 **Tunnel Token** 填入 `users/alice.env`。
2. **添加 Public Hostname**：
   - **子域名**：`alice.example.com`
   - **Service Type**：`HTTPS`
   - **URL**：`sandbox:6901`
   - **Additional application settings → TLS → 打开 `No TLS Verify`**（容器内 KasmVNC 按实例动态生成自签证书，必须开启否则会 502）。
3. **配置专属 Access Application（第一道防线）**：
   - **Access → Applications → Self-hosted** → 填写精确域名 `alice.example.com`。
   - **Policy**：Action 选 `Allow`，Include → **Emails** 仅填 `alice@yourdomain.com`。
4. **用户登录桌面（第二道防线）**：
   - 浏览器打开 `https://alice.example.com` → 通过 Cloudflare 邮箱验证。
   - KasmVNC 登录框输入 `VNC_USER`（默认与租户名一致，如 `alice`，可在 `users/alice.env` 中自定义）和自动生成的 `VNC_PASSWORD`（请通过安全渠道私发，勿明文落盘日志）。
5. **（可选）为单用户开启加固 SSH（仅公钥）**：
   - 在 `users/alice.env` 设置 `ENABLE_SSH=true` 与 `SSH_AUTHORIZED_KEYS=ssh-ed25519 ...`。
   - 在该用户的 Tunnel 中新增 Public Hostname：`ssh-alice.example.com` → `SSH` → `sandbox:2222`（并配独立单邮箱 Access Application）。
   - 执行 `./sandbox.sh up alice`（脚本会自动加载 `docker-compose.ssh.yml`，仅为启用 SSH 的用户按需增加 `SYS_CHROOT`）。
6. **（可选）为单用户开启 Tailscale（通过 `.env` 配置）**：
   - 镜像已通过官方签名 APT 源预装 `tailscale` / `tailscaled`，默认关闭（`ENABLE_TAILSCALE=false`）。
   - 在 `users/alice.env` 中配置即可启用：
     ```env
     ENABLE_TAILSCALE=true
     TAILSCALE_MODE=tun                 # tun（透明 tailscale0 + MagicDNS）或 userspace（零额外权限，本地 SOCKS5 :1055 / HTTP :1056）
     TAILSCALE_AUTHKEY=tskey-auth-...   # 可选自动登录 Key（启动后即从桌面环境清除）；留空则在容器终端手动执行 tailscale up
     TAILSCALE_HOSTNAME=alice-sandbox
     TAILSCALE_EXTRA_ARGS=              # 可选附加参数，如 --accept-routes
     ```
   - 执行 `./sandbox.sh up alice`（仅 `tun` 模式会自动加载 `docker-compose.tailscale.yml`；节点状态持久化在 `/home/sandbox/.tailscale/`，重启不掉线）。

---

## 每用户磁盘配额与进阶加固

### 默认方案：固定上限 Sparse ext4 Loop 配额盘（兼容任意文件系统）

`./sandbox.sh add <user> --quota 50G` 会自动调用 [`scripts/manage-quota-disk.sh`](scripts/manage-quota-disk.sh)：
- 在 `/srv/sandboxes/images/<user>.img` 创建固定上限的 sparse ext4 镜像（`0600`，按实际写入占宿主机空间，但严格封顶防打爆硬盘）。
- 以 `loop,nodev,nosuid,noatime,nofail` 挂载到 `/srv/sandboxes/<user>/home`，属主 `<uid>:<gid>` 权限 `0700`，并自动写入 `/etc/fstab` 开机挂载。

```bash
sudo ./scripts/manage-quota-disk.sh status
```

*备选方案*：若宿主机为 XFS 且挂载启用 `pquota`，可额外在 `docker-compose.yml` 的 `sandbox` 服务下添加 `storage_opt: { size: 15G }` 限制容器可写层大小。

### 进阶可选：启用 Docker `userns-remap`

如需将容器内 UID 映射至宿主机高段非特权 UID（`100000+`）：
1. 在 `/etc/docker/daemon.json` 增加 `"userns-remap": "default"` 并重启 Docker。
2. 查看 `/etc/subuid`（通常为 `dockremap:100000:65536`），并将各租户目录 `/srv/sandboxes/<user>/home` 属主调整为 `(100000 + USER_UID):(100000 + USER_GID)`。

---

## 日常运维与平滑滚动升级

```bash
# 从 GHCR 拉取最新镜像（GitHub Actions 每周及推送 main 时自动构建）
./sandbox.sh pull
./sandbox.sh up alice             # 仅平滑更新 alice，保留全部 /home/sandbox 数据

# 租户全生命周期管理
sudo ./sandbox.sh add bob --quota 50G
./sandbox.sh up bob
./sandbox.sh restart bob          # 重启自动清理 X11 锁与 Chrome/Antigravity/Orca Singleton 锁
./sandbox.sh status               # 查看所有租户运行状态与磁盘配额占用
./sandbox.sh logs bob sandbox     # 查看桌面日志（或 cloudflared）
./sandbox.sh shell bob            # 以非 root 身份进入 bob 容器终端
./sandbox.sh verify bob           # 实时安全隔离自检
./sandbox.sh down bob             # 停止实例（保留用户数据）
sudo ./sandbox.sh remove bob --purge-data  # 下线并彻底清理租户与配额盘（需二次确认）
```

---

## 容量规划与上线安全清单

### 不同 VPS 规格建议配置

| VPS 规格 | 建议并发用户数 | 单用户 `MEM_LIMIT` / `SHM_SIZE` | 单用户 `DISK_QUOTA_SIZE` | 宿主机 Swap |
| :--- | :---: | :---: | :---: | :---: |
| **16 GB 内存 / 200 GB 硬盘** | 3 用户 | `4g` / `1g`（`memswap_limit: 5g`） | `50G` | `4G` |
| **8 GB 内存 / 100 GB 硬盘** | 2 用户 | `3g` / `512m`（`memswap_limit: 4g`） | `30G` | `4G` |

### 上线前安全检查清单

- [ ] `sudo ufw status` 仅放行宿主机管理 SSH，无任何业务端口暴露。
- [ ] `sudo ./scripts/setup-host-firewall.sh status` 显示 `AIBOX-ISOLATION` 与 `AIBOX-HOST-INPUT` 生效，且 `aibox-firewall.service` 已启用。
- [ ] `./sandbox.sh verify <user>` 全部 `[PASS]`（0 宿主机端口、非 root UID、`CapEff=0`、`NoNewPrivs=1`、`cloudflared` 只读零挂载、环境变量无密钥泄漏、容器内无 `sudo`）。
- [ ] 在容器内验证隔离：
  - `curl -m 3 http://169.254.169.254/latest/meta-data/` 超时或被拒；
  - `curl -m 3 -k https://172.30.2.2:6901`（其他租户网段）超时或被拒；
  - `nc -zv -w 3 172.30.1.1 22`（宿主机网关 SSH）超时或被拒。
- [ ] 每个 Cloudflare Access Application 均仅放行单个用户邮箱，无通配符放行策略。
- [ ] 所有 `users/*.env` 权限为 `0600` 且已被 `.gitignore` 忽略。

---

## 开源协议

基于 [MIT License](LICENSE) 开源。
