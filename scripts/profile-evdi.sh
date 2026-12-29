#!/usr/bin/env bash
#
# scripts/profile-evdi.sh — cross-platform (x86_64 + aarch64 / Asahi Linux)
# DisplayLink + EVDI CPU profiler and live A/B benchmark script.
#
# Usage:
#   sudo ./scripts/profile-evdi.sh                 # Full profile (kprobe + thread split + perf)
#   sudo ./scripts/profile-evdi.sh --ab            # Live A/B benchmark of evdi module params
#   sudo ./scripts/profile-evdi.sh --out FILE      # Write report to FILE
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
OUT="${REPO_DIR}/evdi-profile-$(uname -m).txt"
MODE="profile"
SAMPLE_SECS=5

while [[ $# -gt 0 ]]; do
  case "$1" in
    --ab)
      MODE="ab"
      shift
      ;;
    --out)
      OUT="$2"
      shift 2
      ;;
    --secs)
      SAMPLE_SECS="$2"
      shift 2
      ;;
    -h|--help)
      sed -n '2,11p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ $EUID -ne 0 ]]; then
  echo "This script must be run as root (sudo)." >&2
  exit 1
fi

ARCH="$(uname -m)"
T="/sys/kernel/tracing"
PERF_DATA="/tmp/evdi-perf.$$.data"
ORIG_KPTR="$(cat /proc/sys/kernel/kptr_restrict 2>/dev/null || echo 2)"
ORIG_DIFF_TILES=""
ORIG_FORCE_CLFLUSH=""
[[ -r /sys/module/evdi/parameters/diff_tiles ]] && ORIG_DIFF_TILES="$(cat /sys/module/evdi/parameters/diff_tiles)"
[[ -r /sys/module/evdi/parameters/force_clflush ]] && ORIG_FORCE_CLFLUSH="$(cat /sys/module/evdi/parameters/force_clflush)"

DLM_PID="$(pgrep -n -x DisplayLinkMana 2>/dev/null || pgrep -n -f '/DisplayLinkManager$' 2>/dev/null || true)"
if [[ -z "${DLM_PID}" ]]; then
  echo "ERROR: DisplayLinkManager is not running." >&2
  exit 1
fi

COMP_PID=""
COMP_NAME=""
for c in kwin_wayland gnome-shell sway hyprland cosmic-comp weston Xorg; do
  p="$(pgrep -n -x "${c}" 2>/dev/null || true)"
  if [[ -n "${p}" ]]; then
    COMP_PID="${p}"
    COMP_NAME="${c}"
    break
  fi
done

cleanup() {
  for ev in evdi_grabpix evdi_cur; do
    if [[ -w "${T}/events/kprobes/${ev}/enable" ]]; then
      echo 0 > "${T}/events/kprobes/${ev}/enable" || true
    fi
    if grep -q "${ev}" "${T}/kprobe_events" 2>/dev/null; then
      echo "-:${ev}" >> "${T}/kprobe_events" || true
    fi
  done
  echo "${ORIG_KPTR}" > /proc/sys/kernel/kptr_restrict 2>/dev/null || true
  if [[ -n "${ORIG_DIFF_TILES}" && -w /sys/module/evdi/parameters/diff_tiles ]]; then
    echo "${ORIG_DIFF_TILES}" > /sys/module/evdi/parameters/diff_tiles 2>/dev/null || true
  fi
  if [[ -n "${ORIG_FORCE_CLFLUSH}" && -w /sys/module/evdi/parameters/force_clflush ]]; then
    echo "${ORIG_FORCE_CLFLUSH}" > /sys/module/evdi/parameters/force_clflush 2>/dev/null || true
  fi
  rm -f "${PERF_DATA}"
}
trap cleanup EXIT

sample_threads() {
  local secs="$1"
  local label="$2"
  python3 - "${DLM_PID}" "${COMP_PID}" "${COMP_NAME}" "${secs}" "${label}" <<'PY'
import os, glob, sys, time

dlm_pid = int(sys.argv[1])
comp_pid = int(sys.argv[2]) if sys.argv[2] else None
comp_name = sys.argv[3]
secs = float(sys.argv[4])
label = sys.argv[5]
hz = os.sysconf("SC_CLK_TCK")

def snap(pid):
    res = {}
    for p in glob.glob(f"/proc/{pid}/task/*/stat"):
        try:
            s = open(p).read()
            i = s.rfind(")")
            comm = s[s.find("(")+1:i]
            f = s[i+2:].split()
            tid = p.split("/")[-2]
            vcs = 0
            for line in open(f"/proc/{pid}/task/{tid}/status"):
                if line.startswith("voluntary_ctxt_switches:"):
                    vcs = int(line.split(":")[1].strip())
                    break
            res[tid] = (comm, int(f[11])/hz, int(f[12])/hz, vcs)
        except Exception:
            pass
    return res

targets = [("DisplayLinkManager", dlm_pid)]
if comp_pid:
    targets.append((comp_name, comp_pid))

a = {name: snap(pid) for name, pid in targets}
time.sleep(secs)
b = {name: snap(pid) for name, pid in targets}

print(f"--- Thread CPU ({label}, {secs:.1f}s window) ---")
for name, pid in targets:
    rows = []
    du_tot = ds_tot = 0.0
    for tid, (comm, u2, s2, v2) in b[name].items():
        u1, s1, v1 = a[name].get(tid, (comm, u2, s2, v2))[1:4]
        du, ds, dv = u2 - u1, s2 - s1, v2 - v1
        du_tot += du; ds_tot += ds
        rows.append((du + ds, tid, comm, du/secs*100, ds/secs*100, dv/secs))
    rows.sort(reverse=True)
    print(f"{name} (pid {pid}): user={du_tot/secs*100:.1f}% sys={ds_tot/secs*100:.1f}% total={(du_tot+ds_tot)/secs*100:.1f}%")
    for _, tid, comm, lu, ls, lcs in rows[:8]:
        if lu + ls < 0.2:
            continue
        print(f"  TID {tid:>7}  user={lu:5.1f}%  sys={ls:5.1f}%  vol_cs/s={lcs:6.1f}  {comm}")
PY
}

