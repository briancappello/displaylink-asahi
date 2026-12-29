#!/usr/bin/env bash
#
# scripts/diag-evdi-copy.sh — inspect EVDI copy_primary_pixels() buffer origin,
# memory attributes, pitch/stride, cursor_events_enabled, diff_tiles entry,
# direct copy count, emitted rect counts, CPU cluster placement, and latency.
#
# Usage:
#   sudo ./scripts/diag-evdi-copy.sh [seconds]   # default: 3s
#

set -euo pipefail

SECS="${1:-3}"

if [[ $EUID -ne 0 ]]; then
  echo "This script must be run as root (sudo)." >&2
  exit 1
fi

ARCH="$(uname -m)"
if [[ "${ARCH}" != "aarch64" ]]; then
  echo "NOTE: Struct offsets in this script are calibrated for aarch64 evdi 1.15.1-5." >&2
fi

T="/sys/kernel/tracing"
if [[ ! -w "${T}/kprobe_events" ]]; then
  echo "ERROR: ${T}/kprobe_events is not writable." >&2
  exit 1
fi

cleanup() {
  for ev in evdi_cpp_in evdi_cpp_out evdi_diff_in evdi_direct_in evdi_emit_out; do
    if [[ -w "${T}/events/kprobes/${ev}/enable" ]]; then
      echo 0 > "${T}/events/kprobes/${ev}/enable" || true
    fi
    if grep -q "${ev}" "${T}/kprobe_events" 2>/dev/null; then
      echo "-:${ev}" >> "${T}/kprobe_events" || true
    fi
  done
}
trap cleanup EXIT

cleanup

# Offsets verified from aarch64 evdi.ko (1.15.1-5):
#   copy_primary_pixels(painter=%x0, efb=%x1, buf=%x2, stride=%x3, nr=%x4, rects=%x5, max_x=%x6, max_y=%x7, [sp+0]=cur_ev)
#   efb->base.pitches[0]: +88(%x1)
#   efb->obj: +192(%x1)
#   obj->base.import_attach: +240(obj)
#   obj->vmap_is_iomem: +416(obj)
#   obj->vmap_from_import_attach: +417(obj)
#   attach->dmabuf->owner->name: +24(+88(+0(attach)))
echo 'p:evdi_cpp_in evdi:copy_primary_pixels efb=%x1:x64 pitch=+88(%x1):u32 stride=%x3:s32 cur_ev=+0(%sp):u8 imp=+240(+192(%x1)):x64 owner=+24(+88(+0(+240(+192(%x1))))):string iomem=+416(+192(%x1)):u8 vmap_imp=+417(+192(%x1)):u8 nr=%x4:s32 x1=+0(%x5):u16 y1=+2(%x5):u16 x2=+4(%x5):u16 y2=+6(%x5):u16' >> "${T}/kprobe_events"
echo 'r:evdi_cpp_out evdi:copy_primary_pixels ret=$retval:s32' >> "${T}/kprobe_events"
echo 'p:evdi_diff_in evdi:copy_primary_pixels_diff_tiles' >> "${T}/kprobe_events" 2>/dev/null || true

DIRECT_SYM="$(awk '$3 ~ /^copy_rect_direct/ && $4 == "[evdi]" {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
if [[ -n "${DIRECT_SYM}" ]]; then
  echo "p:evdi_direct_in evdi:${DIRECT_SYM}" >> "${T}/kprobe_events" 2>/dev/null || true
fi

EMIT_SYM="$(awk '$3 ~ /^evdi_emit_dirty_rects/ && $4 == "[evdi]" {print $3; exit}' /proc/kallsyms 2>/dev/null || true)"
if [[ -n "${EMIT_SYM}" ]]; then
  echo "r:evdi_emit_out evdi:${EMIT_SYM} out=\$retval:s32" >> "${T}/kprobe_events" 2>/dev/null || true
fi

: > "${T}/trace"
for ev in evdi_cpp_in evdi_cpp_out evdi_diff_in evdi_direct_in evdi_emit_out; do
  [[ -w "${T}/events/kprobes/${ev}/enable" ]] && echo 1 > "${T}/events/kprobes/${ev}/enable"
done

echo "Sampling copy_primary_pixels for ${SECS}s..." >&2
sleep "${SECS}"

for ev in evdi_cpp_in evdi_cpp_out evdi_diff_in evdi_direct_in evdi_emit_out; do
  [[ -w "${T}/events/kprobes/${ev}/enable" ]] && echo 0 > "${T}/events/kprobes/${ev}/enable"
done

python3 - "${T}/trace" "${SECS}" <<'PY'
import collections, re, statistics, sys

trace_path = sys.argv[1]
secs = float(sys.argv[2])

