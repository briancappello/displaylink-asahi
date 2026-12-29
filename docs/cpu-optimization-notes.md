# DisplayLink / EVDI CPU Optimization Notes & Cross-Platform Playbook

This document captures the empirical root-cause analysis, kernel optimizations, verification methodology, and cross-platform playbook for reducing `DisplayLinkManager` + `evdi` CPU usage across **x86_64** (Intel `xe`/NVIDIA, Arch/CachyOS/Fedora) and **aarch64** (**Apple Silicon M1/M2 running Fedora Asahi Linux with 16K pages**).

---

## 1. Architecture Recap (Where the CPU Goes)

DisplayLink on Linux has two parts:
1. **`evdi.ko` + `libevdi.so` (open source, GPLv2/LGPLv2)**: Virtual DRM/KMS driver that receives rendered frames from the compositor (`kwin_wayland`, `gnome-shell`, etc.) and hands pixels + `dirty_rects` to userspace via `DRM_IOCTL_EVDI_GRABPIX`.
2. **`DisplayLinkManager` (closed-source binary from Synaptics)**: Links only `libusb`, `libuuid`, `libstdc++`, `libc` (CPU-only DL3 encoder — no VA-API, NVENC, Vulkan, or Apple VideoToolbox offload). Per connected DisplayLink monitor it runs:
   - **`ThreadedDevice_`**: Calls `evdi_grab_pixels()` (`EVDI_GRABPIX` ioctl) in a loop, alternating between **two ping-pong userspace framebuffers (`ubuf[0]`, `ubuf[1]`)**.
   - **`SourceEngine_00`**: Compares `ubuf_new` against `ubuf_old` **only inside the `dirty_rects` returned by `evdi`**, and DL3-encodes any changed tiles over USB.

---

## 2. Empirical Baseline on x86_64 (Intel Meteor Lake + Dual 4K@30Hz + KWin Wayland)

**Host:** Intel Core Ultra 7 165H (`xe` iGPU + NVIDIA RTX 3000 Ada), Linux `7.4.0-3-cachyos` (Clang 23), KDE Plasma `kwin_wayland 6.8.4`, `evdi 1.15.1.r13.gbd30781`, `displaylink 6.3-2`, DL-6xxx USB 3.2 dual-4K adapter (`17e9:6000`) driving two `3840x2160@30` displays.

### Live CPU Split (Pre-Patch)
- `DisplayLinkManager`: **~73.5% of a core continuously** (`4h 50m` cumulative: **53.6% userspace / 46.4% kernel**).
  - `ThreadedDevice_` (×2): **37.5% live kernel CPU** (~50 vol_cs/s → **~7–8 ms of kernel CPU per 4K frame**, ~20× slower than a RAM copy!).
  - `SourceEngine_00` (×2): **32.0% live userspace CPU**.
- `kwin_wayland`: **~20.5% live** (`4h 57m` cumulative).

### Ftrace Kprobe Findings (`copy_primary_pixels`, 3s sample)
```text
Total copy_primary_pixels calls in 3s: 151 (50.3/s)
  TID 1650770: 79 calls (26.3 fps), distinct ubufs=2, distinct efbs=2
  TID 1650773: 72 calls (24.0 fps), distinct ubufs=2, distinct efbs=5
Flags (is_xe, has_import_attach, vmap_is_iomem, pitch, ustride, max_x):
   151x ('0', False, '0', '15360', '15360', '3840')
Top rects (nrects, x1, y1, x2, y2):
   151x ('1', '0', '0', '3840', '2160')
```

### `perf` + `objdump` Root-Cause Breakdown (91.5% of All Cycles)

| Share | Thread | Symbol | Root Cause |
|---:|---|---|---|
| **42.66%** | `ThreadedDevice_` | `_copy_to_user` | Copying 33.2 MB/frame × 50 fps (**1.67 GB/s**) out of **cold DRAM** because `drm_clflush_virt_range()` just evicted every byte from L2/L3 cache on the line before it. |
| **25.57%** | `SourceEngine_00` | `DisplayLinkManager` `0x249243–0x249267` | Tight 16-byte SSE2 diff loop (`movdqa` + `psubd`) comparing `ubuf[0]` vs `ubuf[1]` across **all 3840×2160 pixels (3.34 GB/s read)** because KWin sends full-screen `(0,0)-(3840,2160)` damage on 100% of frames. |
| **16.44%** | `ThreadedDevice_` | `drm_clflush_virt_range` | Flushing **local CPU-written shmem dumb buffers (`has_import_attach=False`)** 2,160×/frame (~31M cache-line flushes/s + 260k `mfence`s/s). Completely useless — no DMA device writes to local shmem buffers. |
| **6.78%** | `ThreadedDevice_` | `find_vmap_area` + `_raw_spin_lock` | Calling `copy_to_user()` **once per scanline (2,160×/frame = 108k/s)** on a `vmap()` address triggers hardened usercopy (`__check_object_size`) to acquire the **global `vmap_area_lock` spinlock** and walk the global vmap rbtree 108,000 times/sec. |

