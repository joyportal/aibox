# AIBox — Minimal, Security-First Multi-User Docker AI Agent Sandbox

**English** | [简体中文](README.zh-CN.md)

[![Build and Publish Sandbox Base Image](https://github.com/joyportal/aibox/actions/workflows/build-image.yml/badge.svg)](https://github.com/joyportal/aibox/actions/workflows/build-image.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![Container Image](https://img.shields.io/badge/ghcr.io-joyportal%2Faibox%3Alatest-brightgreen)](https://github.com/joyportal/aibox/pkgs/container/aibox)

A minimal, security-first **multi-tenant Docker AI Agent sandbox** built for running **2–3+ completely isolated users** on a single Linux VPS with **zero public business ports**, exposed exclusively through **Cloudflare Tunnel (`cloudflared`) + Cloudflare Zero Trust Access**.

Pre-built images are published automatically via GitHub Actions with SLSA build provenance attestations — deploy directly by pulling `ghcr.io/joyportal/aibox:latest` with no local build required.

---

## Key Features & Architecture

| Area | Design |
| :--- | :--- |
| **Shared Read-Only Base Image** | `ghcr.io/joyportal/aibox:latest` — `Ubuntu 24.04` (`@sha256:` pinned) + `XFCE4` + `KasmVNC` (HTTPS/WSS only, no plaintext VNC) |
| **Browser & IDEs** | Google Chrome Stable, Google Antigravity IDE (official GPG-signed APT repos), & **Orca IDE** (`stablyai/orca`, SHA256-verified `.deb`), all wrapped with `--no-sandbox --disable-dev-shm-usage` and registered as `x-www-browser` + OAuth deep-link handlers |
| **Pre-Installed AI Agents & Tools** | **Claude Code (`claude`)**, **OpenCode (`opencode`)**, **Codex CLI (`codex`)**, **Pi (`pi`)**, **Antigravity IDE (`antigravity`) + `agy` CLI**, **Herdr (`herdr`) + Herdr Core (`hc`)**, **Tailscale**, plus Node.js 22 LTS, Python 3, Git, `ripgrep`, `fd`, `tmux`, `jq`, `bubblewrap` (`bwrap`), `socat` |
| **Cloudflare Tunnel Topology** | **Per-user independent Compose stack + lightweight `cloudflared` sidecar** (~30MB RAM each; `read_only: true`, `cap_drop: [ALL]`, zero volume mounts). Adding, restarting, or removing one user never affects others |
| **Multi-Tenant Network Isolation** | Dedicated per-user Docker bridge (`br-sg<uid>`, `/28` subnet under `172.30.0.0/16`) + host `DOCKER-USER` / `INPUT` firewall blocking cross-tenant traffic, cloud metadata (`169.254.169.254`), host ports, and private LANs |
| **Privilege & Storage Isolation** | Distinct host UID/GID per user (`2001`, `2002`, `2003`...) + `0700` home dir + fixed-cap sparse ext4 loop disk quota; non-root runtime (`CapEff=0`, `NoNewPrivs=1`, no `sudo`) |

### Topology

```text
Internet
  │
  ├─► [Cloudflare Access: alice.example.com]  (Allow ONLY alice@...)
  │        └─► Tunnel A ──► sg-alice-cloudflared (read_only, 0 mounts, cap_drop ALL)
  │                              └─► br-sg2001 (172.30.1.0/28) ──► sg-alice-sandbox:6901 (HTTPS, UID 2001, ext4 quota)
  │
  ├─► [Cloudflare Access: bob.example.com]    (Allow ONLY bob@...)
  │        └─► Tunnel B ──► sg-bob-cloudflared   (read_only, 0 mounts, cap_drop ALL)
  │                              └─► br-sg2002 (172.30.2.0/28) ──► sg-bob-sandbox:6901   (HTTPS, UID 2002, ext4 quota)
  │
  └─► [Cloudflare Access: carol.example.com]  (Allow ONLY carol@...)
           └─► Tunnel C ──► sg-carol-cloudflared (read_only, 0 mounts, cap_drop ALL)
                                 └─► br-sg2003 (172.30.3.0/28) ──► sg-carol-sandbox:6901 (HTTPS, UID 2003, ext4 quota)

Host DOCKER-USER / INPUT Firewall:
  ✘ Blocks all cross-tenant traffic inside 172.30.0.0/16
  ✘ Blocks cloud instance metadata (169.254.0.0/16, fd00:ec2::254, fe80::/10)
  ✘ Blocks all host ports (INPUT DROP on br-sg+) & RFC1918 / Tailscale subnets
  ✔ Allows public internet egress only (LLM APIs, GitHub, npm, Cloudflare Edge)
```

---

## Project Structure

```text
.
├── Dockerfile                              # Shared read-only base image (Ubuntu 24.04 + XFCE4 + KasmVNC + IDEs + Agents)
├── docker-compose.yml                      # Parameterized per-user stack (sandbox + cloudflared sidecar)
├── docker-compose.ssh.yml                  # Optional overlay: hardened pubkey-only OpenSSH (ENABLE_SSH=true)
├── docker-compose.tailscale.yml            # Optional overlay: Tailscale kernel TUN mode (TAILSCALE_MODE=tun)
├── sandbox.sh                              # Minimal ops wrapper around `docker compose -p sg-<user>`
├── users/user.env.example                  # Per-tenant configuration template (users/*.env is gitignored)
├── rootfs/
│   ├── etc/kasmvnc/kasmvnc.yaml            # KasmVNC HTTPS-only config (per-instance self-signed TLS cert)
│   ├── etc/ssh/sshd_config.d/              # Hardened sshd config (port 2222, pubkey-only, PermitRootLogin no)
│   ├── etc/xdg/xfce4/.../xfwm4.xml         # Compositor disabled for smoother low-overhead VNC
│   └── usr/local/bin/
│       ├── entrypoint.sh                   # Brief root UID/GID + VNC/SSH/Tailscale setup -> exec setpriv (non-root)
│       ├── start-session.sh                # Non-root desktop launcher (lock cleanup, TLS cert gen, KasmVNC + XFCE4)
│       ├── chrome-sandbox-wrapper          # Container-safe Chrome wrapper (registered as x-www-browser)
│       ├── antigravity-sandbox-wrapper     # Container-safe Antigravity IDE Electron wrapper
│       └── orca-sandbox-wrapper            # Container-safe Orca IDE Electron wrapper
├── scripts/
│   ├── setup-host-firewall.sh              # Host DOCKER-USER + INPUT multi-tenant isolation (+ systemd unit)
│   ├── manage-quota-disk.sh                # Per-tenant fixed-cap sparse ext4 loop disk quota manager
│   └── update-pins.sh                      # Upstream SHA256 checksum refresh helper
└── .github/workflows/build-image.yml       # Automated CI lint, strict SHA256 build, GHCR push & SLSA attestation
```

---

## Quick Start (Pull from GHCR — No Build Needed)

### 1. Prepare the VPS (One-Time Setup)

On a fresh Ubuntu 24.04 (`amd64`) VPS:

```bash
# Install prerequisites & Docker
sudo apt-get update && sudo apt-get install -y ca-certificates curl gnupg openssl ufw iptables jq fail2ban git
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sudo sh
sudo systemctl enable --now docker

# Clone repository
sudo git clone https://github.com/joyportal/aibox.git /opt/aibox
cd /opt/aibox
```

### 2. Harden the VPS Host (One-Time Setup)

```bash
# Optional: Add a 4GB swapfile as OOM safety net
if ! swapon --show | grep -q .; then
  sudo fallocate -l 4G /swapfile && sudo chmod 600 /swapfile
  sudo mkswap /swapfile && sudo swapon /swapfile
  echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab
fi

# Close all public inbound ports except rate-limited admin SSH
sudo ufw default deny incoming
sudo ufw default allow outgoing
sudo ufw limit 22/tcp comment 'Host Admin SSH'
sudo ufw --force enable

# Enforce multi-tenant DOCKER-USER + INPUT isolation (persists across reboots via systemd)
sudo ./scripts/setup-host-firewall.sh apply --install-systemd
sudo ./scripts/setup-host-firewall.sh status
```

> **Host SSH tip**: Ensure key-only login (`PermitRootLogin prohibit-password`, `PasswordAuthentication no`) in `/etc/ssh/sshd_config.d/00-hardening.conf` and enable `fail2ban` for `sshd`.

### 3. Pull the Pre-Built Shared Image from GHCR

```bash
cd /opt/aibox
./sandbox.sh pull
```

*(Optional) Verify the official GitHub Actions SLSA provenance attestation before running:*

```bash
gh attestation verify oci://ghcr.io/joyportal/aibox:latest --owner joyportal
```

*(Optional) If you prefer building locally or customizing included agents:*

```bash
./scripts/update-pins.sh        # Optional: refresh SHA256 pins
./sandbox.sh build --strict     # Builds and tags ghcr.io/joyportal/aibox:latest locally
```

### 4. Provision a Tenant & Connect Cloudflare Tunnel

```bash
# 1. Create isolated tenant (allocates UID 2001, subnet 172.30.1.0/28, random strong VNC password, 50G ext4 quota disk)
sudo ./sandbox.sh add alice --quota 50G

# 2. Paste alice's dedicated Cloudflare Tunnel Token into TUNNEL_TOKEN=
sudo nano users/alice.env

# 3. Start alice's isolated stack & run live security audit
./sandbox.sh up alice
./sandbox.sh verify alice
```

---

## Cloudflare Tunnel + Zero Trust Access Setup (Per User)

> **Critical security rules**:
> - Assign every user a **dedicated subdomain** (`alice.example.com`, `bob.example.com`, `carol.example.com`).
> - Create a **dedicated Cloudflare Tunnel** per user (unique `TUNNEL_TOKEN` injected only into that user's `cloudflared` sidecar).
> - Create a **dedicated Cloudflare Access Application** per subdomain allowing **ONLY that user's email** — **never use a wildcard `*.example.com` Access policy across tenants**.

For each user (e.g., `alice`):

1. **Create a Tunnel** in [Cloudflare Zero Trust](https://one.dash.cloudflare.com/) → **Networks** → **Tunnels** → **Create a tunnel** (`Cloudflared`, name `aibox-alice`), and copy the **Tunnel Token** into `users/alice.env`.
2. **Add a Public Hostname** on that tunnel:
   - **Subdomain / Domain**: `alice.example.com`
   - **Service Type**: `HTTPS`
   - **URL**: `sandbox:6901`
   - **Additional application settings → TLS → Enable `No TLS Verify`** *(required because KasmVNC generates a unique self-signed TLS certificate per tenant inside the private bridge)*.
3. **Create a Self-Hosted Access Application** under **Access → Applications**:
   - **Domain**: `alice.example.com` (exact hostname)
   - **Policy**: `Allow` → **Include Emails**: `alice@yourdomain.com` only.
4. **User Login (Two Layers of Auth)**:
   - Visit `https://alice.example.com` → authenticate via Cloudflare Access.
   - Sign into KasmVNC with `VNC_USER` (defaults to the tenant username, e.g., `alice`) and the auto-generated `VNC_PASSWORD` from `users/alice.env` (share via a secure channel; never log it).
5. **(Optional) Per-User Hardened Pubkey-Only SSH**:
   - Set `ENABLE_SSH=true` and `SSH_AUTHORIZED_KEYS=ssh-ed25519 ...` in `users/alice.env`.
   - Add a Tunnel Public Hostname `ssh-alice.example.com` → `SSH` → `sandbox:2222` with its own single-email Access Application.
   - Run `./sandbox.sh up alice` (`sandbox.sh` automatically loads `docker-compose.ssh.yml` with `SYS_CHROOT` only for SSH-enabled users).
6. **(Optional) Per-User Tailscale (via `.env`)**:
   - Pre-installed from Tailscale's official signed APT repo (`tailscale` + `tailscaled`), disabled by default (`ENABLE_TAILSCALE=false`).
   - Enable in `users/alice.env`:
     ```env
     ENABLE_TAILSCALE=true
     TAILSCALE_MODE=tun                 # tun (transparent tailscale0 + MagicDNS) or userspace (zero extra caps, SOCKS5 :1055 / HTTP :1056)
     TAILSCALE_AUTHKEY=tskey-auth-...   # optional headless login (scrubbed from desktop env); omit to run `tailscale up` interactively
     TAILSCALE_HOSTNAME=alice-sandbox
     TAILSCALE_EXTRA_ARGS=              # optional, e.g. --accept-routes
     ```
   - Run `./sandbox.sh up alice` (`sandbox.sh` auto-loads `docker-compose.tailscale.yml` only for `tun` mode; state persists in `/home/sandbox/.tailscale/`).

---

## Per-User Disk Quotas & Optional Host Hardening

### Fixed-Cap Sparse ext4 Loop Disks (Default — Works on Any Filesystem)

`./sandbox.sh add <user> --quota 50G` calls [`scripts/manage-quota-disk.sh`](scripts/manage-quota-disk.sh) to:
- Create a fixed-size sparse ext4 image at `/srv/sandboxes/images/<user>.img` (`chmod 0600`) that only consumes actual written space while enforcing a hard cap.
- Mount it at `/srv/sandboxes/<user>/home` (`loop,nodev,nosuid,noatime,nofail`), owned by `<uid>:<gid>` with mode `0700`, and persist it in `/etc/fstab`.

```bash
sudo ./scripts/manage-quota-disk.sh status
```

*Alternative*: On XFS with `pquota`, you can additionally cap each container's writable overlay layer via `storage_opt: { size: 15G }` in `docker-compose.yml`.

### Optional: Docker `userns-remap`

To remap container UIDs to unprivileged host sub-UIDs (`100000+`):
1. Add `"userns-remap": "default"` to `/etc/docker/daemon.json` and restart Docker.
2. Check `/etc/subuid` (usually `dockremap:100000:65536`) and chown each tenant directory `/srv/sandboxes/<user>/home` to `(100000 + USER_UID):(100000 + USER_GID)`.

---

## Daily Operations & Rolling Updates

```bash
# Pull the newest image built by GitHub Actions (built weekly + on main pushes)
./sandbox.sh pull
./sandbox.sh up alice             # Rolling recreate for alice only (preserves /home/sandbox)

# Tenant lifecycle
sudo ./sandbox.sh add bob --quota 50G
./sandbox.sh up bob
./sandbox.sh restart bob          # Auto-cleans X11 & Chrome/Antigravity/Orca Singleton locks
./sandbox.sh status               # Overview of all tenants & disk usage
./sandbox.sh logs bob sandbox     # Tail desktop logs (or cloudflared)
./sandbox.sh shell bob            # Non-root bash shell inside bob's sandbox
./sandbox.sh verify bob           # Live security isolation self-check
./sandbox.sh down bob             # Stop stack, keep tenant data
sudo ./sandbox.sh remove bob --purge-data  # Permanently remove tenant & quota disk
```

---

## Capacity Planning & Pre-Flight Security Checklist

### Resource Sizing Guide

| VPS Tier | Suggested Concurrent Users | Per-User `MEM_LIMIT` / `SHM_SIZE` | Per-User `DISK_QUOTA_SIZE` | Host Swap |
| :--- | :---: | :---: | :---: | :---: |
| **16 GB RAM / 200 GB Disk** | 3 users | `4g` / `1g` (`memswap_limit: 5g`) | `50G` | `4G` |
| **8 GB RAM / 100 GB Disk** | 2 users | `3g` / `512m` (`memswap_limit: 4g`) | `30G` | `4G` |

### Security Verification Checklist

- [ ] `sudo ufw status` shows only admin SSH open (zero business ports exposed).
- [ ] `sudo ./scripts/setup-host-firewall.sh status` shows `AIBOX-ISOLATION` + `AIBOX-HOST-INPUT` active and `aibox-firewall.service` enabled.
- [ ] `./sandbox.sh verify <user>` passes 100% (`0` host ports, non-root UID, `CapEff=0`, `NoNewPrivs=1`, `cloudflared` read-only with 0 mounts, no leaked env secrets, no `sudo`).
- [ ] Inside a sandbox container:
  - `curl -m 3 http://169.254.169.254/latest/meta-data/` times out / fails.
  - `curl -m 3 -k https://172.30.2.2:6901` (another tenant's subnet) times out / fails.
  - `nc -zv -w 3 172.30.1.1 22` (host gateway SSH) times out / fails.
- [ ] Every Cloudflare Access Application enforces a single-user email policy (no wildcard tenant access).
- [ ] `users/*.env` files are mode `0600` and gitignored.

---

## License

Released under the [MIT License](LICENSE).
