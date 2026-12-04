#!/usr/bin/env bash
set -euo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# ==============================================================================
# Sandbox Container Bootstrap (brief root phase -> permanent privilege drop)
#
# Responsibilities:
#   1. Validate USER_UID/USER_GID (>= 1000) and strong VNC_PASSWORD (no defaults)
#   2. Align container 'sandbox' UID/GID to per-tenant host UID/GID
#   3. Initialize empty persistent home directory skeleton
#   4. Configure KasmVNC password (~/.kasmpasswd) without logging secrets
#   5. Optionally generate per-instance SSH host key & start hardened sshd
#   6. Unset all secrets and exec setpriv -> non-root user with 0 capabilities
# ==============================================================================

SANDBOX_USER="sandbox"
SANDBOX_HOME="/home/${SANDBOX_USER}"
USER_UID="${USER_UID:-2000}"
USER_GID="${USER_GID:-2000}"
VNC_USER="${VNC_USER:-sandbox}"
ENABLE_SSH="${ENABLE_SSH:-false}"
ENABLE_TAILSCALE="${ENABLE_TAILSCALE:-false}"
TAILSCALE_MODE="${TAILSCALE_MODE:-tun}"
TAILSCALE_HOSTNAME="${TAILSCALE_HOSTNAME:-$(hostname)}"
TAILSCALE_EXTRA_ARGS="${TAILSCALE_EXTRA_ARGS:-}"

log() {
  printf '[entrypoint] %s\n' "$*"
}

die() {
  printf '[entrypoint] ERROR: %s\n' "$*" >&2
  exit 1
}

# 1. Validate UID/GID (refuse root UID 0 or non-numeric values)
if ! [[ "${USER_UID}" =~ ^[0-9]+$ ]] || [ "${USER_UID}" -lt 1000 ] || [ "${USER_UID}" -gt 65000 ]; then
  die "USER_UID must be an integer between 1000 and 65000 (got: ${USER_UID})"
fi
if ! [[ "${USER_GID}" =~ ^[0-9]+$ ]] || [ "${USER_GID}" -lt 1000 ] || [ "${USER_GID}" -gt 65000 ]; then
  die "USER_GID must be an integer between 1000 and 65000 (got: ${USER_GID})"
fi

# 2. Validate VNC user & password (enforce strong per-user password, never default/logged)
if ! [[ "${VNC_USER}" =~ ^[a-zA-Z0-9._-]{1,32}$ ]]; then
  die "VNC_USER must be 1-32 alphanumeric/._- characters (got: ${VNC_USER})"
fi
VNC_PASSWORD="${VNC_PASSWORD:-}"
if [ -z "${VNC_PASSWORD}" ]; then
  die "VNC_PASSWORD is required. Generate one with ./sandbox.sh add <user>."
fi
case "${VNC_PASSWORD}" in
  password|changeme|REPLACE_ME|123456|12345678|vncpassword|sandbox)
    die "VNC_PASSWORD uses a forbidden weak/placeholder value."
    ;;
esac
if [ "${#VNC_PASSWORD}" -lt 12 ]; then
  die "VNC_PASSWORD must be at least 12 characters long."
fi

# 3. Align sandbox user & group UID/GID to match host tenant UID/GID
CURRENT_UID="$(id -u "${SANDBOX_USER}")"
CURRENT_GID="$(id -g "${SANDBOX_USER}")"

if [ "${CURRENT_GID}" != "${USER_GID}" ]; then
  groupmod -o -g "${USER_GID}" "${SANDBOX_USER}"
fi
if [ "${CURRENT_UID}" != "${USER_UID}" ]; then
  usermod -o -u "${USER_UID}" -g "${USER_GID}" "${SANDBOX_USER}"
fi

# Ensure timezone if configured
if [ -n "${TZ:-}" ] && [ -f "/usr/share/zoneinfo/${TZ}" ]; then
  ln -snf "/usr/share/zoneinfo/${TZ}" /etc/localtime
  printf '%s\n' "${TZ}" > /etc/timezone
fi

