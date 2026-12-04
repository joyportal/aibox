我想从头构建一个**极简、安全优先的多用户 Docker AI Agent 沙箱项目**，部署在一台 **欧洲/美国 VPS（16GB 内存 / 200GB 硬盘）** 上，支持 **2~3 个互不相关的独立用户**（并能方便扩展到更多用户）各自拥有完全隔离的容器环境，通过 **Cloudflare Tunnel (`cloudflared`) + Cloudflare Zero Trust Access** 提供安全的 Web（及可选 SSH）访问。

在开始写代码前，先和我确认以下 3 个选型问题（若我直接让你按默认方案执行，则采用括号内的默认值）：
1. **需要的 Agent 列表**（默认：Claude Code + OpenCode，或按我指定的 Antigravity IDE / Codex / agy）
2. **是否需要图形桌面**（默认：需要，采用 Ubuntu 24.04 + XFCE4/Openbox + KasmVNC；如果只用 CLI Agent，可改为无桌面 SSH / Web Terminal 方案）
3. **Cloudflare Tunnel 组织方式**（默认：方案 A —— 每个用户独立的 Compose 实例 + 独立轻量 `cloudflared` Sidecar，隔离最彻底、增删用户互不影响；若想在 Cloudflare 后台只维护 1 个 Tunnel，则选方案 B —— 1 个共享 `cloudflared` Hub 分别接入每个用户的隔离网络）

---

### 核心架构与多用户扩展设计

1. **一套公共镜像 + 每用户独立实例（最省空间、最好扩展）**
   - 所有用户共享同一份只读基础镜像（`Dockerfile` 构建一次，省硬盘），每个用户只需维护一份独立配置（如 `users/<username>.env`）。
   - 提供极简运维脚本（如 `./sandbox.sh up|down|restart|status|add <user>`），本质封装 `docker compose -p sg-<user> --env-file users/<user>.env ...`，避免复杂的自定义 CLI 框架。
   - 新增/删除/重启某个用户时，完全不影响其他正在运行的用户容器。

2. **严格的多租户网络隔离（核心：防止用户间横向互访）**
   - **严禁把多个用户的沙箱容器放在同一个 Docker bridge 网络中**，否则用户 A 可绕过 Cloudflare Access 直接访问用户 B 的容器端口。
   - **默认架构（每用户独立 Stack）**：
     - 每个用户通过 `docker compose -p sg-<user>` 拥有独立的默认内部网络、`sandbox` 容器与 `cloudflared` Sidecar 容器（单个 `cloudflared` 仅约 30MB 内存，3 个用户总计不到 100MB）。
     - `cloudflared` 独立容器独占该用户的 `TUNNEL_TOKEN`，启用 `read_only: true`、`cap_drop: [ALL]`、`security_opt: [no-new-privileges:true]`，且**不挂载**任何工作区或用户数据。
     - `sandbox` 容器**严禁向宿主机暴露任何 `0.0.0.0` 端口**（VPS 上默认 0 端口对外暴露，VPS 防火墙可关闭除管理入口外的所有入站端口）。
   - **VPS 出站与内网隔离（防探测宿主机/云元数据/其他租户网段）**：
     - 在 README / 初始化脚本中提供宿主机 `DOCKER-USER` 防火墙（iptables/nftables）规则，阻止沙箱容器访问云厂商元数据地址（`169.254.169.254`）、宿主机内网/管理端口以及其他用户容器网段，仅放行必要的公网出站。

3. **Cloudflare Zero Trust Access 精细鉴权**
   - 每个用户分配独立子域名（如 `u1.example.com`、`u2.example.com`、`u3.example.com`）。
   - 每个子域名配置**独立的 Cloudflare Access Application**，策略仅放行该用户本人邮箱/身份（禁止用通配符策略让不同用户互通）。
   - 容器内 KasmVNC 仍配置每用户独立的强随机密码作为第二道防线（禁止硬编码默认密码，禁止将密码明文落盘到日志）。
   - 若启用 SSH：构建阶段删除 `/etc/ssh/ssh_host_*_key*` 并在首次启动动态生成；强制 `PermitRootLogin no`、`PasswordAuthentication no`（仅公钥认证）。

