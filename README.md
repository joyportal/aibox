# AIBox — 极简、安全优先的多用户 Docker AI Agent 沙箱

面向单台 **16GB 内存 / 200GB 硬盘 VPS** 的多租户 AI Agent 隔离沙箱方案，支持 **2~3+ 个互不相关的独立用户**各自拥有完全隔离的图形桌面与 AI Agent 开发环境，通过 **Cloudflare Tunnel (`cloudflared`) + Cloudflare Zero Trust Access** 实现 **VPS 0 业务端口对外暴露** 的安全访问。

---

## 选型与核心特性

| 维度 | 方案 |
| :--- | :--- |
| **共享基础镜像** | `Ubuntu 24.04`（`@sha256:` 摘要锁定）+ `XFCE4` + `KasmVNC`（强制 HTTPS/WSS，无明文 VNC） |
| **预装浏览器 & IDE** | Google Chrome Stable（官方签名 APT 源）+ Antigravity IDE（官方签名 APT 源），均带 `--no-sandbox --disable-dev-shm-usage` 包装器并注册为 `x-www-browser` 与深链处理器 |
| **预装 AI Agent** | **Claude Code (`claude`)**、**OpenCode (`opencode`)**、**Codex CLI (`codex`)**、**Pi (`pi`)**、**Antigravity IDE (`antigravity`) + `agy` CLI** |
| **Cloudflare 组织方式** | **方案 A（每用户独立 Stack + 独立 `cloudflared` Sidecar）**：单用户 `cloudflared` 仅约 30MB 内存，启用 `read_only: true`、`cap_drop: [ALL]`、零挂载；增删重启互不影响 |
| **网络多租户隔离** | 每用户独立 Docker Bridge (`br-sg<uid>`, 专属 `/28` 子网 `172.30.<N>.0/28`) + 宿主机 `DOCKER-USER` / `INPUT` 防火墙（阻断跨租户互访、云元数据 `169.254.169.254`、宿主机内网/管理端口） |
| **权限与存储隔离** | 每用户独立宿主机 UID/GID (`2001`, `2002`, `2003`...) + `0700` 独立目录 + 固定上限 Sparse ext4 Loop 磁盘配额；运行时以非 root 执行（`CapEff=0`、`NoNewPrivs=1`、无 `sudo`） |

### 架构拓扑（方案 A）

```text
Internet
  │
  ├─► [Cloudflare Zero Trust Access: alice.example.com]  (仅放行 alice@...)
  │        └─► Tunnel A ──► sg-alice-cloudflared (read_only, 0 mounts, cap_drop ALL)
  │                              └─► br-sg2001 (172.30.1.0/28) ──► sg-alice-sandbox:6901 (HTTPS, UID 2001, 50G ext4)
  │
  ├─► [Cloudflare Zero Trust Access: bob.example.com]    (仅放行 bob@...)
  │        └─► Tunnel B ──► sg-bob-cloudflared   (read_only, 0 mounts, cap_drop ALL)
  │                              └─► br-sg2002 (172.30.2.0/28) ──► sg-bob-sandbox:6901   (HTTPS, UID 2002, 50G ext4)
  │
  └─► [Cloudflare Zero Trust Access: carol.example.com]  (仅放行 carol@...)
           └─► Tunnel C ──► sg-carol-cloudflared (read_only, 0 mounts, cap_drop ALL)
                                 └─► br-sg2003 (172.30.3.0/28) ──► sg-carol-sandbox:6901 (HTTPS, UID 2003, 50G ext4)

宿主机 DOCKER-USER / INPUT 防火墙：
  ✘ 禁止 172.30.0.0/16 跨租户互通
  ✘ 禁止访问云厂商元数据 (169.254.0.0/16, fd00:ec2::254, fe80::/10)
  ✘ 禁止访问宿主机任何端口 (INPUT DROP) 及 RFC1918 / Tailscale 内网
  ✔ 仅放行公网出站 (LLM API / GitHub / npm / Cloudflare Edge)
```

---

## 目录结构

