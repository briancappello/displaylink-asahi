#!/usr/bin/env bash
#
# build-and-install.sh — build and install DisplayLink + optimized EVDI driver.
#
# On Fedora / Fedora Asahi Linux (dnf present):
#   1. Installs any missing build/DKMS prerequisites via dnf
#   2. Builds the RPM (default: `make rpm-github`)
#   3. Installs, upgrades, or reinstalls the built RPM via dnf
#   4. Verifies DKMS status for the running kernel and reloads `evdi` if needed
#
# On non-RPM DKMS hosts (Arch / CachyOS / Debian / Ubuntu):
#   Delegates to `sudo ./scripts/apply-evdi-dkms-patch.sh` (passing through args).
#
# Usage:
#   ./build-and-install.sh [options]
#
# Options (RPM hosts):
#   -y, --yes         Pass -y to dnf (non-interactive)
#       --build-only  Build the RPM without installing it
#       --clean       Run `make clean-all` first (forces fresh source downloads)
#       --rawhide     Build against upstream DisplayLink/evdi main (`make rawhide`)
#       --bundled     Build with evdi bundled in the Synaptics zip (`make rpm`)
#       --skip-deps   Skip checking/installing build & DKMS dependencies
#       --no-reload   Skip reloading the `evdi` kernel module after install
#   -h, --help        Show this help message
#

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "${REPO_DIR}"

log()  { echo "[displaylink-install] $*"; }
warn() { echo "[displaylink-install] WARNING: $*" >&2; }
die()  { echo "[displaylink-install] ERROR: $*" >&2; exit 1; }

run_root() {
  if [[ ${EUID} -eq 0 ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

run_builder() {
  if [[ ${EUID} -eq 0 && -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]] && command -v runuser >/dev/null 2>&1; then
    runuser -u "${SUDO_USER}" -- "$@"
  else
    "$@"
  fi
}

# Non-RPM hosts: delegate directly to the cross-distro DKMS patch script.
if ! command -v dnf >/dev/null 2>&1; then
  for arg in "$@"; do
    if [[ "${arg}" == "-h" || "${arg}" == "--help" ]]; then
      sed -n '2,26p' "$0"
      exit 0
    fi
  done
  log "dnf not detected; delegating to scripts/apply-evdi-dkms-patch.sh..."
  if [[ ${EUID} -eq 0 ]]; then
    exec "${REPO_DIR}/scripts/apply-evdi-dkms-patch.sh" "$@"
  else
    exec sudo "${REPO_DIR}/scripts/apply-evdi-dkms-patch.sh" "$@"
  fi
fi

DNF_YES=()
BUILD_ONLY=0
DO_CLEAN=0
MODE="github"
SKIP_DEPS=0
NO_RELOAD=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -y|--yes)     DNF_YES=(-y); shift ;;
    --build-only) BUILD_ONLY=1; shift ;;
    --clean)      DO_CLEAN=1; shift ;;
    --rawhide)    MODE="rawhide"; shift ;;
    --bundled)    MODE="bundled"; shift ;;
    --skip-deps)  SKIP_DEPS=1; shift ;;
    --no-reload)  NO_RELOAD=1; shift ;;
    -h|--help)    sed -n '2,26p' "$0"; exit 0 ;;
    *)            die "Unknown option: $1 (use --help for usage)" ;;
  esac
done

ARCH="$(uname -m)"
KVER="$(uname -r)"
VERSION="$(awk -F':=' '/^VERSION[[:space:]]*:=/ {gsub(/[[:space:]]/, "", $2); print $2}' Makefile)"
RELEASE="$(awk -F':=' '/^RELEASE[[:space:]]*:=/ {gsub(/[[:space:]]/, "", $2); print $2}' Makefile)"

[[ -n "${VERSION}" && -n "${RELEASE}" ]] || die "Failed to parse VERSION/RELEASE from Makefile."

