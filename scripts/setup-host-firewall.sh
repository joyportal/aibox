#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# setup-host-firewall.sh — Multi-Tenant Sandbox Host Firewall Hardening
# ==============================================================================
# Enforces strict L3 network isolation for all sandbox networks (172.30.0.0/16):
#   1. Blocks inter-tenant lateral movement (172.30.0.0/16 <-> 172.30.0.0/16)
#   2. Blocks cloud metadata endpoints (169.254.0.0/16, fd00:ec2::254, fe80::/10)
#   3. Blocks RFC1918, CGNAT/Tailscale (100.64.0.0/10), loopback, & Docker bridge
#   4. Blocks sandbox containers from accessing ANY host port (SSH, DBs, APIs)
#   5. Allows public internet egress (LLM APIs, git, npm, Cloudflare Tunnel)
#
# Usage:
#   sudo ./scripts/setup-host-firewall.sh apply [--install-systemd]
#   sudo ./scripts/setup-host-firewall.sh status
#   sudo ./scripts/setup-host-firewall.sh remove
# ==============================================================================

SANDBOX_POOL_CIDR="${SANDBOX_POOL_CIDR:-172.30.0.0/16}"
FWD_CHAIN="AIBOX-ISOLATION"
IN_CHAIN="AIBOX-HOST-INPUT"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SYSTEMD_UNIT="/etc/systemd/system/aibox-firewall.service"

die() {
  printf '[firewall] ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '[firewall] %s\n' "$*"
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "Must be run as root (use sudo)."
}

ensure_chain_and_jump() {
  local ipt="$1"
  local parent="$2"
  local child="$3"
  shift 3

  "${ipt}" -N "${child}" 2>/dev/null || true
  "${ipt}" -F "${child}"

  # Ensure jump rule exists at top of parent chain without duplicating
  if ! "${ipt}" -C "${parent}" "$@" -j "${child}" 2>/dev/null; then
    "${ipt}" -I "${parent}" 1 "$@" -j "${child}"
  fi
}

apply_ipv4() {
  # Ensure DOCKER-USER exists (created by dockerd)
  if ! iptables -L DOCKER-USER -n >/dev/null 2>&1; then
    die "DOCKER-USER chain does not exist. Start dockerd first (systemctl start docker)."
  fi

  # --- FORWARD (DOCKER-USER) rules for sandbox traffic ---
  ensure_chain_and_jump iptables DOCKER-USER "${FWD_CHAIN}" -s "${SANDBOX_POOL_CIDR}"

  # Allow established/related return traffic
  iptables -A "${FWD_CHAIN}" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN

  # If br_netfilter is loaded (bridge-nf-call-iptables=1), allow L2 intra-bridge
  # traffic (e.g. cloudflared -> sandbox:6901 inside the SAME tenant's bridge)
  if iptables -m physdev --help >/dev/null 2>&1; then
    iptables -A "${FWD_CHAIN}" -m physdev --physdev-is-bridged -j RETURN 2>/dev/null || true
  fi

  # 1. Block ALL cross-tenant traffic within sandbox pool
  iptables -A "${FWD_CHAIN}" -d "${SANDBOX_POOL_CIDR}" -j DROP

  # 2. Block Cloud Instance Metadata Service (AWS/GCP/Azure/Hetzner/DO/Vultr)
  iptables -A "${FWD_CHAIN}" -d 169.254.0.0/16 -j DROP

  # 3. Block private LAN / VPC / Docker default bridge / Tailscale CGNAT / loopback / multicast
  iptables -A "${FWD_CHAIN}" -d 10.0.0.0/8 -j DROP
  iptables -A "${FWD_CHAIN}" -d 172.16.0.0/12 -j DROP
  iptables -A "${FWD_CHAIN}" -d 192.168.0.0/16 -j DROP
  iptables -A "${FWD_CHAIN}" -d 100.64.0.0/10 -j DROP
  iptables -A "${FWD_CHAIN}" -d 127.0.0.0/8 -j DROP
  iptables -A "${FWD_CHAIN}" -d 224.0.0.0/4 -j DROP
  iptables -A "${FWD_CHAIN}" -d 240.0.0.0/4 -j DROP

  # 4. Allow remaining public internet egress
  iptables -A "${FWD_CHAIN}" -j RETURN

  # --- INPUT rules: block sandbox containers from probing ANY host service ---
  ensure_chain_and_jump iptables INPUT "${IN_CHAIN}" -i br-sg+
  iptables -A "${IN_CHAIN}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  iptables -A "${IN_CHAIN}" -j DROP

  info "Applied IPv4 isolation rules for ${SANDBOX_POOL_CIDR} (DOCKER-USER + INPUT)."
}