sample_grabpix_kprobe() {
  local secs="$1"
  local data_reg=""
  case "${ARCH}" in
    x86_64)  data_reg="%si" ;;
    aarch64) data_reg="%x1" ;;
    *)
      echo "Skipping kprobe on unsupported arch: ${ARCH}"
      return 0
      ;;
  esac

  if [[ ! -w "${T}/kprobe_events" ]]; then
    echo "Skipping kprobe: ${T}/kprobe_events not writable"
    return 0
  fi

  for ev in evdi_grabpix evdi_cur; do
    if [[ -w "${T}/events/kprobes/${ev}/enable" ]]; then
      echo 0 > "${T}/events/kprobes/${ev}/enable" || true
    fi
    if grep -q "${ev}" "${T}/kprobe_events" 2>/dev/null; then
      echo "-:${ev}" >> "${T}/kprobe_events" || true
    fi
  done

  # Stable UAPI struct drm_evdi_grabpix layout (identical on x86_64 and aarch64):
  #   +0x04 s32 buf_width, +0x08 s32 buf_height, +0x0c s32 buf_byte_stride,
  #   +0x10 u64 buffer, +0x18 s32 num_rects
  echo "p:evdi_grabpix evdi:evdi_painter_grabpix_ioctl w=+4(${data_reg}):s32 h=+8(${data_reg}):s32 stride=+12(${data_reg}):s32 ubuf=+16(${data_reg}):x64" >> "${T}/kprobe_events"
  echo "p:evdi_cur evdi:copy_cursor_pixels" >> "${T}/kprobe_events" 2>/dev/null || true
  : > "${T}/trace"
  echo 1 > "${T}/events/kprobes/evdi_grabpix/enable"
  [[ -w "${T}/events/kprobes/evdi_cur/enable" ]] && echo 1 > "${T}/events/kprobes/evdi_cur/enable"
  sleep "${secs}"
  echo 0 > "${T}/events/kprobes/evdi_grabpix/enable"
  [[ -w "${T}/events/kprobes/evdi_cur/enable" ]] && echo 0 > "${T}/events/kprobes/evdi_cur/enable"

  python3 - "${T}/trace" "${secs}" <<'PY'
import sys, re, collections
secs = float(sys.argv[2])
by_tid = collections.defaultdict(int)
ubufs = collections.defaultdict(set)
modes = collections.Counter()
total = 0
cur_calls = 0
with open(sys.argv[1], "r", errors="replace") as f:
    for line in f:
        if "evdi_cur:" in line:
            cur_calls += 1
            continue
        if "evdi_grabpix:" not in line:
            continue
        total += 1
        m_tid = re.search(r"-(\d+)\s+\[", line)
        tid = m_tid.group(1) if m_tid else "?"
        kv = dict(re.findall(r"(\w+)=([^\s]+)", line.split("evdi_grabpix:", 1)[1]))
        by_tid[tid] += 1
        ubufs[tid].add(kv.get("ubuf"))
        modes[(kv.get("w"), kv.get("h"), kv.get("stride"))] += 1
print(f"Total evdi_painter_grabpix_ioctl calls in {secs:.1f}s: {total} ({total/secs:.1f}/s)")
print(f"Total copy_cursor_pixels calls in {secs:.1f}s: {cur_calls} (0 means cursor_events_enabled=true)")
for tid, calls in sorted(by_tid.items()):
    print(f"  TID {tid}: {calls} calls ({calls/secs:.1f} fps), distinct ubufs={len(ubufs[tid])}")
print("Observed (width, height, stride):")
for k, v in modes.most_common(5):
    print(f"  {v:4d}x {k}")
PY
}