# ---------------------------------------------------------------------------
# 1. Ensure build & runtime prerequisites are installed
# ---------------------------------------------------------------------------
if [[ "${SKIP_DEPS}" -eq 0 ]]; then
  REQUIRED_PKGS=(
    rpm-build
    make
    gcc
    gcc-c++
    libdrm-devel
    systemd-rpm-macros
    glibc-devel
    patch
  )

  if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    REQUIRED_PKGS+=(curl)
  fi

  if [[ "${MODE}" == "rawhide" ]]; then
    REQUIRED_PKGS+=(git)
  fi

  if [[ "${BUILD_ONLY}" -eq 0 ]]; then
    REQUIRED_PKGS+=(dkms)
  fi

  MISSING_PKGS=()
  for pkg in "${REQUIRED_PKGS[@]}"; do
    if ! rpm -q "${pkg}" >/dev/null 2>&1; then
      MISSING_PKGS+=("${pkg}")
    fi
  done

  if [[ "${BUILD_ONLY}" -eq 0 ]]; then
    if [[ -d "/lib/modules/${KVER}/build" ]]; then
      log "Found kernel build tree at /lib/modules/${KVER}/build; skipping kernel-*-devel install."
    elif ! KERNEL_OWNER="$(rpm -qf --qf '%{NAME}\n' "/lib/modules/${KVER}" 2>/dev/null)"; then
      BUILD_LINK=""
      if [[ -L "/lib/modules/${KVER}/build" ]]; then
        BUILD_LINK=" (broken symlink -> $(readlink "/lib/modules/${KVER}/build"))"
      fi
      die "Running custom (non-RPM) kernel ${KVER}, but /lib/modules/${KVER}/build is missing${BUILD_LINK}.
DKMS cannot compile evdi without the build tree for ${KVER} (.config, Module.symvers, scripts/).
Point /lib/modules/${KVER}/build at your kernel build directory (sudo ln -sfn <path> /lib/modules/${KVER}/build) and re-run,
or pass --build-only to build the RPM without installing."
    elif grep -q '^kernel-16k' <<< "${KERNEL_OWNER}"; then
      MISSING_PKGS+=(kernel-16k-devel)
    else
      MISSING_PKGS+=(kernel-devel)
    fi
  fi

  if [[ ${#MISSING_PKGS[@]} -gt 0 ]]; then
    log "Installing missing packages: ${MISSING_PKGS[*]}"
    run_root dnf install ${DNF_YES[@]+"${DNF_YES[@]}"} "${MISSING_PKGS[@]}"
  else
    log "All required build/DKMS packages are already installed."
  fi
fi

# ---------------------------------------------------------------------------
# 2. Build the RPM
# ---------------------------------------------------------------------------
if [[ "${DO_CLEAN}" -eq 1 ]]; then
  log "Cleaning previous build artifacts and downloaded sources..."
  run_builder make clean-all
fi

RPM_PATH=""
case "${MODE}" in
  github)
    RPM_PATH="${ARCH}/displaylink-${VERSION}-${RELEASE}.github_evdi.${ARCH}.rpm"
    rm -f "${RPM_PATH}"
    log "Building ${RPM_PATH} via 'make rpm-github'..."
    run_builder make rpm-github
    ;;
  bundled)
    RPM_PATH="${ARCH}/displaylink-${VERSION}-${RELEASE}.${ARCH}.rpm"
    rm -f "${RPM_PATH}"
    log "Building ${RPM_PATH} via 'make rpm'..."
    run_builder make rpm
    ;;
  rawhide)
    log "Building rawhide RPM from upstream DisplayLink/evdi main via 'make rawhide'..."
    run_builder make rawhide
    RPM_PATH=""
    for candidate in "${ARCH}/displaylink-${VERSION}-${RELEASE}.rawhide."*.github_evdi."${ARCH}.rpm"; do
      if [[ -f "${candidate}" && ( -z "${RPM_PATH}" || "${candidate}" -nt "${RPM_PATH}" ) ]]; then
        RPM_PATH="${candidate}"
      fi
    done
    ;;
esac

[[ -n "${RPM_PATH}" && -f "${RPM_PATH}" ]] || die "Expected built RPM not found: ${RPM_PATH:-<none>}"
log "Built RPM: ${RPM_PATH}"

if [[ "${BUILD_ONLY}" -eq 1 ]]; then
  log "Skipping installation (--build-only)."
  exit 0
fi

# ---------------------------------------------------------------------------
# 3. Install, upgrade, or reinstall the built RPM
# ---------------------------------------------------------------------------
RPM_NEVRA="$(rpm -qp --qf '%{NAME}-%{VERSION}-%{RELEASE}.%{ARCH}' "${RPM_PATH}")"
RPM_EVDI_VER="$(rpm -qp --qf '%{VERSION}-%{RELEASE}' "${RPM_PATH}")"
if rpm -q "${RPM_NEVRA}" >/dev/null 2>&1; then
  log "${RPM_NEVRA} is already installed; reinstalling..."
  run_root dnf reinstall ${DNF_YES[@]+"${DNF_YES[@]}"} "${RPM_PATH}"
  log "Rebuilding evdi/${RPM_EVDI_VER} via DKMS for ${KVER}..."
  run_root dkms remove "evdi/${RPM_EVDI_VER}" -k "${KVER}" || true
  run_root dkms build "evdi/${RPM_EVDI_VER}" -k "${KVER}"
  run_root dkms install "evdi/${RPM_EVDI_VER}" -k "${KVER}"