*(All hot samples landed on Intel E-cores `cpu_atom`, magnifying latency further.)*

---

## 3. Fixes Implemented in `evdi-cpu-optimizations.patch`

All changes are in [evdi-cpu-optimizations.patch](../evdi-cpu-optimizations.patch) (zero extra kernel dependencies, 100% portable C, verified with zero warnings on Linux 6.18 LTS / 7.3 GCC 16 and Linux 7.4 Clang 23, and zero-fuzz against upstream `evdi v1.15.1`):

### Fix 1: Skip `drm_clflush_virt_range()` on local dumb buffers & WC/iomem mappings (x86)
- Only invoke `drm_clflush_virt_range()` on `CONFIG_X86` when `efb->obj->base.import_attach != NULL && !efb->obj->vmap_is_iomem` (or when runtime module param `force_clflush=1` is set).
- Eliminates **16.44%** directly and keeps CPU-written shmem dumb buffers hot in L2/L3 cache for `copy_to_user()`.

### Fix 2: Coalesce contiguous full-width scanlines into a single `copy_to_user()` (x86_64 + aarch64)
- Whenever `byte_span == fb->pitches[0] && fb->pitches[0] == buf_byte_stride` (confirmed true on 151/151 4K frames), issue **one `copy_to_user()` per contiguous band** instead of 2,160 per-scanline calls.
- Eliminates **6.78%** (`find_vmap_area` + global `vmap_area_lock` contention) and cuts x86 SMAP (`stac`/`clac`) / ARM64 PAN (`msr pan`) transitions by up to 2,160×.

### Fix 3: Fix `copy_primary_pixels_on_xe()` (x86 Intel `xe` PRIME import path)
- Respect `dirty_rects` instead of copying the entire `max_x × max_y` screen on every frame.
- Replace per-frame `vmalloc(max_x * 4)` + `vfree()` (which triggers cross-CPU TLB shootdown IPIs on every frame) with a persistent reusable 256 KiB staging buffer on `struct evdi_painter` (`kvmalloc`, freed on cleanup).
- Batch contiguous full-width scanlines into staging chunks and remove dead loop statements (plus dead `return false;` in `evdi_fb.c`).

### Fix 4: Cross-Platform Band-Streaming Tile Diffing (`diff_tiles=1`, x86_64 + aarch64)
Crucial insight from disassembling `DisplayLinkManager` (`0x24924b` and `0x254d29`):
1. `DisplayLinkManager` explicitly handles `cmd->num_rects == 0` cleanly (`test %eax, %eax; jle 254ea0` → skips `SourceEngine_00` entirely).
2. `DisplayLinkManager` compares `ubuf_new` against `ubuf_old` (its 2 ping-pong buffers) inside `cmd->rects`. Therefore, **if `evdi` skips unchanged regions, it MUST keep each `ubuf` synchronized with the latest frame's pixels** so a subsequent revert (e.g. a blinking cursor turning back off: `A → B → A`) always sees `ubuf_new != ubuf_old`.

**Design (`EVDI_TILE_W = 256`, `EVDI_TILE_H = 32`, ~42 KiB total state per 4K display):**
- Track `sent_hashes[tiles_x * tiles_y]` (last frame reported to `DisplayLinkManager`) and per-`ubuf` hashes `slots[0..3].hashes[]`.
- Process in **32-row horizontal bands** (~480 KiB at 4K — fits inside L2 cache on Intel P/E cores *and* Apple M1/M2 Firestorm/Icestorm clusters!):
  1. Hash checked tiles in the band with a portable 4-lane 64-bit integer hash (no FPU context, no assembly, ~14–17 GB/s P-core / ~8.8 GB/s E-core — DRAM-bandwidth bound).
  2. Immediately `copy_to_user()` contiguous runs of tiles where `slot->hashes[i] != h` **while the 480 KiB band is still hot in L2 cache** (zero second DRAM read even during full-screen 4K video!).
  3. Mark `dirty_masks` where `sent_hashes[i] != h`, merge horizontally and vertically into minimal rectangles (`<= MAX_DIRTS = 16`), and return `cmd->num_rects` (including `0` when completely static!).
