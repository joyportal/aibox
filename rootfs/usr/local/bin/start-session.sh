#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Non-Root Desktop Session Launcher (KasmVNC + XFCE4)
# Runs strictly as tenant UID:GID with 0 Linux capabilities & NoNewPrivs=1
# ==============================================================================

VNC_DIR="${HOME}/.vnc"
DISPLAY_NUM="${VNC_DISPLAY:-:1}"
VNC_GEOMETRY="${VNC_GEOMETRY:-1920x1080}"
VNC_PORT="${VNC_PORT:-6901}"

export DISPLAY="${DISPLAY_NUM}"
export XDG_RUNTIME_DIR="/tmp/runtime-$(id -u)"
mkdir -p "${XDG_RUNTIME_DIR}" "${VNC_DIR}"
chmod 0700 "${XDG_RUNTIME_DIR}" "${VNC_DIR}"

log() {
  printf '[session] %s\n' "$*"
}

# 1. Clean stale X11, VNC, Chrome, and Electron Singleton locks from previous runs
log "Cleaning stale X11 / browser / Electron lock files..."
rm -f "${VNC_DIR}"/*"${DISPLAY_NUM}".pid 2>/dev/null || true

for profile_dir in \
  "${HOME}/.config/google-chrome" \
  "${HOME}/.config/chromium" \
  "${HOME}/.config/Antigravity" \
  "${HOME}/.config/Orca" \
  "${HOME}/.config/orca-ide" \
  "${HOME}/.config/Code"; do
  if [ -d "${profile_dir}" ]; then
    rm -f \
      "${profile_dir}/SingletonLock" \
      "${profile_dir}/SingletonCookie" \
      "${profile_dir}/SingletonSocket" \
      2>/dev/null || true
  fi
done

# 2. Generate per-instance self-signed TLS certificate (never shared snakeoil cert)
TLS_CERT="${VNC_DIR}/self.pem"
TLS_KEY="${VNC_DIR}/self.key"
if [ ! -f "${TLS_CERT}" ] || [ ! -f "${TLS_KEY}" ]; then
  log "Generating per-instance TLS certificate for KasmVNC..."
  openssl req -x509 -newkey rsa:2048 -nodes \
    -keyout "${TLS_KEY}" \
    -out "${TLS_CERT}" \
    -days 3650 \
    -subj "/CN=$(hostname)/O=AIBox-Sandbox" \
    >/dev/null 2>&1
  chmod 0600 "${TLS_KEY}"
  chmod 0644 "${TLS_CERT}"
fi

# 3. Pre-populate KasmVNC config and bypass interactive DE selection prompt
if [ ! -f "${VNC_DIR}/kasmvnc.yaml" ]; then
  cp /etc/kasmvnc/kasmvnc.yaml "${VNC_DIR}/kasmvnc.yaml"
fi
touch "${VNC_DIR}/.de-was-selected"

# 4. Write XFCE4 xstartup script (sets default browser + URL scheme handlers for OAuth)
if [ ! -f "${VNC_DIR}/xstartup" ]; then
  cat > "${VNC_DIR}/xstartup" <<'EOF'
#!/usr/bin/env bash
unset SESSION_MANAGER
unset DBUS_SESSION_BUS_ADDRESS

export BROWSER=/usr/local/bin/chrome-sandbox-wrapper
export XDG_CURRENT_DESKTOP=XFCE

# Register default browser & URL scheme handlers so CLI/IDE OAuth flows work
xdg-mime default google-chrome-sandbox.desktop x-scheme-handler/http 2>/dev/null || true
xdg-mime default google-chrome-sandbox.desktop x-scheme-handler/https 2>/dev/null || true
xdg-mime default google-chrome-sandbox.desktop text/html 2>/dev/null || true
xdg-mime default antigravity-sandbox.desktop x-scheme-handler/antigravity 2>/dev/null || true
xdg-mime default orca-sandbox.desktop x-scheme-handler/orca 2>/dev/null || true

exec dbus-run-session -- startxfce4
EOF
  chmod 0755 "${VNC_DIR}/xstartup"
fi

# 5. Seed Desktop shortcuts on first launch
if [ -d "${HOME}/Desktop" ] && [ -z "$(ls -A "${HOME}/Desktop" 2>/dev/null)" ]; then
  cp /usr/local/share/applications/google-chrome-sandbox.desktop "${HOME}/Desktop/" 2>/dev/null || true
  if [ -x /usr/bin/antigravity.real ]; then
    cp /usr/local/share/applications/antigravity-sandbox.desktop "${HOME}/Desktop/" 2>/dev/null || true
  fi
  if [ -x /opt/Orca/orca-ide.real ]; then
    cp /usr/local/share/applications/orca-sandbox.desktop "${HOME}/Desktop/" 2>/dev/null || true
  fi
  if [ -f /usr/share/applications/xfce4-terminal.desktop ]; then
    cp /usr/share/applications/xfce4-terminal.desktop "${HOME}/Desktop/" 2>/dev/null || true
  fi
  chmod +x "${HOME}/Desktop"/*.desktop 2>/dev/null || true
fi

# 6. Start KasmVNC in foreground (TLS cert/key, HTTPS-only & port 6901 come from ~/.vnc/kasmvnc.yaml)
log "Starting KasmVNC on display ${DISPLAY_NUM} (HTTPS port ${VNC_PORT}, geometry ${VNC_GEOMETRY})"
exec vncserver "${DISPLAY_NUM}" \
  -fg \
  -geometry "${VNC_GEOMETRY}" \
  -depth 24
