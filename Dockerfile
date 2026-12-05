# syntax=docker/dockerfile:1.7

# ==============================================================================
# Multi-User Security-First AI Agent Sandbox Base Image
# ==============================================================================
# OS:        Ubuntu 24.04 LTS (pinned by multi-arch manifest digest)
# Desktop:   XFCE4 + KasmVNC (HTTPS/WSS only, no plaintext TigerVNC/noVNC)
# Browser:   Google Chrome Stable (official signed APT repo, --no-sandbox wrapper)
# Runtime:   Node.js 22 LTS (SHA256 verified), Python 3, Git, ripgrep, fd, jq, tmux, bubblewrap, socat
# Agents:    Claude Code, OpenCode, Codex CLI, Pi, Antigravity IDE + agy CLI
#
# Supply-chain note:
#   Run ./scripts/update-pins.sh before building to inspect/refresh upstream
#   digests and populate KasmVNC SHA256. Pass STRICT_CHECKSUMS=1 to require
#   explicit SHA256 for KasmVNC during CI/production builds.
# ==============================================================================

FROM ubuntu:24.04@sha256:562111b88caa79c71391c0c4d3c2114a7d5c35915c20561fd893cb1e07929e6b

ARG DEBIAN_FRONTEND=noninteractive
ARG TARGETARCH=amd64

# Pinned runtime & package versions
ARG NODE_VERSION=22.23.5
ARG NODE_SHA256_AMD64=cdeb8670a0c81f51b4dc4ac61919f9b1ad917b304bf8221eb939570663d240f8
ARG NODE_SHA256_ARM64=2babb9eb5264860d540849f4b064a6fbdebcdc323657d9d382ce23d313fd5e09

ARG KASMVNC_VERSION=1.4.0
# Verified SHA256 for kasmvncserver_noble_1.4.0_amd64.deb (refresh via ./scripts/update-pins.sh)
ARG KASMVNC_SHA256=12bac6014149c5fdee75f0d403785aaa3e5dd4ea222de73253a5d4181bc9567e

ARG ORCA_VERSION=1.4.290
ARG ORCA_SHA256_AMD64=ba2c8d8a12b856e419198d00f5f32eace11e0dfce3073e17f73190ed1ca1f3cf
ARG ORCA_SHA256_ARM64=451ee1910c668c3ab81a66caed33e288a7ade7dfd599a90b2e1df0dda93dc160

ARG HERDR_VERSION=0.9.5
ARG HERDR_SHA256_AMD64=14d9e8bc8b4a9e0118d77c32266f76d461f09b40342eb23752960bd89f59929d
ARG HERDR_SHA256_ARM64=17d7536f2da50859523680ef279dffcac8e4a235f4e46fe8da6c2ec44141897c

ARG HC_VERSION=0.1.23
ARG HC_SHA256_AMD64=c2779a183d8dae5183e08a3492b7fcb24e95d5da26386428365a884a9c02066d
ARG HC_SHA256_ARM64=7ea2d4a3ed1d5b8b93331f72666aabf6e219dc73c1791a84ab4ff4a6ef93483d

ARG STRICT_CHECKSUMS=1

# Optional toggles for AI agents & IDEs (all enabled by default)
ARG INSTALL_CLAUDE_CODE=1
ARG INSTALL_OPENCODE=1
ARG INSTALL_CODEX=1
ARG INSTALL_PI=1
ARG INSTALL_ANTIGRAVITY_IDE=1
ARG INSTALL_AGY_CLI=1
ARG INSTALL_ORCA_IDE=1
ARG INSTALL_TAILSCALE=1
ARG INSTALL_HERDR=1

# Default non-root user inside the container (UID/GID aligned at runtime to host USER_UID/USER_GID)
ARG SANDBOX_USER=sandbox
ARG SANDBOX_DEFAULT_UID=2000
ARG SANDBOX_DEFAULT_GID=2000