apply_ipv6() {
  if ! command -v ip6tables >/dev/null 2>&1; then
    return 0
  fi

  # Block IPv6 host access from tenant bridges
  ensure_chain_and_jump ip6tables INPUT "${IN_CHAIN}" -i br-sg+
  ip6tables -A "${IN_CHAIN}" -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
  ip6tables -A "${IN_CHAIN}" -j DROP

  if ip6tables -L DOCKER-USER -n >/dev/null 2>&1; then
    ensure_chain_and_jump ip6tables DOCKER-USER "${FWD_CHAIN}" -i br-sg+
    ip6tables -A "${FWD_CHAIN}" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
    ip6tables -A "${FWD_CHAIN}" -d fe80::/10 -j DROP
    ip6tables -A "${FWD_CHAIN}" -d fc00::/7 -j DROP
    ip6tables -A "${FWD_CHAIN}" -d ::1/128 -j DROP
    ip6tables -A "${FWD_CHAIN}" -j RETURN
  fi

  info "Applied IPv6 isolation rules for br-sg+ bridges."
}

install_systemd_unit() {
  cat > "${SYSTEMD_UNIT}" <<EOF
[Unit]
Description=AIBox Multi-Tenant Docker Sandbox Firewall Isolation
After=network-online.target docker.service
Requires=docker.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SCRIPT_PATH} apply
ExecStop=${SCRIPT_PATH} remove

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable --now aibox-firewall.service
  info "Installed and enabled ${SYSTEMD_UNIT} (rules will auto-apply after reboot/docker restart)."
}

cmd_apply() {
  require_root
  local install_systemd=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --install-systemd) install_systemd=1 ;;
      *) die "Unknown option: $1" ;;
    esac
    shift
  done

  apply_ipv4
  apply_ipv6

  if [ "${install_systemd}" -eq 1 ]; then
    install_systemd_unit
  fi
}

cmd_remove() {
  require_root
  iptables -D DOCKER-USER -s "${SANDBOX_POOL_CIDR}" -j "${FWD_CHAIN}" 2>/dev/null || true
  iptables -F "${FWD_CHAIN}" 2>/dev/null || true
  iptables -X "${FWD_CHAIN}" 2>/dev/null || true

  iptables -D INPUT -i br-sg+ -j "${IN_CHAIN}" 2>/dev/null || true
  iptables -F "${IN_CHAIN}" 2>/dev/null || true
  iptables -X "${IN_CHAIN}" 2>/dev/null || true

  if command -v ip6tables >/dev/null 2>&1; then
    ip6tables -D DOCKER-USER -i br-sg+ -j "${FWD_CHAIN}" 2>/dev/null || true
    ip6tables -F "${FWD_CHAIN}" 2>/dev/null || true
    ip6tables -X "${FWD_CHAIN}" 2>/dev/null || true

    ip6tables -D INPUT -i br-sg+ -j "${IN_CHAIN}" 2>/dev/null || true
    ip6tables -F "${IN_CHAIN}" 2>/dev/null || true
    ip6tables -X "${IN_CHAIN}" 2>/dev/null || true
  fi

  info "Removed AIBox firewall isolation chains."
}

cmd_status() {
  require_root
  printf '=== IPv4 DOCKER-USER ===\n'
  iptables -L DOCKER-USER -n -v --line-numbers 2>/dev/null || true
  printf '\n=== IPv4 %s ===\n' "${FWD_CHAIN}"
  iptables -L "${FWD_CHAIN}" -n -v --line-numbers 2>/dev/null || printf '(not configured)\n'
  printf '\n=== IPv4 %s ===\n' "${IN_CHAIN}"
  iptables -L "${IN_CHAIN}" -n -v --line-numbers 2>/dev/null || printf '(not configured)\n'
}

main() {
  local cmd="${1:-status}"
  shift || true
  case "${cmd}" in
    apply)  cmd_apply "$@" ;;
    remove) cmd_remove "$@" ;;
    status) cmd_status "$@" ;;
    *) die "Usage: sudo $0 <apply [--install-systemd]|status|remove>" ;;
  esac
}

main "$@"
