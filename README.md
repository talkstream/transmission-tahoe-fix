# Transmission — macOS Fixes (26.x Tahoe · 27.x)

Fixes for Transmission 4.1.x on macOS 27.x and Tahoe 26.x — the releases these were tested on: **torrent stalls** and **hang on quit**. Older kernels that expose only `net.inet.tcp.ecn_initiate_out` (Sequoia 15.x) are handled by the same code and covered by `scripts/selftest-ecn.sh`, but no such machine was tested. The repository name keeps "tahoe" for the sake of existing links — the fixes track current macOS.

## Status (September 2026)

- **macOS 27.0 removed the `net.inet.tcp.ecn_initiate_out` sysctl**, leaving `net.inet.tcp.ecn` as the only ECN knob. Observed on 27.0 build 26A428: `sysctl net.inet.tcp.ecn_initiate_out` → `unknown oid` (exit 1), while `sysctl net.inet.tcp | grep -i ecn` lists `ecn`, `ecn_setup_percentage` and `accurate_ecn`. No xnu source covering 27.x is published yet, so the removal is stated from the running kernel, not from source; the last published tree already announced it (`/* TODO: remove ecn_initiate_out once libnetcore ECN cleanup changes land */`, `bsd/netinet/tcp_output.c:202` in [xnu-12377.1.9](https://github.com/apple-oss-distributions/xnu/blob/xnu-12377.1.9/bsd/netinet/tcp_output.c#L202)). There both names are aliases of one variable, handled by `sysctl_change_ecn_setting` and defaulting to enabled (`int tcp_ecn = 1;`, line 209); in [xnu-11215.1.10](https://github.com/apple-oss-distributions/xnu/blob/xnu-11215.1.10/bsd/netinet/tcp_output.c#L228) there is no `net.inet.tcp.ecn` at all — only `ecn_initiate_out` and `ecn_negotiate_in`, both defaulting to `2`.
- The LaunchDaemon and the preflight now set whichever knobs the running kernel exposes, and verify each one reads back `0`, instead of writing a fixed pair; earlier versions of both exited non-zero on 27.x (unknown oid `ecn_initiate_out`) and on kernels without `net.inet.tcp.ecn`. `scripts/selftest-ecn.sh` checks the logic of both against all three knob sets, without root.
- Latest stable Transmission **4.1.3** (2026-06-30) contains **no fix** for the quit hang (`tr_sessionClose()` still waits unconditionally) and nothing uTP/ECN-related: per its [release notes](https://github.com/transmission/transmission/releases/tag/4.1.3) it fixes a CORS/anti-CSRF nonce leak ([#8938](https://github.com/transmission/transmission/pull/8938)), a use-after-free in peer code ([#8921](https://github.com/transmission/transmission/pull/8921)) and two build errors. 4.1.2 (2026-06-02) was likewise unrelated (verified against the [4.1.1…4.1.2 diff](https://github.com/transmission/transmission/compare/4.1.1...4.1.2)). The workarounds and patches here are still needed.
- 4.1.2 **does** ship [#8748](https://github.com/transmission/transmission/pull/8748) — a cherry-pick of [#8745](https://github.com/transmission/transmission/pull/8745) (TCP segments ≥128 bytes), which closed [#8308](https://github.com/transmission/transmission/issues/8308) "no downloading on Mac" — a related but distinct connectivity bug. If you see stalls on ≤4.1.1, upgrade first; the fixes here address what remains.
- Upstream fix for the quit hang: [PR #8632](https://github.com/transmission/transmission/pull/8632) — open, awaiting review (revised 2026-06-11; see [Code fix](#code-fix-patches)).
- [#7642](https://github.com/transmission/transmission/issues/7642) (quit hang, labeled "pr welcome") — open. [#8305](https://github.com/transmission/transmission/issues/8305) (slow speeds on Mac) — open.
- Verified on macOS Tahoe 26.4 Beta 2 through 26.6 and on macOS 27.0 (26A428).

## Problems

### 1. Torrents stall / no download speed

**Root cause (as established by local testing — see caveat below):** macOS ships with ECN enabled. In every xnu source cited above the knob defaults to a non-zero value (`tcp_ecn = 1`, `tcp_ecn_outbound = 2`); on 27.x neither a source nor a measurement is available here, since the LaunchDaemon sets the knob to `0` at boot — the fix assumes ECN is still on by default there. Some BitTorrent peers, NAT routers, and middleboxes drop or ignore ECN-marked TCP SYN packets, causing connections to time out or cycle between brief activity and stalls.

Additionally, uTP (UDP-based transport) connections in Transmission 4.1.x die after ~2 minutes on 26.x even with ECN disabled — disabling uTP, DHT, and UPnP/NAT-PMP is what decisively stabilizes peer connections.

> **Caveat:** the ECN hypothesis is based on testing on one machine (disabling ECN measurably reduced stalls); it is not confirmed by Apple or Transmission upstream. The uTP/DHT/UPnP disabling (preflight Phase 1.6) was the most impactful fix in our testing.

**Transmission issues:** [#8305](https://github.com/transmission/transmission/issues/8305), [#8308](https://github.com/transmission/transmission/issues/8308)

### 2. Hang on quit (deadlock)

**Root cause:** `tr_sessionClose()` calls `closed_future.wait()`, which blocks indefinitely. The session thread may be stuck in a kernel-level `connect()` call (exacerbated by ECN) or in disk I/O on external drives. The main thread waits forever for the session thread to signal completion.

**Transmission issues:** [#7642](https://github.com/transmission/transmission/issues/7642) (pr welcome), [#7784](https://github.com/transmission/transmission/issues/7784), [#4759](https://github.com/transmission/transmission/issues/4759), [#6654](https://github.com/transmission/transmission/issues/6654)

## Solution

### OS-level workarounds (`scripts/`)

| Script | Purpose |
|--------|---------|
| `transmission-preflight.sh` | Apply all OS fixes before launching Transmission |
| `transmission-enhanced-monitor.sh` | Real-time monitoring with quit-hang detection and auto-spindump |
| `transmission-safe-quit.sh` | Safe quit: pause torrents → drain connections → quit → SIGTERM/SIGKILL fallback |
| `com.local.disable-ecn.plist` | LaunchDaemon to persist the ECN fix across reboots |
| `selftest-ecn.sh` | Checks the ECN logic of the plist and the preflight against all three known knob sets and three failure modes (stub `sysctl`, no root) |

**Quick start:**
```bash
# Apply fixes (requires sudo for sysctl/pmset)
sudo bash scripts/transmission-preflight.sh

# Install persistent ECN fix
sudo cp scripts/com.local.disable-ecn.plist /Library/LaunchDaemons/
sudo launchctl bootstrap system /Library/LaunchDaemons/com.local.disable-ecn.plist

# Monitor Transmission (sudo recommended: spindump needs root)
sudo bash scripts/transmission-enhanced-monitor.sh 3

# Safe quit when needed
bash scripts/transmission-safe-quit.sh
```

Optional: if you download to an external drive, export `TORRENT_VOLUME=<VolumeName>` (the name under `/Volumes/`) — the preflight will warn when the volume is missing, and the monitor will report per-volume disk I/O.

The monitor writes its log and spindumps to a private per-user directory: `$TMPDIR/transmission-samples-<uid>/` (the exact paths are printed at startup).

The LaunchDaemon logs to `/var/log/disable-ecn.log`; after it runs, `launchctl print system/com.local.disable-ecn` reports "Could not find service" — that is what `LaunchOnlyOnce` does with a finished one-shot job, not a failure. Check the log or `sysctl net.inet.tcp.ecn` instead.

If you already had the pre-September-2026 plist installed, reinstall it (`sudo cp` + `sudo launchctl bootstrap` as above) — on macOS 27 the old command exits non-zero because of the removed oid (the `ecn=0` write itself still landed).

### Code fix (`patches/`)

| Patch | Target |
|-------|--------|
| `0001-fix-quit-hang-add-timeout-to-session-shutdown.patch` | upstream `main` — identical to [PR #8632](https://github.com/transmission/transmission/pull/8632) |
| `0002-backport-quit-hang-timeout-4.1.2.patch` | the `4.1.2` stable release tag |

Replaces `closed_future.wait()` with `closed_future.wait_for(timeout + 5s)` in `tr_sessionClose()`. If the session thread does not complete within the window, a warning is logged and the function returns **without freeing the session or the promise** — the stuck session thread may still touch both, so freeing them would be a use-after-free. They are intentionally leaked; the process is exiting anyway. The promise is heap-allocated so it can outlive the function's stack frame on that path. The normal quit path is unchanged.

```bash
git clone https://github.com/transmission/transmission.git
cd transmission && git checkout 4.1.2
git apply /path/to/patches/0002-backport-quit-hang-timeout-4.1.2.patch
```

Both patches are compile-verified (`libtransmission` target, clang, macOS arm64).

## Fixes applied by the preflight script

| Fix | Setting | Default | Fixed | Persistent |
|-----|---------|---------|-------|-----------|
| Disable ECN | whichever of `net.inet.tcp.ecn` / `ecn_initiate_out` this kernel has (`ecn` alone on 27.0) | 1 in xnu-12377.1.9, 2 in xnu-11215.1.10 | 0 | Via LaunchDaemon |
| Disable disk sleep | `pmset disksleep` | 10 | 0 | No (reboot resets) |
| Disable App Nap | `NSAppSleepDisabled` | not set | YES | Yes |
| Reduce peers | `PeersTorrent`/`PeersTotal` | 120/400 | 60/200 | Yes |
| Reduce TCP connect timeout | `net.inet.tcp.keepinit` | 75000ms | 10000ms | No (reboot resets) |
| Disable uTP | `UTPGlobal` | YES | NO | Yes |
| Disable DHT | `DHTGlobal` | YES | NO | Yes |
| Disable UPnP/NAT-PMP | `NatTraversal` | YES | NO | Yes |

All `defaults write org.m0k.transmission` settings persist across reboots; `sysctl`/`pmset` values reset on reboot (hence the LaunchDaemon for ECN, or re-run the preflight).

## Tested environment

- macOS Tahoe 26.4 Beta 2 → 26.6 and macOS 27.0 (26A428), Apple silicon
- Transmission 4.1.1 (build 56442e2929) on 26.x; 4.1.3 on 27.0 — there only the LaunchDaemon, the preflight ECN phase and a seeding transfer (tracker announce OK) were verified; no download run on 27.0 yet
- Downloads to an external Thunderbolt SSD (APFS)

## License

Scripts: MIT (see [LICENSE](LICENSE)). Patches under `patches/` are derived from Transmission and follow its license (GPL-2.0-or-later).