# 4. Initialize persistent home directory skeleton (handles fresh ext4 loop mounts)
mkdir -p \
  "${SANDBOX_HOME}" \
  "${SANDBOX_HOME}/workspace" \
  "${SANDBOX_HOME}/.vnc" \
  "${SANDBOX_HOME}/.config" \
  "${SANDBOX_HOME}/.local/bin" \
  "${SANDBOX_HOME}/.local/share/applications" \
  "${SANDBOX_HOME}/.cache" \
  "${SANDBOX_HOME}/Desktop"

for skel_file in .bashrc .profile .bash_logout; do
  if [ -f "/etc/skel/${skel_file}" ] && [ ! -f "${SANDBOX_HOME}/${skel_file}" ]; then
    cp "/etc/skel/${skel_file}" "${SANDBOX_HOME}/${skel_file}"
  fi
done

# Ensure ~/.local/bin is in PATH for interactive shells
if ! grep -q 'HOME/.local/bin' "${SANDBOX_HOME}/.bashrc" 2>/dev/null; then
  cat >> "${SANDBOX_HOME}/.bashrc" <<'EOF'

# Sandbox defaults
export PATH="$HOME/.local/bin:$PATH"
export BROWSER=/usr/local/bin/chrome-sandbox-wrapper
EOF
fi

# Fix ownership of top-level home & config directories (avoid slow recursive chown on workspace/)
chmod 0700 "${SANDBOX_HOME}"
chown "${USER_UID}:${USER_GID}" \
  "${SANDBOX_HOME}" \
  "${SANDBOX_HOME}/workspace" \
  "${SANDBOX_HOME}/.vnc" \
  "${SANDBOX_HOME}/.config" \
  "${SANDBOX_HOME}/.local" \
  "${SANDBOX_HOME}/.local/bin" \
  "${SANDBOX_HOME}/.local/share" \
  "${SANDBOX_HOME}/.local/share/applications" \
  "${SANDBOX_HOME}/.cache" \
  "${SANDBOX_HOME}/Desktop"

for f in .bashrc .profile .bash_logout; do
  [ -e "${SANDBOX_HOME}/${f}" ] && chown "${USER_UID}:${USER_GID}" "${SANDBOX_HOME}/${f}"
done

# Ensure stale X11 sockets in /tmp are cleaned before non-root start
rm -rf /tmp/.X1-lock /tmp/.X11-unix/X1 2>/dev/null || true
mkdir -p /tmp/.X11-unix
chmod 1777 /tmp/.X11-unix

# 5. Set KasmVNC user & password as target non-root user (recreate file so old usernames cannot linger)
KASMPASSWD_BIN="$(command -v kasmvncpasswd || command -v vncpasswd)"
rm -f "${SANDBOX_HOME}/.kasmpasswd"
setpriv \
  --reuid="${USER_UID}" \
  --regid="${USER_GID}" \
  --init-groups \
  env HOME="${SANDBOX_HOME}" USER="${SANDBOX_USER}" \
  bash -c 'printf "%s\n%s\n" "$1" "$1" | "$2" -u "$3" -w -o >/dev/null 2>&1' \
  _ "${VNC_PASSWORD}" "${KASMPASSWD_BIN}" "${VNC_USER}"
chmod 0600 "${SANDBOX_HOME}/.kasmpasswd"
chown "${USER_UID}:${USER_GID}" "${SANDBOX_HOME}/.kasmpasswd"
log "Configured KasmVNC login user '${VNC_USER}'"