{
  echo "=== SYSTEM CONTEXT ==="
  echo "Date:       $(date -Iseconds)"
  echo "Kernel:     $(uname -r) (${ARCH}, PAGE_SIZE=$(getconf PAGE_SIZE))"
  echo "CPU:        $(lscpu | awk -F: '/^[[:space:]]*Model name:/{gsub(/^[ \t]+/,"",$2); if (!seen[$2]++) { out = (out ? out " / " : "") $2 }} END{print out}')"
  echo "Compositor: ${COMP_NAME:-unknown} (PID ${COMP_PID:-none})"
  echo "DLM PID:    ${DLM_PID}"
  echo "EVDI ver:   $(cat /sys/devices/evdi/version 2>/dev/null || echo unknown)"
  echo "EVDI params:"
  grep . /sys/module/evdi/parameters/* 2>/dev/null || true
  echo "DRM outputs:"
  for c in /sys/class/drm/card*-*; do
    [[ -f "${c}/status" ]] || continue
    st="$(cat "${c}/status" 2>/dev/null || true)"
    [[ "${st}" == "connected" ]] || continue
    card="${c##*/}"
    card="${card%%-*}"
    drv="$(basename "$(readlink -f "/sys/class/drm/${card}/device/driver" 2>/dev/null)" 2>/dev/null || echo unknown)"
    mode="$(head -n 1 "${c}/modes" 2>/dev/null || true)"
    echo "  $(basename "${c}"): driver=${drv} status=${st} top_mode=${mode}"
  done
  echo ""
} > "${OUT}"

if [[ "${MODE}" == "ab" ]]; then
  if [[ ! -w /sys/module/evdi/parameters/diff_tiles ]]; then
    echo "ERROR: Patched evdi parameters (/sys/module/evdi/parameters/diff_tiles) not present." >&2
    echo "Install and reload the patched evdi module first." >&2
    exit 1
  fi

  echo "=== LIVE A/B BENCHMARK (${SAMPLE_SECS}s per config) ===" >> "${OUT}"

  if [[ "${ARCH}" == "x86_64" && -w /sys/module/evdi/parameters/force_clflush ]]; then
    echo "[1/3] Benchmarking legacy-clflush + no-diff (diff_tiles=0, force_clflush=1)..." >&2
    echo 0 > /sys/module/evdi/parameters/diff_tiles
    echo 1 > /sys/module/evdi/parameters/force_clflush
    sleep 1
    sample_threads "${SAMPLE_SECS}" "diff_tiles=0 force_clflush=1 (legacy clflush, coalesced copy)" >> "${OUT}"
  fi

  echo "[2/3] Benchmarking Phase 1 only (diff_tiles=0, force_clflush=0)..." >&2
  echo 0 > /sys/module/evdi/parameters/diff_tiles
  [[ -w /sys/module/evdi/parameters/force_clflush ]] && echo 0 > /sys/module/evdi/parameters/force_clflush
  sleep 1
  sample_threads "${SAMPLE_SECS}" "diff_tiles=0 force_clflush=0 (Phase 1: no clflush + coalesced copy)" >> "${OUT}"

  echo "[3/3] Benchmarking Phase 1 + Phase 2 (diff_tiles=1, force_clflush=0)..." >&2
  echo 1 > /sys/module/evdi/parameters/diff_tiles
  [[ -w /sys/module/evdi/parameters/force_clflush ]] && echo 0 > /sys/module/evdi/parameters/force_clflush
  sleep 1
  sample_threads "${SAMPLE_SECS}" "diff_tiles=1 force_clflush=0 (Phase 1+2: + band-streaming tile diff)" >> "${OUT}"
else
  echo "[1/3] Sampling thread CPU for ${SAMPLE_SECS}s..." >&2
  echo "=== 1. LIVE THREAD CPU ===" >> "${OUT}"
  sample_threads "${SAMPLE_SECS}" "current config" >> "${OUT}"

  echo "[2/3] Sampling evdi grabpix kprobe for 3s..." >&2
  echo -e "\n=== 2. KPROBE SAMPLE (3s) ===" >> "${OUT}"
  sample_grabpix_kprobe 3 >> "${OUT}"

  echo "[3/3] Recording perf profile for ${SAMPLE_SECS}s..." >&2
  echo -e "\n=== 3. PERF PROFILE (${SAMPLE_SECS}s, PID ${DLM_PID}) ===" >> "${OUT}"
  if command -v perf >/dev/null 2>&1; then
    echo 0 > /proc/sys/kernel/kptr_restrict 2>/dev/null || true
    perf record -F 999 -p "${DLM_PID}" -g -o "${PERF_DATA}" -- sleep "${SAMPLE_SECS}" >> "${OUT}" 2>&1 || true
    perf report -i "${PERF_DATA}" --stdio --no-children --no-call-graph --percent-limit 0.5 2>&1 | head -n 120 >> "${OUT}" || true
  else
    echo "perf not installed — install perf (Fedora: sudo dnf install perf) or linux-tools to capture symbol hotspots." >> "${OUT}"
  fi
fi

chmod 644 "${OUT}"
echo "Done! Report written to ${OUT}" >&2
cat "${OUT}"