else
  log "Installing ${RPM_NEVRA}..."
  run_root dnf install ${DNF_YES[@]+"${DNF_YES[@]}"} "${RPM_PATH}"
fi

# ---------------------------------------------------------------------------
# 4. Verify DKMS build and reload evdi if an older version is still loaded
# ---------------------------------------------------------------------------
log "Checking DKMS status for kernel ${KVER}..."
DKMS_OUT="$(dkms status -m evdi 2>/dev/null || true)"
if [[ -n "${DKMS_OUT}" ]]; then
  echo "${DKMS_OUT}"
fi

if ! dkms status -m evdi -k "${KVER}" 2>/dev/null | grep -q "installed"; then
  warn "DKMS does not show evdi installed for running kernel ${KVER}."
  if [[ ! -d "/lib/modules/${KVER}/build" ]]; then
    warn "Kernel build directory /lib/modules/${KVER}/build is missing."
    warn "Install matching kernel headers/devel for ${KVER}, then run: sudo dkms autoinstall -k ${KVER}"
  else
    warn "Check /var/log/displaylink/displaylink.log and /var/lib/dkms/evdi/*/build/make.log for details."
  fi
  exit 1
fi

EXPECTED_SRCVER="$(modinfo -F srcversion -k "${KVER}" evdi 2>/dev/null || true)"
LOADED_SRCVER="$(cat /sys/module/evdi/srcversion 2>/dev/null || true)"

if [[ "${NO_RELOAD}" -eq 0 && -d /sys/module/evdi && -n "${EXPECTED_SRCVER}" && "${LOADED_SRCVER}" != "${EXPECTED_SRCVER}" ]]; then
  log "A different evdi module is currently loaded (${LOADED_SRCVER:-unknown} != ${EXPECTED_SRCVER}); attempting reload..."

  if systemctl is-active --quiet displaylink-driver.service; then
    run_root systemctl kill --signal=SIGKILL displaylink-driver.service 2>/dev/null || true
    sleep 1
    run_root systemctl stop displaylink-driver.service 2>/dev/null || true
  fi
  run_root pkill -9 -x DisplayLinkMana 2>/dev/null || true
  sleep 1

  if [[ -e /sys/devices/evdi/remove_all ]]; then
    run_root sh -c 'echo 1 > /sys/devices/evdi/remove_all' 2>/dev/null || true
    for _ in 1 2 3 4 5; do
      refcnt="$(cat /sys/module/evdi/refcnt 2>/dev/null || echo 0)"
      [[ "${refcnt}" == "0" ]] && break
      sleep 1
    done
  fi

  UNLOAD_BUSY=0
  if run_root rmmod evdi 2>/dev/null; then
    run_root modprobe evdi
  else
    UNLOAD_BUSY=1
  fi

  run_root systemctl start displaylink-driver.service || true
  sleep 2
  grep -lw 17e9 /sys/bus/usb/devices/*/idVendor 2>/dev/null | while IFS= read -r f; do
    run_root udevadm trigger --action=add "$(dirname "$f")" || true
  done

  LOADED_SRCVER="$(cat /sys/module/evdi/srcversion 2>/dev/null || true)"
  if [[ "${LOADED_SRCVER}" == "${EXPECTED_SRCVER}" ]]; then
    log "Reloaded evdi successfully (srcversion=${LOADED_SRCVER})."
  elif [[ "${UNLOAD_BUSY}" -eq 1 ]]; then
    REFCNT="$(cat /sys/module/evdi/refcnt 2>/dev/null || echo '?')"
    log "Installed evdi for kernel ${KVER}, but please reboot (or log out and back in) to activate it:"
    log "the currently loaded evdi module could not be unloaded while in use (refcnt=${REFCNT})."
  else
    warn "evdi loaded srcversion (${LOADED_SRCVER:-none}) still differs from installed (${EXPECTED_SRCVER})."
  fi
fi

if [[ -d /sys/module/evdi/parameters ]]; then
  log "Active evdi module parameters:"
  grep . /sys/module/evdi/parameters/* 2>/dev/null || true
fi

log "Done."