# 6. Optional hardened SSH daemon (disabled by default; pubkey-only when enabled)
if [ "${ENABLE_SSH}" = "true" ]; then
  log "ENABLE_SSH=true: initializing hardened pubkey-only OpenSSH on port 2222"
  HOST_KEY_DIR="${SANDBOX_HOME}/.ssh-host-keys"
  HOST_KEY_FILE="${HOST_KEY_DIR}/ssh_host_ed25519_key"
  mkdir -p "${HOST_KEY_DIR}" /run/sshd /etc/ssh/authorized_keys
  chown root:root "${HOST_KEY_DIR}"
  chmod 0700 "${HOST_KEY_DIR}"

  if [ ! -f "${HOST_KEY_FILE}" ]; then
    log "Generating per-instance Ed25519 SSH host key..."
    ssh-keygen -t ed25519 -N "" -f "${HOST_KEY_FILE}" -q
    chown root:root "${HOST_KEY_FILE}" "${HOST_KEY_FILE}.pub"
    chmod 0600 "${HOST_KEY_FILE}"
    chmod 0644 "${HOST_KEY_FILE}.pub"
  fi

  if [ -n "${SSH_AUTHORIZED_KEYS:-}" ]; then
    printf '%s\n' "${SSH_AUTHORIZED_KEYS}" > "/etc/ssh/authorized_keys/${SANDBOX_USER}"
    chown root:root "/etc/ssh/authorized_keys/${SANDBOX_USER}"
    chmod 0644 "/etc/ssh/authorized_keys/${SANDBOX_USER}"
  fi

  if [ ! -s "/etc/ssh/authorized_keys/${SANDBOX_USER}" ] && [ ! -s "${SANDBOX_HOME}/.ssh/authorized_keys" ]; then
    log "WARNING: ENABLE_SSH=true but no SSH public key found (set SSH_AUTHORIZED_KEYS or populate ~/.ssh/authorized_keys)."
  fi

  /usr/sbin/sshd -t
  /usr/sbin/sshd -e
fi