combo = collections.Counter()
tid_in_ts = {}
tid_lat_ms = collections.defaultdict(list)
tid_out_rects = collections.defaultdict(collections.Counter)
tid_diff_calls = collections.Counter()
tid_direct_calls = collections.Counter()
tid_efbs = collections.defaultdict(set)
tid_cores = collections.defaultdict(collections.Counter)

line_re = re.compile(r"-(\d+)\s+\[(\d+)\]\s+\S+\s+([0-9.]+):\s+(\w+):\s+(.*)")

# Classify P-core vs E-core dynamically via cpufreq max_freq (works on M1/M2/M3/M4,
# e.g. M3 Max where CPU 0 and 5..13 are P-cores and 1..4 are E-cores).
import glob
cpu_max_freq = {}
for p in glob.glob("/sys/devices/system/cpu/cpu[0-9]*/cpufreq/cpuinfo_max_freq"):
    try:
        m_cpu = re.search(r"/cpu(\d+)/", p)
        if m_cpu:
            cpu_max_freq[int(m_cpu.group(1))] = int(open(p).read().strip())
    except Exception:
        pass
max_f = max(cpu_max_freq.values()) if cpu_max_freq else 0
min_f = min(cpu_max_freq.values()) if cpu_max_freq else 0

def core_kind(cpu):
    if cpu in cpu_max_freq and max_f > min_f:
        return "P" if cpu_max_freq[cpu] == max_f else "E"
    return "P" if cpu >= 4 else "E"

with open(trace_path, "r", errors="replace") as f:
    for line in f:
        m = line_re.search(line)
        if not m:
            continue
        tid, cpu, ts_s, ev, rest = m.group(1), int(m.group(2)), float(m.group(3)), m.group(4), m.group(5)
        kv = dict(re.findall(r'(\w+)=("[^"]*"|\S+)', rest))
        if ev == "evdi_cpp_in":
            tid_in_ts[tid] = ts_s
            tid_efbs[tid].add(kv.get("efb", "?"))
            core = core_kind(cpu)
            tid_cores[tid][f"{core}(cpu{cpu})"] += 1
            imp = kv.get("imp", "0x0")
            imported = imp != "0x0"
            owner = kv.get("owner", "").strip('"') if imported else "local"
            key = (
                tid,
                core,
                imported,
                owner,
                kv.get("vmap_imp", "?"),
                kv.get("cur_ev", "?"),
                kv.get("pitch", "?"),
                kv.get("stride", "?"),
                kv.get("nr", "?"),
                f"({kv.get('x1','?')},{kv.get('y1','?')})-({kv.get('x2','?')},{kv.get('y2','?')})",
            )
            combo[key] += 1
        elif ev == "evdi_cpp_out":
            t0 = tid_in_ts.pop(tid, None)
            if t0 is not None:
                tid_lat_ms[tid].append((ts_s - t0) * 1000.0)
        elif ev == "evdi_diff_in":
            tid_diff_calls[tid] += 1
        elif ev == "evdi_direct_in":
            tid_direct_calls[tid] += 1
        elif ev == "evdi_emit_out":
            tid_out_rects[tid][kv.get("out", "?")] += 1

print(f"=== copy_primary_pixels breakdown ({secs:.1f}s) ===")
for k, v in combo.most_common(20):
    tid, core, imported, owner, vmap_imp, cur_ev, pitch, stride, nr, rect = k
    print(f"  {v:4d}x tid={tid} core={core} imp={str(imported):<5} owner={owner:<6} vmap_imp={vmap_imp} cur_ev={cur_ev} pitch={pitch} stride={stride} in_nr={nr} rect={rect}")

print("\n=== Per-TID latency, path, emitted rects, CPU placement ===")
for tid in sorted(set(tid_lat_ms) | set(tid_cores)):
    lats = tid_lat_ms[tid]
    if lats:
        med = statistics.median(lats)
        avg = statistics.mean(lats)
        p95 = sorted(lats)[int(0.95 * (len(lats) - 1))]
        lat_str = f"calls={len(lats)} ({len(lats)/secs:.1f} fps) avg={avg:.2f}ms med={med:.2f}ms p95={p95:.2f}ms"
    else:
        lat_str = "calls=0"
    out_str = ", ".join(f"{r}rects:{n}x" for r, n in tid_out_rects[tid].most_common(5)) or "n/a"
    core_str = ", ".join(f"{c}:{n}" for c, n in tid_cores[tid].most_common(4))
    print(f"  TID {tid}: {lat_str} | diff_tiles={tid_diff_calls[tid]} direct_copies={tid_direct_calls[tid]} distinct_efbs={len(tid_efbs[tid])}")
    print(f"    emitted: {out_str}")
    print(f"    cores:   {core_str}")
PY
