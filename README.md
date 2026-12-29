# DisplayLink RPM (Fedora Asahi Patchset)

Fork of [displaylink-rpm/displaylink-rpm](https://github.com/displaylink-rpm/displaylink-rpm) carrying Apple Silicon / Fedora Asahi sleep-wake recovery fixes:

- **`displaylink-driver.service`**: `DefaultDependencies=no` (prevents systemd from tearing down the service during suspend/resume) and `KillSignal=SIGKILL` (`DisplayLinkManager` ignores `SIGTERM`/`SIGABRT`).
- **`displaylink-sleep-extractor.sh`**: replaces upstream's fragile `PmMessagesPort` named-pipe IPC with a direct `systemctl stop`/`start` + `udevadm trigger` hook guarded by `/run/displaylink-suspending`.
- **`displaylink-udev-extractor.sh`**: guards `stop_service()` against `/run/displaylink-suspending` so transient xHCI disconnects on wake do not kill the daemon (deferring to upstream's `displaylink-udev-script.patch` for `udev.sh` syntax/exit fixes).
- **`displaylink-reset.sh`**: manual recovery script (`sudo ./displaylink-reset.sh`) if displays fail to come back after wake.
- **`evdi-cpu-optimizations.patch`**: cross-platform (`x86_64` + `aarch64`) `evdi` kernel module optimizations (skip unnecessary x86 `clflush` on local dumb buffers, coalesce contiguous scanline `copy_to_user()` calls to eliminate `find_vmap_area` lock contention, fix `copy_primary_pixels_on_xe()`, cached `PAGE_KERNEL` vmap for coherent Apple Silicon `asahi` PRIME buffers via `asahi_cached_vmap=1`, and cursor-safe band-streaming tile diffing via runtime-toggleable `diff_tiles=1`). See [docs/cpu-optimization-notes.md](docs/cpu-optimization-notes.md), [scripts/profile-evdi.sh](scripts/profile-evdi.sh), and [scripts/diag-evdi-copy.sh](scripts/diag-evdi-copy.sh).
- **`Makefile`**: adds `make install` and fixes the `.github_evdi` RPM filename pattern.

For general upstream documentation (Secure Boot/MOK enrollment, hardware quirks, etc.), see [displaylink-rpm/displaylink-rpm](https://github.com/displaylink-rpm/displaylink-rpm).

## Build and Install

`make install` is the single install/upgrade entrypoint on every machine:

```shell
make install
```

- **Fedora / Asahi Linux (`dnf` present)**: ensures `dkms`, `kernel-16k-devel`, `rpm-build`, `gcc-c++`, `libdrm-devel`, and `make` are used to run `make rpm-github` (building `aarch64/displaylink-<VERSION>-<RELEASE>.github_evdi.aarch64.rpm`) and installs/upgrades via `sudo dnf install`.
- **Non-RPM DKMS hosts (Arch / CachyOS / Debian / Ubuntu)**: idempotently applies the current `evdi-cpu-optimizations.patch` to the installed `/usr/src/evdi-*` DKMS tree (restoring from pristine backup whenever the patch changes), rebuilds/installs via DKMS for `$(uname -r)`, and reloads `evdi`.

## Keeping It Installed Across Fedora Kernel Bumps

### Routine kernel updates (automatic via DKMS)

`displaylink` registers `evdi/<VERSION>-<RELEASE>` with DKMS. Whenever `dnf upgrade` installs a new `kernel-16k` (together with `kernel-16k-devel`), DKMS automatically rebuilds and signs `evdi.ko.xz` for the new kernel.

Verify the module is built for your running kernel:

```shell
dkms status
modinfo evdi
```

### When a major kernel bump breaks `evdi` compilation

If `dkms status` shows `evdi` failed to build for a new kernel (check `/var/log/displaylink/displaylink.log` or `/var/lib/dkms/evdi/*/build/make.log`):

1. **Rebase onto upstream `displaylink-rpm`** to pick up newer DisplayLinkManager and `evdi` releases:
   ```shell
   git fetch origin
   git rebase origin/master
   ```
2. **Or bump `evdi` directly** if a newer [DisplayLink/evdi](https://github.com/DisplayLink/evdi/releases) tag is out before `displaylink-rpm` updates:
   - Update `VERSION` (and `RELEASE`) in `Makefile` and `displaylink.spec`, then run `make install`.
   - If the fix is only on `DisplayLink/evdi` `main` (unreleased), build with `make rawhide` and install the resulting RPM in `aarch64/`.
3. **Confirm DKMS built the module** for the new kernel with `dkms status`.

## Manual Wake Recovery

If external displays stay dark after resume:

```shell
sudo ./displaylink-reset.sh
```