```text
.
├── Dockerfile                         # 单一共享只读基础镜像（所有用户共用，省硬盘）
├── docker-compose.yml                 # 参数化单用户模板（sandbox + cloudflared sidecar）
├── docker-compose.ssh.yml             # 可选：启用 ENABLE_SSH=true 时自动加载的加固 SSH 叠加配置
├── sandbox.sh                         # 极简运维脚本（封装 docker compose -p sg-<user>）
├── users/
│   └── user.env.example               # 租户配置模板（真实 users/*.env 已加入 .gitignore）
├── rootfs/
│   ├── etc/kasmvnc/kasmvnc.yaml       # KasmVNC 强制 HTTPS 配置（按实例生成 TLS 证书）
│   ├── etc/ssh/sshd_config.d/         # 加固 SSH 配置（仅公钥、禁 root、端口 2222）
│   ├── etc/xdg/xfce4/.../xfwm4.xml    # 关闭窗口合成器，降低内存与 CPU 占用
│   └── usr/local/bin/
│       ├── entrypoint.sh              # 短暂 root 对齐 UID/GID -> 设 VNC 密码 -> 清环境变量 -> exec setpriv 永久降权
│       ├── start-session.sh           # 非 root 启动：清理 X11/Chrome 锁 -> 生成独立证书 -> 启动 KasmVNC + XFCE4
│       ├── chrome-sandbox-wrapper     # Google Chrome 容器安全包装脚本（注册为 x-www-browser）
│       └── antigravity-sandbox-wrapper# Antigravity IDE Electron 包装脚本
└── scripts/
    ├── setup-host-firewall.sh         # 宿主机 DOCKER-USER + INPUT 隔离防火墙及 systemd 持久化
    ├── manage-quota-disk.sh           # 每用户固定上限 Sparse ext4 Loop 磁盘配额管理
    └── update-pins.sh                 # 拉取并写入上游真实 SHA256 校验文件（.build-pins.env）
```

---

## 一、VPS 初始化与宿主机安全加固

> 以下步骤在全新 Ubuntu 24.04 VPS 上执行一次即可。

### 1. 基础环境与 Docker 安装

```bash
sudo apt-get update && sudo apt-get upgrade -y
sudo apt-get install -y ca-certificates curl gnupg openssl ufw iptables jq

# 安装官方 Docker Engine 与 Compose 插件
# 参考 https://docs.docker.com/engine/install/ubuntu/
curl -fsSL https://get.docker.com | sudo sh
sudo systemctl enable --now docker
```

### 2. 配置宿主机入站防火墙（关闭除管理 SSH 外的所有端口）

沙箱全部流量经 Cloudflare Tunnel **出站**建立，VPS 对公网不需要开放任何业务端口（如 80 / 443 / 6901）：

```bash
sudo ufw default deny incoming
sudo ufw default allow outgoing
# 仅放行你的宿主机管理 SSH（强烈建议改端口并仅允许密钥登录，或通过 Tailscale/CF Tunnel 管理宿主机）
sudo ufw allow 22/tcp comment 'Host Admin SSH'
sudo ufw enable
sudo ufw status verbose
```

### 3. 配置 `DOCKER-USER` 与 `INPUT` 多租户隔离防火墙（关键）

Docker 的端口转发和桥接转发会绕过 UFW 默认链，**必须**通过 `DOCKER-USER` 和 `INPUT` 阻止容器探测云元数据、宿主机端口和其他租户网段：

```bash
sudo ./scripts/setup-host-firewall.sh apply --install-systemd
sudo ./scripts/setup-host-firewall.sh status
```

- 该脚本会自动安装 `aibox-firewall.service`（依赖 `docker.service` 启动后执行），确保 VPS 重启或 Docker 重启后规则自动生效。
- 所有租户均从 `172.30.0.0/16` 分配 `/28` 子网（网桥名 `br-sg<UID>`），后续新增用户**无需修改防火墙规则**即可自动受保护。

### 4. 配置 Docker 全局日志与存储（可选：启用 `userns-remap`）

编辑 `/etc/docker/daemon.json`：

```json
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "10m",
    "max-file": "3"
  },
  "live-restore": true
}
```

#### （进阶可选）启用 Docker `userns-remap` 进一步降低内核逃逸面

若你希望容器内的 UID 映射至宿主机高段非特权 UID（例如 `100000+`）：

