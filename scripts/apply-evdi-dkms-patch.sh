#!/usr/bin/env bash
#
# scripts/apply-evdi-dkms-patch.sh — apply or revert evdi-cpu-optimizations.patch
# on non-RPM hosts using DKMS (e.g. Arch / CachyOS / Debian / Ubuntu).
#
# Usage:
#   sudo ./scripts/apply-evdi-dkms-patch.sh               # Apply patch, rebuild DKMS, reload evdi
#   sudo ./scripts/apply-evdi-dkms-patch.sh --reload-only # Just reload evdi + restart service
#   sudo ./scripts/apply-evdi-dkms-patch.sh --revert      # Restore original source, rebuild, reload
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PATCH_FILE="${REPO_DIR}/evdi-cpu-optimizations.patch"
COMPAT_74_PATCH="${REPO_DIR}/evdi-linux-7.4-compat.patch"
ACTION="apply"
KVER="$(uname -r)"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --revert)      ACTION="revert"; shift ;;
    --reload-only) ACTION="reload"; shift ;;
    --kver)        KVER="$2"; shift 2 ;;
    -h|--help)     sed -n '2,10p' "$0"; exit 0 ;;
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

if [[ "${ACTION}" != "reload" ]]; then
  log "Detected DKMS module: evdi/${EVDI_VER} (${SRC_DIR}) for kernel ${KVER}"
  STAMP_FILE="${SRC_DIR}/.evdi-cpu-optimizations.sha256"
  if [[ -f "${COMPAT_74_PATCH}" ]]; then
    PATCH_SHA="$(cat "${PATCH_FILE}" "${COMPAT_74_PATCH}" | sha256sum | awk '{print $1}')"
  else
    PATCH_SHA="$(sha256sum "${PATCH_FILE}" | awk '{print $1}')"
  fi
  NEED_BUILD=1

  if [[ "${ACTION}" == "apply" ]]; then
    if [[ ! -d "${BACKUP_DIR}" ]]; then
      if grep -q "evdi_diff_tiles" "${SRC_DIR}/evdi_params.c" 2>/dev/null; then
        echo "ERROR: ${SRC_DIR} is already patched, but pristine backup ${BACKUP_DIR} is missing." >&2
        echo "Reinstall your distro's evdi-dkms package first so the updated patch can apply cleanly." >&2
        exit 1
      fi
      log "Backing up original source to ${BACKUP_DIR}..."
      cp -a "${SRC_DIR}" "${BACKUP_DIR}"
    fi

    CUR_SHA="$(cat "${STAMP_FILE}" 2>/dev/null || true)"
    if [[ "${CUR_SHA}" == "${PATCH_SHA}" ]] && dkms status -m evdi -v "${EVDI_VER}" -k "${KVER}" | grep -q "installed"; then
      log "Exact patch (${PATCH_SHA:0:12}) is already built and installed for ${KVER}."
      NEED_BUILD=0
    else
      log "Restoring pristine source from ${BACKUP_DIR} and applying ${PATCH_FILE} (${PATCH_SHA:0:12})..."
      rm -rf "${SRC_DIR}"
      cp -a "${BACKUP_DIR}" "${SRC_DIR}"
      (cd "${SRC_DIR}" && patch --batch --no-backup-if-mismatch -p2 < "${PATCH_FILE}")
      if [[ -f "${COMPAT_74_PATCH}" ]] && grep -q "drm/drm_fb_helper.h" "${SRC_DIR}/evdi_drm_drv.h" 2>/dev/null; then
        log "Applying Linux 7.4 compatibility patch (${COMPAT_74_PATCH})..."
        (cd "${SRC_DIR}" && patch --batch --no-backup-if-mismatch -p2 < "${COMPAT_74_PATCH}")
      fi
      echo "${PATCH_SHA}" > "${STAMP_FILE}"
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

  if [[ "${NEED_BUILD}" -eq 1 ]]; then
    log "Rebuilding and installing evdi/${EVDI_VER} via DKMS for ${KVER}..."
    dkms build -m evdi -v "${EVDI_VER}" -k "${KVER}" --force
    dkms install -m evdi -v "${EVDI_VER}" -k "${KVER}" --force
  fi
fi

# Detect displaylink systemd service name (displaylink-driver on Fedora, displaylink on Arch)
DL_SVC=""
for svc in displaylink-driver.service displaylink.service; do
  if systemctl cat "${svc}" >/dev/null 2>&1; then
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
  for _ in 1 2 3 4 5; do
    refcnt="$(cat /sys/module/evdi/refcnt 2>/dev/null || echo 0)"
    [[ "${refcnt}" == "0" ]] && break
    sleep 1
  done
fi

EXPECTED_SRCVER="$(modinfo -F srcversion -k "${KVER}" evdi 2>/dev/null || true)"
RELOADED=0
UNLOAD_BUSY=0
REFCNT=""
if [[ -d /sys/module/evdi ]]; then
  if rmmod evdi 2>/dev/null; then
    modprobe evdi
  else
    UNLOAD_BUSY=1
    REFCNT="$(cat /sys/module/evdi/refcnt 2>/dev/null || echo '?')"
  fi
else
  modprobe evdi
fi

LOADED_SRCVER="$(cat /sys/module/evdi/srcversion 2>/dev/null || true)"
if [[ -n "${EXPECTED_SRCVER}" && "${LOADED_SRCVER}" == "${EXPECTED_SRCVER}" ]]; then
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
  log "Reloaded evdi successfully! Active parameters (srcversion=${LOADED_SRCVER}):"
  grep . /sys/module/evdi/parameters/* 2>/dev/null || true
elif [[ "${UNLOAD_BUSY}" -eq 1 ]]; then
  log "evdi/${EVDI_VER} is installed for kernel ${KVER}, but please reboot (or log out and back in) to activate it:"
  log "the currently loaded evdi module could not be unloaded while in use (refcnt=${REFCNT}; likely held open by compositor/Xwayland/logind)."
  if [[ "${ACTION}" == "reload" ]]; then
    exit 1
  fi
else
  warn "evdi module failed to load the installed version (loaded=${LOADED_SRCVER:-none}, installed=${EXPECTED_SRCVER:-unknown})."
  exit 1
fi