4. **16GB 内存 / 200GB 硬盘的资源配额与防“吵闹邻居”**
   - **内存与 CPU 配额**（以 3 并发用户为例，需预留 ~4GB 给宿主机 OS 与缓存）：
     - 每用户默认限制 `mem_limit: 4g`（可配置 `memswap_limit` 防止触发宿主机 OOM）、`shm_size: 512m`（或 `1g`）、`cpus: '2.0'`、`pids_limit: 1024`、`ulimits.core: 0`（防 Chrome/Electron 崩溃写爆硬盘）。
   - **磁盘配额隔离（200GB 硬盘非常关键）**：
     - 避免单个用户写满 200GB 拖垮整台 VPS：提供每用户固定上限的隔离存储方案（例如通过宿主机为每用户创建固定大小的 sparse ext4 镜像文件并 loop 挂载，如每用户 40~50GB，不依赖特定文件系统；或在 XFS `pquota` 环境下使用 Docker `storage_opt`）。
     - 强制配置 Docker 日志轮转：`max-size: "10m"`、`max-file: "3"`。

5. **严格的宿主机与租户间权限隔离（防止容器逃逸）**
   - **不同用户使用不同的宿主机 UID/GID**（如 `2001`、`2002`、`2003`）以及独立数据目录（`/srv/sandboxes/<user>/`），条件允许时在 README 中说明启用 Docker `userns-remap` 的配置方式。
   - **禁止挂载宿主机 `~/.gitconfig`、`SSH_AUTH_SOCK`、`~/.ssh`、`~/.gemini` 等任何宿主机配置或凭证**。
   - **容器内最小权限**：
     - `cap_drop: [ALL]`，仅按最小必需添加 capabilities；
     - 依赖在 `Dockerfile` 构建期装好，运行时以非 root 普通用户执行，**禁止给容器用户配置 `NOPASSWD:ALL` 免密 sudo**；
     - 禁止在沙箱容器内安装闭源远控客户端（如 UU 远程等）或运行高特权服务；
     - 不在镜像或快照中残留明文密码/Token。

6. **供应链安全与桌面避坑细节**
   - 基础镜像使用 `@sha256:` 摘要锁定（如 `ubuntu:24.04@sha256:...`）。
   - 第三方安装包（如 KasmVNC `.deb`、IDE/CLI 发行包）尽量锁定版本并做 `sha256sum` / `sha512sum` 校验，减少无校验 `curl | bash` 和非官方 PPA。
   - KasmVNC：构建期删除默认 `ssl-cert-snakeoil` 证书/私钥并在启动时按实例生成；预写入 `~/.vnc/.de-was-selected` 避免阻塞；重启时清理 X11 锁和 Chrome `Singleton*` 锁。
   - 若启用 GUI 桌面：Chrome / Chromium / Electron 提供 `--no-sandbox --disable-dev-shm-usage` 包装脚本并注册为 `x-www-browser`，保证 OAuth 登录与深链回调正常；不要使用明文 TigerVNC / noVNC。

---

### 期望交付物
请先和我确认上述 3 个选型问题，然后设计并生成完整的项目骨架：
1. `Dockerfile`（共享基础镜像，清晰分层、带校验与注释）
2. `docker-compose.yml`（参数化的单用户模板，通过 `-p sg-<user>` 与 `--env-file users/<user>.env` 轻松多开）
3. `rootfs/` 启动脚本、桌面与浏览器配置
4. `users/user.env.example`、`sandbox.sh`（一键新增用户、分配独立限额存储、启停与状态查看）与 `.gitignore`
5. `README.md`：包含 **VPS 初始化与 `DOCKER-USER` 隔离防火墙配置**、**每用户磁盘限额配置**、**Cloudflare Tunnel + Zero Trust Access 逐用户分域授权步骤**、以及 **16G/200G 多开容量规划与运维清单**