1. 在 `/etc/docker/daemon.json` 增加 `"userns-remap": "default"` 并执行 `sudo systemctl restart docker`。
2. 查看映射起始 UID（通常为 `dockremap:100000:65536`）：
   ```bash
   grep dockremap /etc/subuid /etc/subgid
   ```
3. 注意宿主机挂载目录 `/srv/sandboxes/<user>/home` 的属主需调整为 `$(100000 + USER_UID):$(100000 + USER_GID)`（例如 `USER_UID=2001` 对应宿主机 `102001:102001`），且宿主机上不再直接与普通系统 UID 重叠。
4. 若未启用 `userns-remap`，本项目已通过**每用户独立宿主机 UID/GID (`2001/2002/2003`) + `0700` 目录权限 + `cap_drop: ALL` + `no-new-privileges:true` + 无 `sudo` + 独立网络**提供强隔离。

---

## 二、构建共享基础镜像（带供应链校验）

### 1. 拉取并核验上游 SHA256（推荐）

```bash
./scripts/update-pins.sh
# 检查生成的 .build-pins.env，确认 KasmVNC 与 Node.js 的 SHA256
cat .build-pins.env
```

### 2. 构建镜像（本地构建或 GitHub Actions CI 构建）

#### 方式 A：在 VPS 本机构建（一次构建，全员共享）

```bash
# 严格校验模式（Dockerfile 已固化 KasmVNC 1.4.0 与 Node 22.23.5 的 SHA256）
./sandbox.sh build --strict
```

#### 方式 B：用 GitHub Actions 自动构建并推送到 GHCR（推荐，省 VPS 内存与硬盘）

仓库内置 [`.github/workflows/build-image.yml`](.github/workflows/build-image.yml)，推送到 `main`、每周定时或手动触发时，自动执行脚本/Compose 校验、严格 SHA256 构建并推送到 `ghcr.io/<你的用户名>/<仓库名>:latest`（附带 SLSA 构建溯源签名）：

```bash
# 若仓库为 Private，在 VPS 上用含 read:packages 权限的 GitHub PAT 登录一次即可：
echo "<GITHUB_PAT>" | docker login ghcr.io -u <你的GitHub用户名> --password-stdin

# 将 users/<user>.env 中的 SANDBOX_IMAGE 改为 GHCR 镜像后直接拉取并滚动重启：
docker pull ghcr.io/<你的GitHub用户名>/<仓库名>:latest
./sandbox.sh up alice
```

> 也可以通过 `--build-arg INSTALL_ANTIGRAVITY_IDE=0` 等开关按需裁剪单个 Agent，详见 [`Dockerfile`](Dockerfile)。

---

## 三、每用户磁盘配额方案（200GB 硬盘防打爆）

### 默认方案：Sparse ext4 Loop 磁盘镜像（推荐，兼容所有文件系统）

`./sandbox.sh add <user> --quota 50G` 会自动调用 `scripts/manage-quota-disk.sh`：
1. 在 `/srv/sandboxes/images/<user>.img` 创建一个固定上限（如 `50G`）的 **sparse 文件**（按实际写入占用宿主机空间，但严格封顶在 50GB，不会拖垮整台 VPS）。
2. 格式化为 ext4（`-m 1` 仅保留 1% 根保留块），以 `loop,nodev,nosuid,noatime,nofail` 挂载到 `/srv/sandboxes/<user>/home`，并自动写入 `/etc/fstab`（带 `# aibox:<user>` 标记，开机自动挂载）。
3. 属主设为该用户独占 UID/GID，权限 `0700`。

常用配额命令：

```bash
sudo ./scripts/manage-quota-disk.sh status
sudo ./scripts/manage-quota-disk.sh umount alice
sudo ./scripts/manage-quota-disk.sh mount alice
```

### 备选方案：XFS `pquota` + Docker `storage_opt`

若 VPS 数据盘为 XFS 且挂载启用了 `pquota`（`/etc/fstab` 加 `uquota,prjquota`），且希望额外限制**容器可写层（`/overlay2`）**大小，可在 `docker-compose.yml` 的 `sandbox` 服务下添加：

```yaml
storage_opt:
  size: 15G
```

（用户主目录数据仍建议保留 Loop 磁盘配额限制 `/home/sandbox`。）

---

## 四、Cloudflare Tunnel + Zero Trust Access 逐用户分域授权

