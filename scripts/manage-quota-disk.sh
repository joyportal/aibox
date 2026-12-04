#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# manage-quota-disk.sh — Per-Tenant Fixed-Size Sparse ext4 Loop Disk Quotas
# ==============================================================================
# Enforces hard per-user disk caps on any Linux filesystem (ext4/xfs/btrfs/zfs)
# so no single user or runaway agent can fill the VPS's 200GB disk.
#
# Layout:
#   Disk image: /srv/sandboxes/images/<user>.img (sparse ext4, mode 0600)
#   Mountpoint: /srv/sandboxes/<user>/home       (loop,nodev,nosuid,noatime)
#   fstab tag:  # aibox:<user>
#
# Usage:
#   sudo ./scripts/manage-quota-disk.sh create <user> [size=50G] [uid=2001] [gid=2001]
#   sudo ./scripts/manage-quota-disk.sh mount <user>
#   sudo ./scripts/manage-quota-disk.sh umount <user>
#   sudo ./scripts/manage-quota-disk.sh status
#   sudo ./scripts/manage-quota-disk.sh delete <user>
# ==============================================================================

BASE_DIR="${SANDBOX_BASE_DIR:-/srv/sandboxes}"
IMG_DIR="${BASE_DIR}/images"
FSTAB="/etc/fstab"

die() {
  printf '[quota] ERROR: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '[quota] %s\n' "$*"
}

require_root() {
  [ "$(id -u)" -eq 0 ] || die "Must be run as root (use sudo)."
}

validate_user() {
  [[ "$1" =~ ^[a-z][a-z0-9-]{1,19}$ ]] || die "Invalid username: $1"
}

cmd_create() {
  require_root
  [ "$#" -ge 1 ] || die "Usage: sudo $0 create <user> [size=50G] [uid=2001] [gid=2001]"
  local user="$1"
  local size="${2:-50G}"
  local uid="${3:-2001}"
  local gid="${4:-2001}"

  validate_user "${user}"
  [[ "${size}" =~ ^[0-9]+[GM]$ ]] || die "Invalid size '${size}' (expected e.g. 50G or 51200M)"
  [[ "${uid}" =~ ^[0-9]+$ ]] && [[ "${gid}" =~ ^[0-9]+$ ]] || die "UID/GID must be numeric"

  local img="${IMG_DIR}/${user}.img"
  local user_dir="${BASE_DIR}/${user}"
  local mnt="${user_dir}/home"
  local fstab_tag="# aibox:${user}"

  [ ! -e "${img}" ] || die "Quota disk image already exists: ${img}"

  mkdir -p "${IMG_DIR}" "${mnt}"
  chmod 0700 "${IMG_DIR}"

  info "Creating sparse ${size} ext4 disk image at ${img} ..."
  truncate -s "${size}" "${img}"
  chmod 0600 "${img}"
  # -m 1 reserves only 1% for root instead of default 5%
  mkfs.ext4 -F -q -m 1 -L "sg-${user:0:12}" "${img}"

  # Add idempotent fstab entry with nodev,nosuid,nofail
  if ! grep -Fq "${fstab_tag}" "${FSTAB}"; then
    printf '%s %s ext4 loop,nodev,nosuid,noatime,nofail 0 2 %s\n' \
      "${img}" "${mnt}" "${fstab_tag}" >> "${FSTAB}"
  fi

  mount "${mnt}"
  chown "${uid}:${gid}" "${user_dir}" "${mnt}"
  chmod 0700 "${user_dir}" "${mnt}"

  info "Mounted ${img} -> ${mnt} (cap=${size}, owner=${uid}:${gid}, opts=nodev,nosuid)"
}

cmd_mount() {
  require_root
  [ "$#" -eq 1 ] || die "Usage: sudo $0 mount <user>"
  local user="$1"
  validate_user "${user}"
  local mnt="${BASE_DIR}/${user}/home"
  if mountpoint -q "${mnt}"; then
    info "Already mounted: ${mnt}"
  else
    mount "${mnt}"
    info "Mounted: ${mnt}"
  fi
}

cmd_umount() {
  require_root
  [ "$#" -eq 1 ] || die "Usage: sudo $0 umount <user>"
  local user="$1"
  validate_user "${user}"
  local mnt="${BASE_DIR}/${user}/home"
  if mountpoint -q "${mnt}"; then
    umount "${mnt}"
    info "Unmounted: ${mnt}"
  else
    info "Not mounted: ${mnt}"
  fi
}

cmd_status() {
  printf '%-14s %-10s %-10s %-10s %-10s %s\n' "USER" "MOUNTED" "CAP" "USED" "AVAIL" "ACTUAL_IMG_SIZE"
  printf '%-14s %-10s %-10s %-10s %-10s %s\n' "--------------" "----------" "----------" "----------" "----------" "---------------"
  shopt -s nullglob
  local img user mnt mounted cap used avail actual
  for img in "${IMG_DIR}"/*.img; do
    user="$(basename "${img}" .img)"
    mnt="${BASE_DIR}/${user}/home"
    actual="$(du -h "${img}" | awk '{print $1}')"
    if mountpoint -q "${mnt}" 2>/dev/null; then
      mounted="yes"
      read -r cap used avail < <(df -h "${mnt}" | awk 'NR==2 {print $2, $3, $4}')
    else
      mounted="no"
      cap="$(ls -lh "${img}" | awk '{print $5}')"
      used="-"
      avail="-"
    fi
    printf '%-14s %-10s %-10s %-10s %-10s %s\n' "${user}" "${mounted}" "${cap}" "${used}" "${avail}" "${actual}"
  done
  shopt -u nullglob
}

cmd_delete() {
  require_root
  [ "$#" -eq 1 ] || die "Usage: sudo $0 delete <user>"
  local user="$1"
  validate_user "${user}"

  local img="${IMG_DIR}/${user}.img"
  local user_dir="${BASE_DIR}/${user}"
  local mnt="${user_dir}/home"
  local fstab_tag="# aibox:${user}"

  if mountpoint -q "${mnt}" 2>/dev/null; then
    umount "${mnt}"
  fi

  # Remove fstab entry safely
  if grep -Fq "${fstab_tag}" "${FSTAB}"; then
    local tmp_fstab
    tmp_fstab="$(mktemp)"
    grep -Fv "${fstab_tag}" "${FSTAB}" > "${tmp_fstab}"
    cat "${tmp_fstab}" > "${FSTAB}"
    rm -f "${tmp_fstab}"
  fi

  rm -f "${img}"
  rm -rf "${user_dir}"
  info "Deleted quota disk and mountpoint for tenant '${user}'."
}

main() {
  local cmd="${1:-status}"
  shift || true
  case "${cmd}" in
    create) cmd_create "$@" ;;
    mount)  cmd_mount "$@" ;;
    umount) cmd_umount "$@" ;;
    status) cmd_status "$@" ;;
    delete) cmd_delete "$@" ;;
    *) die "Usage: sudo $0 <create|mount|umount|status|delete> [args]" ;;
  esac
}

main "$@"
