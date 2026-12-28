#!/usr/bin/env bash
#
# scripts/apply-evdi-dkms-patch.sh — apply or revert evdi-cpu-optimizations.patch
# on non-RPM hosts using DKMS (e.g. Arch / CachyOS / Debian / Ubuntu).
#
# Usage:
#   sudo ./scripts/apply-evdi-dkms-patch.sh           # Apply patch, rebuild DKMS, reload evdi
#   sudo ./scripts/apply-evdi-dkms-patch.sh --revert  # Restore original source, rebuild, reload
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PATCH_FILE="${REPO_DIR}/evdi-cpu-optimizations.patch"
ACTION="apply"
KVER="$(uname -r)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --revert) ACTION="revert"; shift ;;
    --kver)   KVER="$2"; shift 2 ;;
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "This script must be run as root (sudo)." >&2
  exit 1
fi

log() { echo "[evdi-dkms-patch] $*"; }
warn() { echo "[evdi-dkms-patch] WARNING: $*" >&2; }

# Find installed evdi DKMS version
EVDI_LINE="$(dkms status -m evdi | head -n 1 || true)"
if [[ -z "${EVDI_LINE}" ]]; then
  echo "ERROR: No evdi DKMS module found in 'dkms status'." >&2
  exit 1
fi
EVDI_VER="$(echo "${EVDI_LINE}" | sed -E 's|^evdi/([^,]+),.*|\1|')"
SRC_DIR="/usr/src/evdi-${EVDI_VER}"
BACKUP_DIR="/var/tmp/evdi-${EVDI_VER}.orig-backup"

if [[ ! -d "${SRC_DIR}" ]]; then
  echo "ERROR: Expected DKMS source dir not found: ${SRC_DIR}" >&2
  exit 1
fi

log "Detected DKMS module: evdi/${EVDI_VER} (${SRC_DIR}) for kernel ${KVER}"

if [[ "${ACTION}" == "apply" ]]; then
  if [[ ! -d "${BACKUP_DIR}" ]]; then
    log "Backing up original source to ${BACKUP_DIR}..."
    cp -a "${SRC_DIR}" "${BACKUP_DIR}"
  fi

  if grep -q "evdi_diff_tiles" "${SRC_DIR}/evdi_params.c" 2>/dev/null; then
    log "Patch already applied in ${SRC_DIR}."
  else
    log "Applying ${PATCH_FILE} to ${SRC_DIR}..."
    (cd "${SRC_DIR}" && patch --batch --no-backup-if-mismatch -p2 < "${PATCH_FILE}")
  fi
else
  if [[ ! -d "${BACKUP_DIR}" ]]; then
    echo "ERROR: No backup found at ${BACKUP_DIR}; cannot revert." >&2
    exit 1
  fi
  log "Restoring original source from ${BACKUP_DIR}..."
  rm -rf "${SRC_DIR}"
  cp -a "${BACKUP_DIR}" "${SRC_DIR}"
fi

log "Rebuilding and installing evdi/${EVDI_VER} via DKMS for ${KVER}..."
dkms build -m evdi -v "${EVDI_VER}" -k "${KVER}" --force
dkms install -m evdi -v "${EVDI_VER}" -k "${KVER}" --force

# Detect displaylink systemd service name (displaylink-driver on Fedora, displaylink on Arch)
DL_SVC=""
for svc in displaylink-driver.service displaylink.service; do
  if systemctl list-unit-files "${svc}" --no-legend 2>/dev/null | grep -q "${svc}"; then
    DL_SVC="${svc}"
    break
  fi
done

log "Stopping ${DL_SVC:-DisplayLinkManager} and reloading evdi..."
if [[ -n "${DL_SVC}" ]] && systemctl is-active --quiet "${DL_SVC}"; then
  systemctl kill --signal=SIGKILL "${DL_SVC}" 2>/dev/null || true
  sleep 1
  systemctl stop "${DL_SVC}" 2>/dev/null || true
fi
pkill -9 -x DisplayLinkMana 2>/dev/null || true
sleep 1

if [[ -w /sys/devices/evdi/remove_all ]]; then
  echo 1 > /sys/devices/evdi/remove_all 2>/dev/null || true
  sleep 1
fi

RELOADED=0
if lsmod | grep -qw evdi; then
  if modprobe -r evdi 2>/dev/null; then
    modprobe evdi
    RELOADED=1
  else
    warn "evdi is still held open by the compositor (e.g. kwin_wayland). Log out or reboot to load the newly built module."
  fi
else
  modprobe evdi
  RELOADED=1
fi

if [[ -n "${DL_SVC}" ]]; then
  log "Starting ${DL_SVC}..."
  systemctl start "${DL_SVC}"
  sleep 2
  grep -lw 17e9 /sys/bus/usb/devices/*/idVendor 2>/dev/null | while IFS= read -r f; do
    udevadm trigger --action=add "$(dirname "$f")"
  done
fi

if [[ "${RELOADED}" -eq 1 ]]; then
  log "Reloaded evdi successfully! Active parameters:"
  grep . /sys/module/evdi/parameters/* 2>/dev/null || true
fi