- **Induction invariant:** After every frame `k`, `ubuf_cur == Frame k` at every tile, while `ubuf_prev == Frame k-1`. Thus `SourceEngine_00`'s `ubuf_cur != ubuf_prev` diff is guaranteed 100% exact for any sequence of changes (verified via standalone C unit tests across `3840×2160`, `3024×1964`, `2560×1440`, `1920×1080`, `1366×768`).
- Invalidation via atomic `tile_cache_gen` on disconnect, mode change, and `force_full_modeset` (no lock-order inversions).
- Runtime sysfs toggles (no module reload required for A/B testing):
  - `/sys/module/evdi/parameters/diff_tiles` (`Y`/`N`, default `Y`)
  - `/sys/module/evdi/parameters/force_clflush` (`Y`/`N`, default `N`)
  - `/sys/module/evdi/parameters/asahi_cached_vmap` (`Y`/`N`, default `Y`, `CONFIG_ARM64`)

### Fix 5: Cached `PAGE_KERNEL` `vmap` for Coherent Apple Silicon `asahi`/`aurora` PRIME DMA-BUFs (`asahi_cached_vmap=1`, aarch64)
- On Fedora Asahi / Aurora Linux, KWin exports AGX GPU scanout buffers (`owner=asahi` on M1/M2 Asahi, or `owner=aurora`/`drm_aurora` on M3+ Aurora) into `evdi` via PRIME DMA-BUF. Upstream `evdi_gem_vmap()` routed them through `dma_buf_vmap_unlocked()` → `drm_gem_shmem` with `map_wc=1` (`pgprot_writecombine` = `MT_NORMAL_NC` non-cacheable on ARM64), slowing CPU reads to **~1.0–1.2 GB/s (~26–33 ms/frame)** vs **14.75–47.55 GB/s (0.7–2.25 ms/frame)** on cached Apple Silicon RAM.
- Because Apple Silicon AGX GPUs share the hardware-coherent fabric/SLC (`dma-coherent`, read-only on `evdi`'s side), treating `"asahi"`, `"aurora"`, and `"drm_aurora"` like `"amdgpu"` in `evdi_drm_gem_object_use_import_attach()` maps the existing `obj->pages` via `vmap(obj->pages, page_count, 0, PAGE_KERNEL)`.
- Added `bool vmap_from_import_attach` on `struct evdi_gem_object` so `evdi_gem_vunmap()` always matches how `evdi_gem_vmap()` mapped the BO even if `asahi_cached_vmap` is toggled at runtime.

### Fix 6: Cursor-Safe Tile Diffing When `cursor_events_enabled=false` (x86_64 + aarch64)
- Empirical kprobe profiling (`scripts/diag-evdi-copy.sh`) on dual-4K DL-6xxx revealed that `DisplayLinkManager` leaves `cursor_events_enabled=false` on `card0` (Monitor 1) while enabling it on `card3` (Monitor 2), causing Monitor 1 to bypass `copy_primary_pixels_diff_tiles()` completely (`29.7 ms/frame` vs `2.65 ms/frame`).
- Removed the `cursor_events_enabled` gate on `evdi_diff_tiles` and added atomic cursor overlay tracking (`evdi_blend_cursor_and_rect()` under `evdi_cursor_lock()`): when `!cursor_events_enabled`, any active software cursor is blended atomically right after the band-streaming primary copy, only the 1–4 tiles previously touched by a cursor on that `ubuf` slot are forced to re-copy clean primary pixels on reuse, and both old and new cursor rects are included in `dirty_masks` before `evdi_emit_dirty_rects()`.

### Fix 7: Emit Unique `OF_FULLNAME=/evdi.<id>` for Multi-Monitor `libdrm` / KWin 6 Discovery (x86_64 + aarch64)
- `evdi` registers synthetic platform devices (`evdi.0`, `evdi.1`, `evdi.2`, `evdi.3`) with no Device Tree `OF_FULLNAME` property in their `uevent`.
- `libdrm`'s `drmParsePlatformBusInfo()` falls back to `DRIVER` (`"evdi"`) when `OF_FULLNAME` is absent, causing `drmGetDevices2()` to deduplicate all `evdi.*` cards into a single entry and **drop `card3`, `card4`, and `card5` completely**.
- As a result, KWin 6's `GpuManager::updateCompatibilityMap()` failed with `Couldn't find any render device for /dev/dri/card3`, forcing secondary DisplayLink outputs off the zero-copy linear PRIME path onto `glReadPixels()` → Mesa software `ail_detile` (**83.98% of all `kwin_wayland` CPU** on M3 Max!).
- Setting a lightweight `device_type.uevent` callback on each `evdi` platform device in `evdi_platform_dev.c` to emit `OF_FULLNAME=/%s` (`dev_name(dev)`) makes `drmGetDevices2()` report every `evdi` card distinctly, enabling zero-copy linear PRIME on **all** DisplayLink monitors and cutting `kwin_wayland` CPU by **10.3×** while more than doubling dual-4K FPS.

---

## 4. Live A/B Results

### 4.1 x86_64 (Intel Meteor Lake — Measured on Linux `7.4.0-6-cachyos`)

Verified live after reboot (`srcversion=5AB19F4ED1FC22AA88E41F6`, `diff_tiles=Y`, `force_clflush=N`) with `sudo ./scripts/profile-evdi.sh --ab` and `sudo ./scripts/profile-evdi.sh`:

### Kernel Path (`ThreadedDevice_` in `evdi.ko`)

| Configuration | `ThreadedDevice_` `sys%` | `vol_cs/s` | Kernel CPU per `vol_cs` | Speedup vs. Stock |
|---|---:|---:|---:|---:|
| **Stock `evdi 1.15.1`** (per-scanline `clflush` + 2,160× `copy_to_user`) | 18.0% / 20.0% (×2) | 48.7 / 52.0 | **3.70–3.85 ms** (~7.4 ms/frame) | 1.0× (baseline) |
| **Patched (`diff_tiles=0, force_clflush=1`)** (coalesced copy, legacy `clflush`) | 3.0% | 11.6 | **2.59 ms** (~5.2 ms/frame) | **1.4×** |
| **Patched (`diff_tiles=0, force_clflush=0`)** (Phase 1: no `clflush` + coalesced copy) | 2.2% | 10.2 | **2.16 ms** (~4.3 ms/frame) | **1.7×** |
| **Patched (`diff_tiles=1, force_clflush=0`)** (Phase 1+2: + band-streaming tile diff) | 1.4% | 12.0 | **1.17 ms** (~2.3 ms/frame) | **3.2×** |

- Under heavy dual-4K active load (~58 fps total), `ThreadedDevice_` kernel CPU dropped from **37.5% → 15.4%** (`total sys` from **39.5% → 19.3%**).
- Under light desktop/idle load (~1.7 fps), `DisplayLinkManager` dropped to **1.4% total CPU** (`1.2% user`, `0.2% sys`).

### Post-Patch `perf` Verification (`diff_tiles=1, force_clflush=0`)
- **`_copy_to_user`**: **42.66% → < 0.5%** (disappeared from top hotspots completely!).
- **`drm_clflush_virt_range`**: **16.44% → 0.00%** (eliminated).
- **`find_vmap_area` + `_raw_spin_lock`**: **6.78% → 0.00%** (eliminated).
- Remaining kernel samples (~21% of the tiny 71-sample post-patch capture) are purely our 4-lane `rorx` band-hashing loop in `evdi` (`0x7470–0x74ab`), bound by DRAM read bandwidth.

### Key Empirical Learning About `DisplayLinkManager` `SourceEngine_00`
In the live A/B test at ~5.5 fps (`10–12 vol_cs/s`), `SourceEngine_00` remained steady at **2.8% → 2.8% → 3.0%** across all three configs (still spending its samples in `0x24924b`/`0x249251`). This proves empirically that when a frame has `>= 1` dirty rect, closed-source `DisplayLinkManager` still runs its full-screen SSE2 `ubuf_new` vs `ubuf_old` diff pass regardless of how narrow `cmd->rects` is. Even so, `diff_tiles=1` cuts `ThreadedDevice_` kernel CPU **in half again** over Phase 1 (`2.16 ms → 1.17 ms` per `vol_cs`) by eliminating unchanged `copy_to_user()` traffic, and allows `DisplayLinkManager` to skip frames entirely whenever `num_rects == 0`.

### 4.2 aarch64 (Apple Silicon M2 — Measured on Fedora Asahi Linux `7.3.10-901.fairydust.fc45.aarch64+16k`)

**Host:** Apple M2 MacBook Air (`Blizzard-M2` 4E + `Avalanche-M2` 4P, `PAGE_SIZE=16384`), Linux `7.3.10-901.fairydust.fc45.aarch64+16k`, KDE Plasma `kwin_wayland`, `displaylink 6.4.0-22` / `evdi 1.15.1`, DL-6xxx USB 3.2 dual-4K adapter (`17e9:6000`) driving two `3840x2160@30` displays (`card0-DVI-I-1` + `card3-DVI-I-2`).

#### ARM64 Binary & Architecture Findings
- Disassembly of `/usr/libexec/displaylink/DisplayLinkManager` (`6.4.0-22` `aarch64-linux-gnu`) confirmed:
  - `evdi_grab_pixels` call site (`0x15aeac–0x15aeb8`) immediately checks `cmp w0, #0x0; b.le 15afe8`, cleanly handling `cmd->num_rects == 0`.
  - `SourceEngine_00` hotspot (`0x155e90–0x155eec`) is the exact ARM64 NEON twin of x86_64's `movdqa`+`psubd` diff loop (`ldr q0` / `ldr q2` / `sub v0.4s, v0.4s, v2.4s` / `orr v1.16b`).
- Microbenchmark of `evdi_hash_row_chunk` on cached 4K RAM: **2.25 ms/frame (`14.75 GB/s`)** on Blizzard E-core (`cpu0`) and **1.67 ms/frame (`19.84 GB/s`)** on Avalanche P-core (`cpu4`).
- `scripts/diag-evdi-copy.sh` exposed two Asahi/dual-4K-specific issues (fixed in Fixes 5 & 6 above):
  1. `card0` imported `owner=asahi` PRIME DMA-BUFs mapped `MT_NORMAL_NC` (`26.88 ms` avg vs `2.60 ms` on `card3`'s local `PAGE_KERNEL` dumb buffer).
  2. `DisplayLinkManager` left `cursor_events_enabled=false` (`cur_ev=0`) on `card0`, bypassing `diff_tiles` until Fix 6 (`29.68 ms` → `2.97 ms` avg).

#### Live Kernel Path Comparison (Dual 4K@30Hz Active)

| Configuration | `ThreadedDevice_` `sys%` | `vol_cs/s` | Effective FPS | Kernel CPU per `vol_cs` | `copy_primary_pixels` Latency (`diag`) | Speedup vs. Stock |
|---|---:|---:|---:|---:|---:|---:|
| **Stock `evdi 1.15.1-3`** (single 4K active) | 39.4% | 38.6 | ~19 fps (1 display) | **10.21 ms** (~20.4 ms/frame) | — | 1.0× |
| **Patched `1.15.1-6` (`diff_tiles=0`)** (dual 4K) | **46.6% + 46.4%** (`93.6%` total sys) | 34.2 + 33.8 | ~34 fps (~17 fps/display) | **13.63–13.73 ms** (~27.4 ms/frame) | ~29.7 ms (`cur_ev=0` fallback) | — |
| **Patched `1.15.1-6` (`diff_tiles=1, asahi_cached_vmap=1`)** (dual 4K) | **7.0% + 6.6%** (`14.8%` total sys) | 60.2 + 59.6 | **59.0 fps (29.3 + 29.7 fps — full 30Hz on both!)** | **1.11–1.16 ms** (~2.3 ms/frame) | **2.97 ms** (`card0`, `asahi`) / **2.65 ms** (`card3`, `local`) | **~9.0×–11.8×** |

#### Pre-Patch vs. Post-Patch `perf` Verification (Blizzard E-core / Avalanche P-core)
- **`__arch_copy_to_user`**: **59.25% (Blizzard) / 40.86% (Avalanche) → `< 0.5%`** (disappeared from both PMU clusters).
- **`find_vmap_area`**: **1.56% / 1.68% → `0.00%`** (eliminated).
- **`evdi_hash_row_chunk`**: **11.08% (Blizzard) / 8.01% (Avalanche)** across **both 4K displays at full 59.0 fps** (~1.96 GB/s hashed).
- Remaining **84.6%** of Blizzard cycles are purely closed-source `DisplayLinkManager` `SourceEngine_00` (`0x155e90` NEON diff loop), which rose from `25%×2 → 44%×2` solely because `evdi` stopped throttling dual-4K frame rate at 17 fps and unlocked full 30 fps on both displays. Total `evdi.ko` kernel CPU fell **6.3×** (`93.6% → 14.8%`) while delivering **1.74×** higher frame rate.

### 4.3 aarch64 (Apple Silicon M3 Max — Measured on Fedora Asahi / Aurora Linux `7.4.0-aurora-t6034+`)

**Host:** Apple MacBook Pro 14" M3 Max (`t6034-j514m`, 4E @ 2.57 GHz + 10P @ 4.06 GHz, 30-core G15C GPU via `aurora`, `PAGE_SIZE=16384`), Linux `7.4.0-aurora-t6034+` (Clang 23 + `evdi-linux-7.4-compat.patch`), KDE Plasma `kwin_wayland 6.8.4`, Mesa `27.0.0-21.fc45.aurora`, `displaylink 6.4.0-22` / `evdi 1.15.1`, driving two `3840x2160` DisplayLink displays (`card2-DVI-I-1` + `card3-DVI-I-2`).

#### M3 Max 4K Hash Microbenchmark (`evdi_hash_row_chunk` vs. ARMv8 CRC32C)
- **E-core (`cpu1`, 2.57 GHz):** `current_4lane_rol` = **1.91 ms/frame (`17.37 GB/s`)** vs `crc32c_4lane` `2.11 ms` / `xor_bw_ceiling` `1.97 ms` (100% memory-bandwidth saturated).
- **P-core (`cpu0`, 4.06 GHz):** `current_4lane_rol` = **0.70 ms/frame (`47.55 GB/s`)** vs `crc32c_4lane` `0.70 ms` / `xor_bw_ceiling` `0.68 ms` (97% of raw read ceiling; 2.4× M2 Avalanche bandwidth).

#### Progressive Optimization Results (Dual 4K Active Motion, E-core Scheduled)

| Stage | Monitor 1 (`card2`) | Monitor 2 (`card3`) | `kwin_wayland` CPU | `DisplayLinkManager` `sys%` | Combined FPS | Key `perf` Finding |
|---|---|---|---:|---:|---:|---|
| **1. Before `"aurora"` match** | `owner=aurora`, `vmap_imp=1` (**31.65 ms**) | `owner=local`, `vmap_imp=0` (2.36 ms med) | 63.4% | 44.8% | 22.0 fps | `copy_primary_pixels` = **47.61%** (uncached `MT_NORMAL_NC`) |
| **2. + `"aurora"` cached vmap (Fix 5)** | `owner=aurora`, `vmap_imp=0` (**7.45 ms**) | `owner=local`, `vmap_imp=0` (7.91 ms) | **78.4%** (`73.8%` user) | 27.6% | 26.7 fps | `kwin_wayland` = **83.98% `ail_detile`** (because `drmGetDevices2()` dropped `card3`) |
| **3. + `OF_FULLNAME=/evdi.N` (Fix 7)** | `owner=aurora`, `vmap_imp=0` (**6.27 ms** avg / 5.26 ms med) | **`owner=aurora`, `vmap_imp=0`** (8.84 ms) | **7.6%** (`4.2%` user) — **10.3× lower!** | 38.2% (at 2.1× fps) | **56.3–62.0 fps** (**2.1–2.3× higher!**) | `copy_primary_pixels` = **9.73%**, `ail_detile` **eliminated**, `SourceEngine_00` = **52.37%** |

---

## 5. Repeatability Playbook for Apple Silicon M1/M2 (Fedora Asahi Linux, `aarch64`, 16K Pages)

An agent running on an M1/M2 Asahi Linux machine should follow this exact sequence to profile, verify, and catch any ARM64/Asahi-specific hotspots:

### Step 1: Capture Baseline Before Installing the Patch
```bash
sudo ./scripts/profile-evdi.sh --out evdi-profile-asahi-before.txt
```
Inspect the output carefully for **Asahi-specific differences** from x86_64:
1. **Is KWin/GNOME using `apple-drm`/`asahi` PRIME DMA-BUF import OR local `evdi` dumb buffers?**
   - Check `perf report` for `dma_buf_begin_cpu_access` / `drm_gem_shmem_vmap` vs `copy_primary_pixels`.
   - Note: On `aarch64`, `drm_arch_can_wc_memory()` returns `false` and `drm_clflush_virt_range()` is compiled out (`#ifdef CONFIG_X86`). So `clflush` is *not* an issue on Asahi, **but** `find_vmap_area` + ARM64 PAN (`msr pan`) per scanline + `SourceEngine_00` full-screen diffing **are**!
2. **Check `evdi_painter_grabpix_ioctl` FPS and `distinct ubufs`:**
   - Verify `DisplayLinkManager` on `aarch64` also uses 2 ping-pong `ubuf`s and check what FPS the compositor pushes when idle vs active.
3. **Check `SourceEngine_00`'s hotspot on ARM64:**
   - Look at the top `DisplayLinkManager` symbol/offset in `perf report` and disassemble it (`objdump -d --start-address=... /usr/libexec/displaylink/DisplayLinkManager`) to confirm whether ARM64 `DisplayLinkManager` uses the same NEON `ubuf_new` vs `ubuf_old` diff loop and also handles `num_rects == 0` cleanly at its `evdi_grab_pixels` call site!
4. **Check 16K page size (`PAGE_SIZE=16384`) & `vmap` behavior:**
   - Our patch uses byte sizes everywhere (`TILE_W=256`, `TILE_H=32`, `kvmalloc`/`kvfree`) with zero `4096` assumptions. Verify `dkms status` builds cleanly against `kernel-16k-devel`.
5. **Check P-core (Firestorm) vs E-core (Icestorm) placement:**
   - Look at `perf report` PMU event name (Apple PMU events vs x86 hybrid `cpu_atom`/`cpu_core`).

### Step 2: Build & Install the Patched Driver (`make install` on any distro)
```bash
make install
```
*(On Fedora/Asahi RPM hosts, `make install` builds and upgrades the RPM via `dnf`; on Arch/CachyOS/Debian/Ubuntu DKMS hosts, `make install` idempotently patches, rebuilds, and reloads the installed DKMS `evdi` module.)*
Confirm the new module parameters exist (after reboot/re-login if KWin held `/dev/dri/card*` open):
```bash
grep . /sys/module/evdi/parameters/*
```
*(Should show `diff_tiles:Y`, `force_clflush:N`, and `asahi_cached_vmap:Y` on ARM64.)*

### Step 3: Run Live A/B Benchmark on Asahi
```bash
sudo ./scripts/profile-evdi.sh --ab --out evdi-profile-asahi-ab.txt
sudo ./scripts/profile-evdi.sh --out evdi-profile-asahi-after.txt
```
Test visually on external monitors:
- Static desktop (check `DisplayLinkManager` CPU drops near floor)
- Typing in terminal & blinking cursor (verify no stale cursor ghosts!)
- Moving windows, scrolling long pages, and playing fullscreen video
- Suspend/resume cycle (`systemctl suspend` → wake) to confirm `tile_cache_gen` invalidates cleanly on reconnect/DPMS.

### Step 4: Append Asahi Results & Any ARM64-Specific Fixes
- Record the M1/M2 before/after and `--ab` numbers in Section 4 above.
- If `perf` on Asahi reveals an ARM64-specific bottleneck (e.g., `apple-drm` PRIME `dma_buf_begin_cpu_access` cache invalidation cost, or a different `kwin_wayland` damage pattern, or ARMv8.1 `crc32cx` outperforming our portable 4-lane hash on Icestorm/Firestorm), measure with a quick C microbenchmark before changing the hash loop!

---

## 6. Upstream & Compositor Follow-Up Opportunities

Even with `evdi` optimized, `kwin_wayland` itself still spent **~20.5% CPU** on the x86_64 test machine pushing ~25 full 4K frames/sec into `evdi` dumb buffers without setting `FB_DAMAGE_CLIPS`:
- **KWin Wayland (`FB_DAMAGE_CLIPS` on secondary DRM outputs):** Teaching KWin's multi-GPU CPU-copy backend to populate `FB_DAMAGE_CLIPS` (and copy only damaged regions from the GPU render buffer to the `evdi` dumb buffer) would slash `kwin_wayland`'s own CPU usage *and* avoid full-screen copies altogether.
- **Upstream `DisplayLink/evdi` PR:** Fixes 1, 2, and 3 are small, self-contained, and cleanly upstreamable to `DisplayLink/evdi` independently of Fix 4.