> **核心安全原则**：
> - 每个用户必须拥有**独立子域名**（如 `alice.example.com`、`bob.example.com`、`carol.example.com`）。
> - 每个用户必须拥有**独立 Cloudflare Tunnel**（各自独占 `TUNNEL_TOKEN`，仅注入其专属 `cloudflared` Sidecar）。
> - 每个子域名必须配置**独立的 Cloudflare Access Application**，策略**仅放行该用户本人邮箱**——**严禁使用 `*.example.com` 通配符策略让不同用户互通！**

### 逐用户配置步骤（以 `alice` 为例）

1. **在 VPS 上创建租户配置与 50GB 配额盘**：
   ```bash
   sudo ./sandbox.sh add alice --quota 50G
   ```
   脚本会自动分配 `UID=2001`、`Subnet=172.30.1.0/28`、生成 24 位强随机 `VNC_PASSWORD`，并写入 `users/alice.env`（权限 `0600`）。

2. **创建专属 Cloudflare Tunnel**：
   - 登录 [Cloudflare Zero Trust Dashboard](https://one.dash.cloudflare.com/) → **Networks** → **Tunnels** → **Create a tunnel**。
   - 选择 **Cloudflared**，命名为 `aibox-alice`。
   - 复制生成的 **Tunnel Token**（以 `eyJ...` 开头）。
   - 切到 **Public Hostname** 标签 → **Add a public hostname**：
     - **Subdomain**: `alice` / **Domain**: `example.com`
     - **Service Type**: `HTTPS`
     - **URL**: `sandbox:6901`
     - 展开 **Additional application settings** → **TLS** → 打开 **No TLS Verify**（因为 KasmVNC 在单用户隔离网桥内使用每实例动态生成的自签证书）。

3. **配置专属 Cloudflare Access Application（第一道防线）**：
   - 进入 **Access** → **Applications** → **Add an application** → **Self-hosted**。
   - **Application name**: `AIBox - Alice`
   - **Application domain**: `alice.example.com`（精确子域名，勿用通配符）。
   - **Session Duration**: 建议 `12 hours` 或 `24 hours`。
   - **Policy** → **Add a policy**：
     - Policy name: `Allow Alice Only`
     - Action: `Allow`
     - Include → **Emails**: `alice@yourdomain.com`（仅填该用户本人邮箱）。
   - 保存应用。

4. **填入 Token 并启动该用户栈**：
   ```bash
   sudo nano users/alice.env   # 填入 TUNNEL_TOKEN=eyJ...
   ./sandbox.sh up alice
   ```

5. **运行实时安全隔离自检**：
   ```bash
   ./sandbox.sh verify alice
   ```
   确认全部 `[PASS]`（0 宿主机端口、非 root UID、`CapEff=0`、`NoNewPrivs=1`、`cloudflared` 只读零挂载、环境变量无密码/Token 泄漏、容器内无 `sudo`）。

6. **用户登录桌面（第二道防线）**：
   - 浏览器访问 `https://alice.example.com`，先通过 Cloudflare Access 邮箱一次性验证码/SSO 鉴权。
   - 进入 KasmVNC 登录框，输入：
     - 用户名：`sandbox`
     - 密码：`users/alice.env` 中的 `VNC_PASSWORD`（请通过安全渠道私发给该用户，切勿明文群发或记录到公共日志）。

7. **（可选）为单个用户启用加固 SSH（仅公钥）**：
   - 在 `users/alice.env` 中设置：
     ```env
     ENABLE_SSH=true
     SSH_AUTHORIZED_KEYS=ssh-ed25519 AAAA... alice@laptop
     ```
   - 在 Cloudflare Tunnel 中新增 Public Hostname：`ssh-alice.example.com` → `SSH` → `sandbox:2222`（并为其配置专属 Access Application，仅放行 `alice@yourdomain.com`）。
   - 执行 `./sandbox.sh up alice`（`sandbox.sh` 会自动加载 `docker-compose.ssh.yml`），客户端通过 `cloudflared access ssh` 代理连接。

---

## 五、日常运维命令

```bash
./sandbox.sh add bob --quota 50G   # 新增用户 bob（自动分配 UID 2002 / 172.30.2.0/28，不影响 alice）
./sandbox.sh up bob                # 启动 bob
./sandbox.sh restart bob           # 仅重启 bob（自动清理 X11 锁和 Chrome/Antigravity Singleton 锁）
./sandbox.sh status                # 查看所有租户状态与磁盘配额占用
./sandbox.sh logs bob sandbox      # 查看 bob 的桌面日志
./sandbox.sh logs bob cloudflared  # 查看 bob 的 Tunnel 日志
./sandbox.sh shell bob             # 以非 root 租户身份进入 bob 终端
./sandbox.sh verify bob            # 安全隔离自检
./sandbox.sh down bob              # 停止 bob（保留全部工作区数据）
sudo ./sandbox.sh remove bob --purge-data  # 彻底下线并销毁 bob 的配额盘（需二次输入用户名确认）
```

---

## 六、16GB 内存 / 200GB 硬盘容量规划与运维清单

### 1. 资源预算（以 3 并发用户为例）

| 资源项 | 宿主机预留 / 系统占用 | 单用户配额 | 3 用户合计上限 | 剩余安全缓冲 |
| :--- | :---: | :---: | :---: | :---: |
| **内存 (RAM)** | ~3.5 GB（OS + Docker + 文件缓存） | `4g` (`sandbox`) + `128m` (`cloudflared`) | ~12.4 GB | 宿主机防 OOM（建议额外配 4GB 宿主机 swap） |
| **Swap 上限** | 宿主机配置 4GB swapfile | `memswap_limit: 5g`（含 1G swap） | 3 GB swap 峰值 | 避免单个 Chrome/IDE 触发宿主机 OOM Killer |
| **共享内存 (`/dev/shm`)** | — | `1g`（内存紧张可降为 `512m`） | 计入各容器 `mem_limit` | 防止 Chrome/Electron 渲染进程崩溃 |
| **CPU** | 弹性共享 | `cpus: 2.0` + `0.5` (`cloudflared`) | 限流防吵闹邻居 | 防止单个构建任务卡死其他用户 |
| **进程数 (PIDs)** | — | `1024` + `128` | 3456 | 防 fork bomb 耗尽宿主机 PID 表 |
| **硬盘 (200GB)** | ~35 GB（OS + 单份共享镜像约 6~8GB + 日志/缓存） | `50G` Sparse ext4 配额盘 | 最大 150 GB（按实际写入增长） | ~15 GB 安全余量 |

> **扩展到 4~5 位用户时**：若为低并发场景（并非同时重度跑 Electron IDE），可将单用户 `MEM_LIMIT` 调为 `3g`、`SHM_SIZE=512m`、`DISK_QUOTA_SIZE=35G`；若 4+ 用户同时重度运行 Chrome + Antigravity IDE，建议升级 VPS 至 32GB 内存。

### 2. 上线前安全检查清单

- [ ] VPS 宿主机 UFW 已关闭除管理 SSH 外的全部入站端口（`sudo ufw status`）。
- [ ] `sudo ./scripts/setup-host-firewall.sh status` 显示 `AIBOX-ISOLATION` 与 `AIBOX-HOST-INPUT` 均生效，且 `aibox-firewall.service` 已 enabled。
- [ ] 每个用户均运行 `./sandbox.sh verify <user>` 且 100% `[PASS]`。
- [ ] 在用户容器内测试 `curl -m 3 http://169.254.169.254/latest/meta-data/` 应超时或被拒（验证元数据隔离生效）。
- [ ] 在用户 A 容器内测试访问用户 B 网段 IP（如 `curl -m 3 -k https://172.30.2.2:6901`）应超时或被拒（验证跨租户网络隔离生效）。
- [ ] 在用户容器内测试访问宿主机网关 SSH（如 `nc -zv -w 3 172.30.1.1 22`）应超时或被拒（验证宿主机 `INPUT` 隔离生效）。
- [ ] Cloudflare Access 每个子域名均独立配置且仅放行对应单个邮箱，未配置通配符放行策略。
- [ ] `users/*.env` 权限均为 `0600` 且未被提交到 Git 仓库。
- [ ] 定期更新：每月运行一次 `./scripts/update-pins.sh` + `./sandbox.sh build --strict`，再逐个 `./sandbox.sh up <user>` 平滑滚动升级（不丢用户 `/home/sandbox` 数据）。