ENV LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=UTC \
    HOME=/home/sandbox \
    DISABLE_AUTOUPDATER=1 \
    PATH="/usr/local/bin:/usr/bin:/bin"

# ------------------------------------------------------------------------------
# Layer 1: Base system utilities, security tools, Python & dev toolchain
# (Note: intentionally NO sudo package installed to prevent privilege escalation)
# ------------------------------------------------------------------------------
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      ca-certificates \
      curl \
      gnupg \
      xz-utils \
      openssl \
      locales \
      tzdata \
      git \
      git-lfs \
      openssh-client \
      openssh-server \
      jq \
      ripgrep \
      fd-find \
      tmux \
      vim-tiny \
      nano \
      unzip \
      zip \
      tar \
      bubblewrap \
      socat \
      build-essential \
      pkg-config \
      python3 \
      python3-pip \
      python3-venv \
      xdg-utils \
      desktop-file-utils \
      dbus-x11 \
      libnss3 \
      libatk1.0-0t64 \
      libatk-bridge2.0-0t64 \
      libcups2t64 \
      libdrm2 \
      libxkbcommon0 \
      libxcomposite1 \
      libxdamage1 \
      libxfixes3 \
      libxrandr2 \
      libgbm1 \
      libasound2t64 \
      libsecret-1-0 \
      fonts-noto-core \
      fonts-noto-cjk \
      fonts-noto-color-emoji \
      fonts-jetbrains-mono; \
    ln -sf /usr/bin/fdfind /usr/local/bin/fd; \
    # Verify Linux agent sandbox prerequisites (Codex CLI & Claude Code) and ensure non-setuid
    command -v bwrap >/dev/null; \
    bwrap --version; \
    test ! -u /usr/bin/bwrap; \
    command -v socat >/dev/null; \
    # Security: remove build-time SSH host keys (regenerated per user on first start if SSH enabled)
    rm -f /etc/ssh/ssh_host_*_key*; \
    mkdir -p /run/sshd /etc/ssh/authorized_keys; \
    # Security: lock root password & ensure sudo is absent
    passwd -l root; \
    apt-get purge -y sudo || true; \
    rm -rf /var/lib/apt/lists/*

# ------------------------------------------------------------------------------
# Layer 2: XFCE4 Desktop Environment (lean, no screensaver/power-manager bloat)
# ------------------------------------------------------------------------------
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
      xfce4 \
      xfce4-terminal \
      xfce4-clipman-plugin \
      mousepad \
      thunar \
      adwaita-icon-theme \
      x11-xserver-utils \
      xauth \
      xclip \
      xdotool \
      ssl-cert; \
    # Remove unnecessary desktop bloat (screensaver/locker breaks headless VNC UX)
    apt-get purge -y xfce4-screensaver light-locker xfce4-power-manager || true; \
    apt-get autoremove -y; \
    # Security: NEVER ship baked-in snakeoil TLS private key in shared image!
    rm -f /etc/ssl/certs/ssl-cert-snakeoil.pem /etc/ssl/private/ssl-cert-snakeoil.key; \
    rm -rf /var/lib/apt/lists/*

# ------------------------------------------------------------------------------
# Layer 3: KasmVNC (pinned release .deb with optional/strict SHA256 check)
# ------------------------------------------------------------------------------
RUN set -eux; \
    DEB_NAME="kasmvncserver_noble_${KASMVNC_VERSION}_${TARGETARCH}.deb"; \
    DEB_URL="https://github.com/kasmtech/KasmVNC/releases/download/v${KASMVNC_VERSION}/${DEB_NAME}"; \
    curl -fsSL --retry 3 -o "/tmp/${DEB_NAME}" "${DEB_URL}"; \
    if [ -n "${KASMVNC_SHA256}" ]; then \
      echo "${KASMVNC_SHA256}  /tmp/${DEB_NAME}" | sha256sum -c -; \
    elif [ "${STRICT_CHECKSUMS}" = "1" ]; then \
      echo "ERROR: STRICT_CHECKSUMS=1 requires KASMVNC_SHA256 to be set. Run ./scripts/update-pins.sh first." >&2; \
      exit 1; \
    else \
      echo "WARN: KASMVNC_SHA256 not set; downloaded sha256:" >&2; \
      sha256sum "/tmp/${DEB_NAME}" >&2; \
    fi; \
    apt-get update; \
    apt-get install -y --no-install-recommends "/tmp/${DEB_NAME}"; \
    rm -f "/tmp/${DEB_NAME}"; \
    # Re-verify snakeoil certs were not re-generated by postinst
    rm -f /etc/ssl/certs/ssl-cert-snakeoil.pem /etc/ssl/private/ssl-cert-snakeoil.key; \
    rm -rf /var/lib/apt/lists/*

# ------------------------------------------------------------------------------
# Layer 4: Google Chrome Stable & Antigravity IDE (Official GPG-signed APT repos)
# ------------------------------------------------------------------------------
RUN set -eux; \
    install -d -m 0755 /etc/apt/keyrings; \
    # Official Google Chrome APT signing key & repo (amd64)
    if [ "${TARGETARCH}" = "amd64" ]; then \
      curl -fsSL https://dl.google.com/linux/linux_signing_key.pub \
        | gpg --dearmor -o /etc/apt/keyrings/google-chrome.gpg; \
      chmod 0644 /etc/apt/keyrings/google-chrome.gpg; \
      echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
        > /etc/apt/sources.list.d/google-chrome.list; \
    fi; \
    # Official Google Antigravity IDE APT signing key & repo (amd64)
    if [ "${INSTALL_ANTIGRAVITY_IDE}" = "1" ] && [ "${TARGETARCH}" = "amd64" ]; then \
      curl -fsSL https://us-central1-apt.pkg.dev/doc/repo-signing-key.gpg \
        | gpg --dearmor -o /etc/apt/keyrings/antigravity-repo-key.gpg; \
      chmod 0644 /etc/apt/keyrings/antigravity-repo-key.gpg; \
      echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/antigravity-repo-key.gpg] https://us-central1-apt.pkg.dev/projects/antigravity-auto-updater-dev/ antigravity-debian main" \
        > /etc/apt/sources.list.d/google-antigravity.list; \
    fi; \
    apt-get update; \
    if [ "${TARGETARCH}" = "amd64" ]; then \
      apt-get install -y --no-install-recommends google-chrome-stable; \
    fi; \
    if [ "${INSTALL_ANTIGRAVITY_IDE}" = "1" ] && [ "${TARGETARCH}" = "amd64" ]; then \
      apt-get install -y --no-install-recommends antigravity; \
    fi; \
    # Remove auto-added duplicate apt source files if any
    rm -f /etc/apt/sources.list.d/google-chrome.list.save; \
    rm -rf /var/lib/apt/lists/*

# ------------------------------------------------------------------------------
# Layer 4b: Orca IDE (stablyai/orca pinned .deb with SHA256 verification)
# ------------------------------------------------------------------------------
RUN set -eux; \
    if [ "${INSTALL_ORCA_IDE}" = "1" ]; then \
      case "${TARGETARCH}" in \
        amd64) ORCA_SHA="${ORCA_SHA256_AMD64}" ;; \
        arm64) ORCA_SHA="${ORCA_SHA256_ARM64}" ;; \
        *) echo "Unsupported TARGETARCH for Orca IDE: ${TARGETARCH}" >&2; exit 1 ;; \
      esac; \
      ORCA_DEB="orca-ide_${ORCA_VERSION}_${TARGETARCH}.deb"; \
      ORCA_URL="https://github.com/stablyai/orca/releases/download/v${ORCA_VERSION}/${ORCA_DEB}"; \
      curl -fsSL --retry 3 -o "/tmp/${ORCA_DEB}" "${ORCA_URL}"; \
      if [ -n "${ORCA_SHA}" ]; then \
        echo "${ORCA_SHA}  /tmp/${ORCA_DEB}" | sha256sum -c -; \
      elif [ "${STRICT_CHECKSUMS}" = "1" ]; then \
        echo "ERROR: STRICT_CHECKSUMS=1 requires ORCA_SHA256_${TARGETARCH} to be set." >&2; \
        exit 1; \
      fi; \
      apt-get update; \
      apt-get install -y --no-install-recommends "/tmp/${ORCA_DEB}"; \
      rm -f "/tmp/${ORCA_DEB}"; \
      rm -rf /var/lib/apt/lists/*; \
    fi

# ------------------------------------------------------------------------------
# Layer 4c: Tailscale (official GPG-signed APT repository for Ubuntu 24.04)
# ------------------------------------------------------------------------------
RUN set -eux; \
    if [ "${INSTALL_TAILSCALE}" = "1" ]; then \
      install -d -m 0755 /usr/share/keyrings /run/tailscale; \
      curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.noarmor.gpg \
        -o /usr/share/keyrings/tailscale-archive-keyring.gpg; \
      chmod 0644 /usr/share/keyrings/tailscale-archive-keyring.gpg; \
      curl -fsSL https://pkgs.tailscale.com/stable/ubuntu/noble.tailscale-keyring.list \
        -o /etc/apt/sources.list.d/tailscale.list; \
      apt-get update; \
      apt-get install -y --no-install-recommends tailscale iptables; \
      rm -rf /var/lib/apt/lists/*; \
      command -v tailscale >/dev/null; \
      test -x /usr/sbin/tailscaled; \
    fi

# ------------------------------------------------------------------------------
# Layer 5: Node.js 22 LTS (official binary tarball with SHA256 verification)
# ------------------------------------------------------------------------------
RUN set -eux; \
    case "${TARGETARCH}" in \
      amd64) NODE_ARCH="x64";   NODE_SHA="${NODE_SHA256_AMD64}" ;; \
      arm64) NODE_ARCH="arm64"; NODE_SHA="${NODE_SHA256_ARM64}" ;; \
      *) echo "Unsupported TARGETARCH: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    NODE_TAR="node-v${NODE_VERSION}-linux-${NODE_ARCH}.tar.xz"; \
    curl -fsSL --retry 3 -o "/tmp/${NODE_TAR}" "https://nodejs.org/dist/v${NODE_VERSION}/${NODE_TAR}"; \
    if [ -n "${NODE_SHA}" ]; then \
      echo "${NODE_SHA}  /tmp/${NODE_TAR}" | sha256sum -c -; \
    else \
      curl -fsSL --retry 3 "https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt" \
        | grep "  ${NODE_TAR}\$" \
        | sed "s|  ${NODE_TAR}|  /tmp/${NODE_TAR}|" \
        | sha256sum -c -; \
    fi; \
    tar -xJf "/tmp/${NODE_TAR}" -C /usr/local --strip-components=1; \
    rm -f "/tmp/${NODE_TAR}"; \
    node --version; \
    npm --version

# ------------------------------------------------------------------------------
# Layer 6: AI Coding Agents (installed globally, read-only to sandbox user)
#   - OpenCode (opencode-ai)
#   - Codex CLI (@openai/codex)
#   - Pi (@earendil-works/pi-coding-agent, --ignore-scripts)
#   - Claude Code (official native installer -> /opt/agents/claude -> /usr/local/bin/claude)
#   - Antigravity CLI agy (official installer -> /opt/agents/agy -> /usr/local/bin/agy)
# ------------------------------------------------------------------------------
RUN set -eux; \
    if [ "${INSTALL_OPENCODE}" = "1" ]; then \
      npm install -g opencode-ai; \
    fi; \
    if [ "${INSTALL_CODEX}" = "1" ]; then \
      npm install -g @openai/codex; \
    fi; \
    if [ "${INSTALL_PI}" = "1" ]; then \
      npm install -g --ignore-scripts @earendil-works/pi-coding-agent; \
    fi; \
    npm cache clean --force

RUN set -eux; \
    install -d -m 0755 /opt/agents; \
    # Claude Code native standalone installer isolated into /opt/agents/claude
    if [ "${INSTALL_CLAUDE_CODE}" = "1" ]; then \
      install -d -m 0755 /opt/agents/claude; \
      curl -fsSL https://claude.ai/install.sh -o /tmp/install-claude.sh; \
      HOME=/opt/agents/claude bash /tmp/install-claude.sh; \
      rm -f /tmp/install-claude.sh; \
      chmod -R a+rX /opt/agents/claude; \
      if [ -e /opt/agents/claude/.local/bin/claude ]; then \
        ln -sf /opt/agents/claude/.local/bin/claude /usr/local/bin/claude; \
      else \
        echo "ERROR: claude binary not found after install" >&2; exit 1; \
      fi; \
    fi; \
    # Antigravity CLI (agy) isolated into /opt/agents/agy
    if [ "${INSTALL_AGY_CLI}" = "1" ]; then \
      install -d -m 0755 /opt/agents/agy; \
      curl -fsSL https://antigravity.google/cli/install.sh -o /tmp/install-agy.sh; \
      HOME=/opt/agents/agy bash /tmp/install-agy.sh; \
      rm -f /tmp/install-agy.sh; \
      chmod -R a+rX /opt/agents/agy; \
      if [ -e /opt/agents/agy/.local/bin/agy ]; then \
        ln -sf /opt/agents/agy/.local/bin/agy /usr/local/bin/agy; \
      elif [ -e /opt/agents/agy/bin/agy ]; then \
        ln -sf /opt/agents/agy/bin/agy /usr/local/bin/agy; \
      else \
        AGY_BIN="$(find /opt/agents/agy -maxdepth 4 -type f -name agy -executable | head -n1)"; \
        test -n "${AGY_BIN}"; \
        ln -sf "${AGY_BIN}" /usr/local/bin/agy; \
      fi; \
    fi

# ------------------------------------------------------------------------------
# Layer 6b: Herdr & Herdr Core (hc) — pinned standalone binaries with SHA256
# ------------------------------------------------------------------------------
RUN set -eux; \
    if [ "${INSTALL_HERDR}" = "1" ]; then \
      case "${TARGETARCH}" in \
        amd64) HERDR_ARCH="x86_64";  HERDR_SHA="${HERDR_SHA256_AMD64}"; HC_SHA="${HC_SHA256_AMD64}" ;; \
        arm64) HERDR_ARCH="aarch64"; HERDR_SHA="${HERDR_SHA256_ARM64}"; HC_SHA="${HC_SHA256_ARM64}" ;; \
        *) echo "Unsupported TARGETARCH for herdr/hc: ${TARGETARCH}" >&2; exit 1 ;; \
      esac; \
      # Install herdr
      curl -fsSL --retry 3 -o /tmp/herdr \
        "https://github.com/herdrdev/herdr/releases/download/v${HERDR_VERSION}/herdr-linux-${HERDR_ARCH}"; \
      echo "${HERDR_SHA}  /tmp/herdr" | sha256sum -c -; \
      install -m 0755 /tmp/herdr /usr/local/bin/herdr; \
      rm -f /tmp/herdr; \
      # Install herdr-core (hc)
      curl -fsSL --retry 3 -o /tmp/herdr-core.tar.gz \
        "https://releases.herdr.dev/core/${HC_VERSION}/herdr-core-linux-${HERDR_ARCH}.tar.gz"; \
      echo "${HC_SHA}  /tmp/herdr-core.tar.gz" | sha256sum -c -; \
      mkdir -p /tmp/herdr-core-extract; \
      tar -xzf /tmp/herdr-core.tar.gz -C /tmp/herdr-core-extract; \
      install -m 0755 /tmp/herdr-core-extract/herdr-core /usr/local/bin/herdr-core; \
      ln -sf /usr/local/bin/herdr-core /usr/local/bin/hc; \
      rm -rf /tmp/herdr-core.tar.gz /tmp/herdr-core-extract; \
      herdr --version; \
      hc --version; \
    fi

# ------------------------------------------------------------------------------
# Layer 7: Create non-root sandbox user & copy rootfs configuration/scripts
# ------------------------------------------------------------------------------
ENV PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

RUN set -eux; \
    # Remove default ubuntu user (UID 1000) to avoid confusion with tenant UIDs
    if id -u ubuntu >/dev/null 2>&1; then userdel -r ubuntu || true; fi; \
    groupadd -g "${SANDBOX_DEFAULT_GID}" "${SANDBOX_USER}"; \
    useradd -m -u "${SANDBOX_DEFAULT_UID}" -g "${SANDBOX_DEFAULT_GID}" \
      -G ssl-cert -s /bin/bash "${SANDBOX_USER}"; \
    passwd -l "${SANDBOX_USER}"

COPY rootfs/ /

RUN set -eux; \
    chmod 0755 \
      /usr/local/bin/entrypoint.sh \
      /usr/local/bin/start-session.sh \
      /usr/local/bin/chrome-sandbox-wrapper \
      /usr/local/bin/antigravity-sandbox-wrapper \
      /usr/local/bin/orca-sandbox-wrapper; \
    # Register Chrome sandbox wrapper as default x-www-browser for OAuth & deep links
    if [ -x /usr/bin/google-chrome-stable ]; then \
      update-alternatives --install /usr/bin/x-www-browser x-www-browser /usr/local/bin/chrome-sandbox-wrapper 200; \
      update-alternatives --set x-www-browser /usr/local/bin/chrome-sandbox-wrapper; \
      update-alternatives --install /usr/bin/gnome-www-browser gnome-www-browser /usr/local/bin/chrome-sandbox-wrapper 200; \
      update-alternatives --set gnome-www-browser /usr/local/bin/chrome-sandbox-wrapper; \
    fi; \
    # Wrap system antigravity launcher if installed so GUI & CLI invocations always pass --no-sandbox
    if [ "${INSTALL_ANTIGRAVITY_IDE}" = "1" ] && [ "${TARGETARCH}" = "amd64" ]; then \
      test -x /usr/bin/antigravity || test -x /usr/bin/antigravity.real; \
      if [ -x /usr/bin/antigravity ] && [ ! -e /usr/bin/antigravity.real ]; then \
        mv /usr/bin/antigravity /usr/bin/antigravity.real; \
        ln -sf /usr/local/bin/antigravity-sandbox-wrapper /usr/bin/antigravity; \
      fi; \
    fi; \
    # Wrap Orca IDE binary if installed so GUI, CLI & orca:// deep links always pass --no-sandbox
    if [ "${INSTALL_ORCA_IDE}" = "1" ]; then \
      test -x /opt/Orca/orca-ide || test -x /opt/Orca/orca-ide.real; \
      if [ -x /opt/Orca/orca-ide ] && [ ! -e /opt/Orca/orca-ide.real ]; then \
        mv /opt/Orca/orca-ide /opt/Orca/orca-ide.real; \
        ln -sf /usr/local/bin/orca-sandbox-wrapper /opt/Orca/orca-ide; \
        ln -sf /usr/local/bin/orca-sandbox-wrapper /usr/local/bin/orca; \
        ln -sf /usr/local/bin/orca-sandbox-wrapper /usr/local/bin/orca-ide; \
      fi; \
    fi; \
    update-desktop-database /usr/local/share/applications || true; \
    update-desktop-database /usr/share/applications || true

EXPOSE 6901

HEALTHCHECK --interval=30s --timeout=5s --start-period=25s --retries=3 \
  CMD bash -c 'code="$(curl -ks -o /dev/null -w "%{http_code}" https://127.0.0.1:6901/)"; [ "${code}" = "200" ] || [ "${code}" = "401" ]'

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
