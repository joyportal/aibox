#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# sandbox.sh — Minimal Multi-User Sandbox Operations Wrapper
# ==============================================================================
# Thin wrapper around `docker compose -p sg-<user> --env-file users/<user>.env`
# so adding, restarting, or removing one user never affects any other user.
# ==============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USERS_DIR="${ROOT_DIR}/users"
COMPOSE_FILE="${ROOT_DIR}/docker-compose.yml"
COMPOSE_SSH_FILE="${ROOT_DIR}/docker-compose.ssh.yml"
COMPOSE_TS_FILE="${ROOT_DIR}/docker-compose.tailscale.yml"
QUOTA_SCRIPT="${ROOT_DIR}/scripts/manage-quota-disk.sh"
PINS_FILE="${ROOT_DIR}/.build-pins.env"
SANDBOX_BASE_DIR="${SANDBOX_BASE_DIR:-/srv/sandboxes}"
DEFAULT_SANDBOX_IMAGE="${SANDBOX_IMAGE:-ghcr.io/joyportal/aibox:latest}"

die() {
  printf '[sandbox] ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '[sandbox] %s\n' "$*"
}

usage() {
  cat <<'EOF'
Usage: ./sandbox.sh <command> [args]

Commands:
  pull                             Pull the latest pre-built shared image from GHCR
  build [--strict]                 Build shared base image locally (auto-loads .build-pins.env if present)
  add <user> [--quota 50G] [--uid N] [--no-loop-disk]
                                   Create isolated tenant config + quota disk image
  up <user>                        Start (or update) a single user's stack
  down <user>                      Stop a single user's stack (keeps user data)
  restart <user>                   Restart a single user's stack
  status [user]                    Show container status & disk quota for one or all users
  logs <user> [service]            Follow logs (service: sandbox | cloudflared)
  shell <user>                     Open non-root bash shell inside user's sandbox
  verify <user>                    Run live security isolation audit on a running user stack
  remove <user> [--purge-data]     Stop stack and remove user config (and optionally disk data)

Examples:
  ./sandbox.sh pull
  sudo ./sandbox.sh add alice --quota 50G
  # Edit users/alice.env to paste TUNNEL_TOKEN, then:
  ./sandbox.sh up alice
  ./sandbox.sh verify alice
  ./sandbox.sh status
EOF
}

validate_username() {
  local user="$1"
  if ! [[ "${user}" =~ ^[a-z][a-z0-9-]{1,19}$ ]]; then
    die "Invalid username '${user}'. Must be 2-20 chars: lowercase letters, digits, hyphens, starting with a letter."
  fi
  if [ "${user}" = "example" ] || [ "${user}" = "user" ]; then
    die "Reserved username '${user}'."
  fi
}

env_file_for() {
  printf '%s/%s.env' "${USERS_DIR}" "$1"
}

read_env_var() {
  local file="$1"
  local key="$2"
  awk -F= -v k="${key}" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "${file}"
}

compose_for_user() {
  local user="$1"
  shift
  local env_file
  env_file="$(env_file_for "${user}")"
  [ -f "${env_file}" ] || die "User config not found: ${env_file} (run './sandbox.sh add ${user}' first)"

  local enable_ssh enable_ts ts_mode
  enable_ssh="$(read_env_var "${env_file}" "ENABLE_SSH")"
  enable_ts="$(read_env_var "${env_file}" "ENABLE_TAILSCALE")"
  ts_mode="$(read_env_var "${env_file}" "TAILSCALE_MODE")"
  local -a compose_args=(-p "sg-${user}" --env-file "${env_file}" -f "${COMPOSE_FILE}")
  if [ "${enable_ssh}" = "true" ]; then
    compose_args+=(-f "${COMPOSE_SSH_FILE}")
  fi
  if [ "${enable_ts}" = "true" ] && [ "${ts_mode:-tun}" = "tun" ]; then
    compose_args+=(-f "${COMPOSE_TS_FILE}")
  fi

  docker compose "${compose_args[@]}" "$@"
}