# 6b. Optional Tailscale daemon (disabled by default; supports tun or userspace mode)
if [ "${ENABLE_TAILSCALE}" = "true" ]; then
  if ! command -v tailscaled >/dev/null 2>&1; then
    die "ENABLE_TAILSCALE=true but tailscaled is not installed in this image."
  fi

  TS_STATE_DIR="${SANDBOX_HOME}/.tailscale"
  TS_STATE_FILE="${TS_STATE_DIR}/tailscaled.state"
  TS_SOCK="/run/tailscale/tailscaled.sock"
  mkdir -p "${TS_STATE_DIR}" /run/tailscale

  case "${TAILSCALE_MODE}" in
    tun)
      log "ENABLE_TAILSCALE=true (mode=tun): starting tailscaled with /dev/net/tun"
      if [ ! -c /dev/net/tun ]; then
        die "TAILSCALE_MODE=tun requires /dev/net/tun (ensure docker-compose.tailscale.yml is loaded, or set TAILSCALE_MODE=userspace)."
      fi
      chown root:root "${TS_STATE_DIR}" /run/tailscale
      chmod 0700 "${TS_STATE_DIR}"
      chmod 0755 /run/tailscale

      tailscaled \
        --state="${TS_STATE_FILE}" \
        --socket="${TS_SOCK}" \
        >/tmp/tailscaled.log 2>&1 &

      for _ in $(seq 1 50); do
        [ -S "${TS_SOCK}" ] && break
        sleep 0.2
      done
      [ -S "${TS_SOCK}" ] || die "tailscaled socket did not appear at ${TS_SOCK}"

      # Allow non-root sandbox user to run `tailscale status/up/down` without sudo
      tailscale --socket="${TS_SOCK}" set --operator="${SANDBOX_USER}" >/dev/null 2>&1 || true

      TS_BACKEND_STATE="$(tailscale --socket="${TS_SOCK}" status --json 2>/dev/null | jq -r '.BackendState // empty' || true)"
      # shellcheck disable=SC2206
      TS_EXTRA_ARR=( ${TAILSCALE_EXTRA_ARGS} )
      if [ "${TS_BACKEND_STATE}" = "Running" ]; then
        log "Tailscale already authenticated (state=Running); applying settings"
        tailscale --socket="${TS_SOCK}" set --operator="${SANDBOX_USER}" --hostname="${TAILSCALE_HOSTNAME}" >/dev/null 2>&1 || true
      elif [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
        log "Authenticating Tailscale node '${TAILSCALE_HOSTNAME}' via TAILSCALE_AUTHKEY..."
        tailscale --socket="${TS_SOCK}" up \
          --timeout=15s \
          --operator="${SANDBOX_USER}" \
          --hostname="${TAILSCALE_HOSTNAME}" \
          --authkey="${TAILSCALE_AUTHKEY}" \
          ${TS_EXTRA_ARR[@]+"${TS_EXTRA_ARR[@]}"} \
          >/dev/null 2>&1 || log "WARNING: tailscale up failed or timed out (check 'tailscale status' inside sandbox)"
      else
        log "Tailscale daemon ready (interactive login: run 'tailscale up' inside sandbox)"
      fi
      ;;

    userspace)
      log "ENABLE_TAILSCALE=true (mode=userspace): starting non-root tailscaled (SOCKS5 :1055, HTTP :1056)"
      chown "${USER_UID}:${USER_GID}" "${TS_STATE_DIR}" /run/tailscale
      chmod 0700 "${TS_STATE_DIR}" /run/tailscale

      setpriv \
        --reuid="${USER_UID}" \
        --regid="${USER_GID}" \
        --init-groups \
        --no-new-privs \
        tailscaled \
          --tun=userspace-networking \
          --socks5-server=127.0.0.1:1055 \
          --outbound-http-proxy-listen=127.0.0.1:1056 \
          --state="${TS_STATE_FILE}" \
          --socket="${TS_SOCK}" \
          >/tmp/tailscaled.log 2>&1 &

      for _ in $(seq 1 50); do
        [ -S "${TS_SOCK}" ] && break
        sleep 0.2
      done
      [ -S "${TS_SOCK}" ] || die "tailscaled userspace socket did not appear at ${TS_SOCK}"

      TS_BACKEND_STATE="$(setpriv --reuid="${USER_UID}" --regid="${USER_GID}" --init-groups tailscale --socket="${TS_SOCK}" status --json 2>/dev/null | jq -r '.BackendState // empty' || true)"
      # shellcheck disable=SC2206
      TS_EXTRA_ARR=( ${TAILSCALE_EXTRA_ARGS} )
      if [ "${TS_BACKEND_STATE}" != "Running" ] && [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
        log "Authenticating userspace Tailscale node '${TAILSCALE_HOSTNAME}' via TAILSCALE_AUTHKEY..."
        setpriv \
          --reuid="${USER_UID}" \
          --regid="${USER_GID}" \
          --init-groups \
          tailscale --socket="${TS_SOCK}" up \
            --timeout=15s \
            --hostname="${TAILSCALE_HOSTNAME}" \
            --authkey="${TAILSCALE_AUTHKEY}" \
            ${TS_EXTRA_ARR[@]+"${TS_EXTRA_ARR[@]}"} \
            >/dev/null 2>&1 || log "WARNING: tailscale up failed or timed out (check 'tailscale status' inside sandbox)"
      else
        log "Userspace Tailscale daemon ready (SOCKS5 127.0.0.1:1055, HTTP 127.0.0.1:1056)"
      fi
      ;;

    *)
      die "Invalid TAILSCALE_MODE '${TAILSCALE_MODE}' (must be 'tun' or 'userspace')."
      ;;
  esac
fi

# 7. Scrub all secrets from environment before dropping privileges permanently
unset VNC_PASSWORD SSH_AUTHORIZED_KEYS TUNNEL_TOKEN TAILSCALE_AUTHKEY

log "Dropping privileges permanently to ${SANDBOX_USER} (${USER_UID}:${USER_GID}) and launching desktop session"
exec setpriv \
  --reuid="${USER_UID}" \
  --regid="${USER_GID}" \
  --init-groups \
  --no-new-privs \
  env \
    HOME="${SANDBOX_HOME}" \
    USER="${SANDBOX_USER}" \
    LOGNAME="${SANDBOX_USER}" \
    SHELL="/bin/bash" \
    TERM="xterm-256color" \
    PATH="/home/${SANDBOX_USER}/.local/bin:/usr/local/bin:/usr/bin:/bin" \
    BROWSER="/usr/local/bin/chrome-sandbox-wrapper" \
    DISABLE_AUTOUPDATER="1" \
  /usr/local/bin/start-session.sh