next_available_uid() {
  local max_uid=2000
  local f uid
  shopt -s nullglob
  for f in "${USERS_DIR}"/*.env; do
    uid="$(read_env_var "${f}" "USER_UID" || true)"
    if [[ "${uid}" =~ ^[0-9]+$ ]] && [ "${uid}" -gt "${max_uid}" ]; then
      max_uid="${uid}"
    fi
  done
  shopt -u nullglob
  printf '%d' "$((max_uid + 1))"
}

cmd_pull() {
  info "Pulling shared base image ${DEFAULT_SANDBOX_IMAGE} ..."
  docker pull "${DEFAULT_SANDBOX_IMAGE}"
  info "Pull complete: ${DEFAULT_SANDBOX_IMAGE}"
}

cmd_build() {
  local strict=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --strict) strict=1 ;;
      *) die "Unknown build option: $1" ;;
    esac
    shift
  done

  local -a build_args=()
  if [ -f "${PINS_FILE}" ]; then
    info "Loading build checksum pins from ${PINS_FILE}"
    # shellcheck disable=SC1090
    source "${PINS_FILE}"
    [ -n "${KASMVNC_VERSION:-}" ] && build_args+=(--build-arg "KASMVNC_VERSION=${KASMVNC_VERSION}")
    [ -n "${KASMVNC_SHA256:-}" ]  && build_args+=(--build-arg "KASMVNC_SHA256=${KASMVNC_SHA256}")
    [ -n "${NODE_VERSION:-}" ]    && build_args+=(--build-arg "NODE_VERSION=${NODE_VERSION}")
    [ -n "${NODE_SHA256_AMD64:-}" ] && build_args+=(--build-arg "NODE_SHA256_AMD64=${NODE_SHA256_AMD64}")
    [ -n "${NODE_SHA256_ARM64:-}" ] && build_args+=(--build-arg "NODE_SHA256_ARM64=${NODE_SHA256_ARM64}")
  fi

  if [ "${strict}" -eq 1 ]; then
    build_args+=(--build-arg "STRICT_CHECKSUMS=1")
  fi

  info "Building shared base image ${DEFAULT_SANDBOX_IMAGE} ..."
  docker build "${build_args[@]}" -t "${DEFAULT_SANDBOX_IMAGE}" "${ROOT_DIR}"
  info "Build complete: ${DEFAULT_SANDBOX_IMAGE}"
}

cmd_add() {
  [ "$#" -ge 1 ] || die "Usage: ./sandbox.sh add <user> [--quota 50G] [--uid N] [--no-loop-disk]"
  local user="$1"
  shift
  validate_username "${user}"

  local quota="50G"
  local custom_uid=""
  local use_loop_disk=1

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --quota)
        shift
        [ "$#" -ge 1 ] || die "--quota requires a value (e.g. 50G)"
        quota="$1"
        ;;
      --uid)
        shift
        [ "$#" -ge 1 ] || die "--uid requires a numeric value (>= 2001)"
        custom_uid="$1"
        ;;
      --no-loop-disk)
        use_loop_disk=0
        ;;
      *)
        die "Unknown option for add: $1"
        ;;
    esac
    shift
  done

  local env_file
  env_file="$(env_file_for "${user}")"
  [ ! -e "${env_file}" ] || die "User '${user}' already exists at ${env_file}"

  local uid
  if [ -n "${custom_uid}" ]; then
    [[ "${custom_uid}" =~ ^[0-9]+$ ]] && [ "${custom_uid}" -ge 2001 ] && [ "${custom_uid}" -le 2254 ] \
      || die "--uid must be between 2001 and 2254"
    uid="${custom_uid}"
  else
    uid="$(next_available_uid)"
  fi

  local subnet_idx=$((uid - 2000))
  [ "${subnet_idx}" -ge 1 ] && [ "${subnet_idx}" -le 254 ] \
    || die "Derived subnet octet (${subnet_idx}) out of range 1..254"
  local subnet="172.30.${subnet_idx}.0/28"
  local data_dir="${SANDBOX_BASE_DIR}/${user}"

  # Verify UID and subnet aren't already taken
  local f existing_uid existing_subnet
  shopt -s nullglob
  for f in "${USERS_DIR}"/*.env; do
    existing_uid="$(read_env_var "${f}" "USER_UID" || true)"
    existing_subnet="$(read_env_var "${f}" "SANDBOX_SUBNET" || true)"
    [ "${existing_uid}" != "${uid}" ] || die "UID ${uid} is already allocated in ${f}"
    [ "${existing_subnet}" != "${subnet}" ] || die "Subnet ${subnet} is already allocated in ${f}"
  done
  shopt -u nullglob

  # Generate strong random VNC password (alphanumeric-safe base64url, 24 chars)
  local vnc_pw
  vnc_pw="$(openssl rand -base64 24 | tr '+/' '-_' | tr -d '=' | head -c 24)"

  mkdir -p "${USERS_DIR}"
  umask 077
  cat > "${env_file}" <<EOF
# Tenant configuration for '${user}' (created $(date -u +%Y-%m-%dT%H:%M:%SZ))
SANDBOX_USER=${user}
USER_UID=${uid}
USER_GID=${uid}
SANDBOX_SUBNET=${subnet}
SANDBOX_DATA_DIR=${data_dir}
DISK_QUOTA_SIZE=${quota}
VNC_USER=${user}
VNC_PASSWORD=${vnc_pw}
TUNNEL_TOKEN=REPLACE_WITH_CLOUDFLARE_TUNNEL_TOKEN
VNC_GEOMETRY=1920x1080
TZ=UTC
ENABLE_SSH=false
SSH_AUTHORIZED_KEYS=
ENABLE_TAILSCALE=false
TAILSCALE_MODE=tun
TAILSCALE_AUTHKEY=
TAILSCALE_HOSTNAME=${user}-sandbox
TAILSCALE_EXTRA_ARGS=
MEM_LIMIT=4g
MEMSWAP_LIMIT=5g
SHM_SIZE=1g
TMPFS_SIZE=512m
CPU_LIMIT=2.0
PIDS_LIMIT=1024
SANDBOX_IMAGE=${DEFAULT_SANDBOX_IMAGE}
CLOUDFLARED_IMAGE=cloudflare/cloudflared:2026.11.2@sha256:55c7e3e8d89d5e8d20b75a82f3602cbf98e06db406e73e282073cfdc5a9a3af6
EOF
  chmod 0600 "${env_file}"

  info "Created ${env_file} (UID=${uid}, Subnet=${subnet}, Quota=${quota})"

  if [ "${use_loop_disk}" -eq 1 ]; then
    if [ "$(id -u)" -eq 0 ]; then
      "${QUOTA_SCRIPT}" create "${user}" "${quota}" "${uid}" "${uid}"
    else
      info "Not running as root — create the fixed-size loop disk quota with:"
      printf '  sudo %s create %s %s %s %s\n' "${QUOTA_SCRIPT}" "${user}" "${quota}" "${uid}" "${uid}"
    fi
  else
    if [ "$(id -u)" -eq 0 ]; then
      mkdir -p "${data_dir}/home"
      chown "${uid}:${uid}" "${data_dir}" "${data_dir}/home"
      chmod 0700 "${data_dir}" "${data_dir}/home"
      info "Created plain directory ${data_dir}/home (no loop disk quota)"
    else
      info "Create tenant directory with:"
      printf '  sudo mkdir -p %s/home && sudo chown %s:%s %s %s/home && sudo chmod 0700 %s %s/home\n' \
        "${data_dir}" "${uid}" "${uid}" "${data_dir}" "${data_dir}" "${data_dir}" "${data_dir}"
    fi
  fi

  cat <<EOF

Next steps for tenant '${user}':
  1. Create a dedicated Cloudflare Tunnel for '${user}' in Cloudflare Zero Trust
     and map Public Hostname (e.g. ${user}.example.com) -> HTTPS://sandbox:6901
     with TLS -> No TLS Verify enabled.
  2. Create a dedicated Cloudflare Access Application for ${user}.example.com
     allowing ONLY ${user}'s email address.
  3. Paste the tunnel token into ${env_file} (TUNNEL_TOKEN=...).
  4. Start the tenant stack:
       ./sandbox.sh up ${user}
  5. Share the KasmVNC login credentials with '${user}' via a secure channel:
       Username: ${user} (override via VNC_USER in ${env_file})
       Password: (stored in ${env_file} -> VNC_PASSWORD)
EOF
}

cmd_up() {
  [ "$#" -eq 1 ] || die "Usage: ./sandbox.sh up <user>"
  local user="$1"
  validate_username "${user}"

  local env_file
  env_file="$(env_file_for "${user}")"
  [ -f "${env_file}" ] || die "User config not found: ${env_file}"

  # Enforce file permissions on secret-bearing env file
  chmod 0600 "${env_file}" 2>/dev/null || true

  local token vnc_pw data_dir
  token="$(read_env_var "${env_file}" "TUNNEL_TOKEN")"
  vnc_pw="$(read_env_var "${env_file}" "VNC_PASSWORD")"
  data_dir="$(read_env_var "${env_file}" "SANDBOX_DATA_DIR")"

  if [ -z "${token}" ] || [ "${token}" = "REPLACE_WITH_CLOUDFLARE_TUNNEL_TOKEN" ]; then
    die "TUNNEL_TOKEN in ${env_file} is not configured yet."
  fi
  if [ -z "${vnc_pw}" ] || [ "${vnc_pw}" = "REPLACE_WITH_STRONG_RANDOM_PASSWORD" ] || [ "${#vnc_pw}" -lt 12 ]; then
    die "VNC_PASSWORD in ${env_file} must be a strong password (>= 12 chars)."
  fi
  if [ ! -d "${data_dir}/home" ]; then
    die "Tenant home directory ${data_dir}/home does not exist. Run: sudo ${QUOTA_SCRIPT} create ${user} <size> <uid> <gid>"
  fi

  if command -v mountpoint >/dev/null 2>&1 && ! mountpoint -q "${data_dir}/home"; then
    info "WARNING: ${data_dir}/home is not a separate quota mountpoint (loop disk not mounted)."
  fi

  info "Starting isolated stack sg-${user} ..."
  compose_for_user "${user}" up -d
  info "Stack sg-${user} started."
}

cmd_down() {
  [ "$#" -eq 1 ] || die "Usage: ./sandbox.sh down <user>"
  local user="$1"
  validate_username "${user}"
  info "Stopping stack sg-${user} ..."
  compose_for_user "${user}" down
}

cmd_restart() {
  [ "$#" -eq 1 ] || die "Usage: ./sandbox.sh restart <user>"
  local user="$1"
  validate_username "${user}"
  info "Restarting stack sg-${user} ..."
  compose_for_user "${user}" restart
}

cmd_logs() {
  [ "$#" -ge 1 ] || die "Usage: ./sandbox.sh logs <user> [sandbox|cloudflared]"
  local user="$1"
  shift
  validate_username "${user}"
  compose_for_user "${user}" logs -f --tail=100 "$@"
}

cmd_shell() {
  [ "$#" -eq 1 ] || die "Usage: ./sandbox.sh shell <user>"
  local user="$1"
  validate_username "${user}"
  local env_file uid
  env_file="$(env_file_for "${user}")"
  [ -f "${env_file}" ] || die "User config not found: ${env_file}"
  uid="$(read_env_var "${env_file}" "USER_UID")"
  docker exec -it --user "${uid}:${uid}" -w /home/sandbox/workspace "sg-${user}-sandbox" /bin/bash -l
}

cmd_status() {
  local target="${1:-}"
  local -a files=()
  if [ -n "${target}" ]; then
    validate_username "${target}"
    files=("$(env_file_for "${target}")")
  else
    shopt -s nullglob
    files=("${USERS_DIR}"/*.env)
    shopt -u nullglob
  fi

  if [ "${#files[@]}" -eq 0 ]; then
    info "No tenants configured under ${USERS_DIR}/."
    return 0
  fi

  printf '%-14s %-6s %-16s %-18s %-14s %-16s\n' "USER" "UID" "SUBNET" "SANDBOX" "CLOUDFLARED" "DISK(USED/SIZE)"
  printf '%-14s %-6s %-16s %-18s %-14s %-16s\n' "--------------" "------" "----------------" "------------------" "--------------" "----------------"

  local f u uid subnet data_dir sb_state cf_state disk_info
  for f in "${files[@]}"; do
    [ -f "${f}" ] || continue
    u="$(read_env_var "${f}" "SANDBOX_USER")"
    uid="$(read_env_var "${f}" "USER_UID")"
    subnet="$(read_env_var "${f}" "SANDBOX_SUBNET")"
    data_dir="$(read_env_var "${f}" "SANDBOX_DATA_DIR")"

    sb_state="$(docker inspect --format '{{.State.Status}}({{.State.Health.Status}})' "sg-${u}-sandbox" 2>/dev/null || echo 'stopped')"
    cf_state="$(docker inspect --format '{{.State.Status}}' "sg-${u}-cloudflared" 2>/dev/null || echo 'stopped')"

    if [ -d "${data_dir}/home" ]; then
      disk_info="$(df -h "${data_dir}/home" | awk 'NR==2 {print $3 "/" $2}')"
    else
      disk_info="uninitialized"
    fi

    printf '%-14s %-6s %-16s %-18s %-14s %-16s\n' "${u}" "${uid}" "${subnet}" "${sb_state}" "${cf_state}" "${disk_info}"
  done
}

cmd_verify() {
  [ "$#" -eq 1 ] || die "Usage: ./sandbox.sh verify <user>"
  local user="$1"
  validate_username "${user}"

  local env_file uid
  env_file="$(env_file_for "${user}")"
  [ -f "${env_file}" ] || die "User config not found: ${env_file}"
  uid="$(read_env_var "${env_file}" "USER_UID")"

  local sb="sg-${user}-sandbox"
  local cf="sg-${user}-cloudflared"
  local fail=0

  check() {
    local desc="$1"
    local ok="$2"
    if [ "${ok}" = "1" ]; then
      printf '  [PASS] %s\n' "${desc}"
    else
      printf '  [FAIL] %s\n' "${desc}"
      fail=1
    fi
  }

  info "Running security isolation verification for tenant '${user}'..."

  # 1. Zero host ports published
  local sb_ports cf_ports
  sb_ports="$(docker port "${sb}" 2>/dev/null || true)"
  cf_ports="$(docker port "${cf}" 2>/dev/null || true)"
  check "sandbox publishes zero host ports" "$([ -z "${sb_ports}" ] && echo 1 || echo 0)"
  check "cloudflared publishes zero host ports" "$([ -z "${cf_ports}" ] && echo 1 || echo 0)"

  # 2. cloudflared hardening
  local cf_ro cf_mounts cf_caps
  cf_ro="$(docker inspect --format '{{.HostConfig.ReadonlyRootfs}}' "${cf}")"
  cf_mounts="$(docker inspect --format '{{len .Mounts}}' "${cf}")"
  cf_caps="$(docker inspect --format '{{.HostConfig.CapDrop}}' "${cf}")"
  check "cloudflared rootfs is read-only" "$([ "${cf_ro}" = "true" ] && echo 1 || echo 0)"
  check "cloudflared has zero volume mounts" "$([ "${cf_mounts}" = "0" ] && echo 1 || echo 0)"
  check "cloudflared drops ALL capabilities" "$([[ "${cf_caps}" == *"ALL"* ]] && echo 1 || echo 0)"

  # 3. sandbox runtime privilege drop (inspect Xvnc process)
  local proc_status
  proc_status="$(docker exec "${sb}" bash -c 'pid=$(pgrep -n Xvnc || pgrep -n start-session.sh); grep -E "^(Uid|CapEff|NoNewPrivs):" "/proc/${pid}/status"' 2>/dev/null || true)"
  check "sandbox desktop runs as tenant UID ${uid} (non-root)" "$(echo "${proc_status}" | grep -qE "^Uid:\s+${uid}\s+${uid}\s+${uid}\s+${uid}" && echo 1 || echo 0)"
  check "sandbox desktop has CapEff=0000000000000000" "$(echo "${proc_status}" | grep -qE "^CapEff:\s+0000000000000000" && echo 1 || echo 0)"
  check "sandbox desktop has NoNewPrivs=1" "$(echo "${proc_status}" | grep -qE "^NoNewPrivs:\s+1" && echo 1 || echo 0)"

  # 4. Secrets scrubbed from running session environment (run as tenant UID since CAP_SYS_PTRACE is dropped)
  local leaked
  leaked="$(docker exec --user "${uid}:${uid}" "${sb}" bash -c 'pid=$(pgrep -n Xvnc || pgrep -n start-session.sh); tr "\0" "\n" < "/proc/${pid}/environ" | grep -E "^(VNC_PASSWORD|TUNNEL_TOKEN|SSH_AUTHORIZED_KEYS|TAILSCALE_AUTHKEY)=" || true')"
  check "VNC_PASSWORD / TUNNEL_TOKEN / TAILSCALE_AUTHKEY absent from session env" "$([ -z "${leaked}" ] && echo 1 || echo 0)"

  # 5. No sudo binary inside container
  local has_sudo
  has_sudo="$(docker exec "${sb}" bash -c 'command -v sudo || true')"
  check "sudo is not installed inside sandbox" "$([ -z "${has_sudo}" ] && echo 1 || echo 0)"

  # 6. Dedicated isolated network
  local net_name
  net_name="$(docker inspect --format '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' "${sb}")"
  check "sandbox uses dedicated network sg-${user}_sandbox_net" "$([ "${net_name}" = "sg-${user}_sandbox_net" ] && echo 1 || echo 0)"

  if [ "${fail}" -ne 0 ]; then
    die "One or more security verification checks failed!"
  fi
  info "All security isolation checks PASSED for '${user}'."
}

cmd_remove() {
  [ "$#" -ge 1 ] || die "Usage: ./sandbox.sh remove <user> [--purge-data]"
  local user="$1"
  shift
  validate_username "${user}"

  local purge=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --purge-data) purge=1 ;;
      *) die "Unknown option for remove: $1" ;;
    esac
    shift
  done

  local env_file
  env_file="$(env_file_for "${user}")"
  [ -f "${env_file}" ] || die "User config not found: ${env_file}"

  info "Stopping and removing containers/network for sg-${user} ..."
  compose_for_user "${user}" down --remove-orphans || true

  if [ "${purge}" -eq 1 ]; then
    printf "Type '%s' to permanently DELETE all data & quota disk for tenant '%s': " "${user}" "${user}"
    local confirm
    read -r confirm
    [ "${confirm}" = "${user}" ] || die "Confirmation mismatch; aborting data deletion."
    if [ "$(id -u)" -eq 0 ]; then
      "${QUOTA_SCRIPT}" delete "${user}"
    else
      info "Not running as root — remove quota disk manually with: sudo ${QUOTA_SCRIPT} delete ${user}"
    fi
  fi

  rm -f "${env_file}"
  info "Removed tenant config ${env_file}. Other tenants were not affected."
}

main() {
  local cmd="${1:-}"
  [ -n "${cmd}" ] || { usage; exit 1; }
  shift

  case "${cmd}" in
    pull)    cmd_pull "$@" ;;
    build)   cmd_build "$@" ;;
    add)     cmd_add "$@" ;;
    up)      cmd_up "$@" ;;
    down)    cmd_down "$@" ;;
    restart) cmd_restart "$@" ;;
    status)  cmd_status "$@" ;;
    logs)    cmd_logs "$@" ;;
    shell)   cmd_shell "$@" ;;
    verify)  cmd_verify "$@" ;;
    remove)  cmd_remove "$@" ;;
    -h|--help|help) usage ;;
    *) die "Unknown command: ${cmd}. Run './sandbox.sh --help' for usage." ;;
  esac
}

main "$@"
