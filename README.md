# Transmission 4.1.1 — macOS Tahoe Fix

Fixes for Transmission 4.1.1 on macOS Tahoe 26.x (also applies to Sequoia 15.x).

## Problems

### 1. Torrents stall / no download speed
**Root cause:** macOS Tahoe enables ECN (`net.inet.tcp.ecn_initiate_out=1`) by default. Many BitTorrent peers, NAT routers, and middleboxes drop or ignore ECN-marked TCP SYN packets, causing connections to time out or cycle between brief activity and stalls.

Additionally, uTP (UDP-based transport) connections in Transmission 4.1.1 die after ~2 minutes even with ECN disabled — disabling uTP, DHT, and UPnP/NAT-PMP stabilizes peer connections.

**Transmission issues:** [#8305](https://github.com/transmission/transmission/issues/8305), [#8308](https://github.com/transmission/transmission/issues/8308)

### 2. Hang on quit (deadlock)
**Root cause:** `tr_sessionClose()` calls `closed_future.wait()` which blocks indefinitely. The session thread may be stuck in a kernel-level `connect()` call (exacerbated by ECN) or disk I/O on external drives. The main thread waits forever for the session thread to signal completion.

**Transmission issues:** [#7642](https://github.com/transmission/transmission/issues/7642) (pr welcome), [#7784](https://github.com/transmission/transmission/issues/7784), [#4759](https://github.com/transmission/transmission/issues/4759), [#6654](https://github.com/transmission/transmission/issues/6654)

## Solution

### OS-level workarounds (`scripts/`)

| Script | Purpose |
|--------|---------|
| `transmission-preflight.sh` | Apply all OS fixes before launching Transmission |
| `transmission-enhanced-monitor.sh` | Real-time monitoring with quit hang detection and auto-spindump |
| `transmission-safe-quit.sh` | Safe quit: pause torrents → drain connections → quit → kill fallback |
| `com.local.disable-ecn.plist` | LaunchDaemon to persist ECN fix across reboots |

**Quick start:**
```bash
# Apply fixes (requires sudo for sysctl/pmset)
sudo bash scripts/transmission-preflight.sh

# Install persistent ECN fix
sudo cp scripts/com.local.disable-ecn.plist /Library/LaunchDaemons/
sudo launchctl load /Library/LaunchDaemons/com.local.disable-ecn.plist

# Monitor Transmission
sudo bash scripts/transmission-enhanced-monitor.sh 3

# Safe quit when needed
bash scripts/transmission-safe-quit.sh
```

### Code fix (`patches/`)

**`0001-fix-quit-hang-add-timeout-to-session-shutdown.patch`**

Replaces `closed_future.wait()` with `closed_future.wait_for(timeout + 5s)` in `tr_sessionClose()`. If the session thread doesn't complete within the timeout window, logs a warning and proceeds with cleanup instead of hanging forever.

```diff
-    closed_future.wait();
+    auto const wait_limit = std::chrono::milliseconds{...} + 5s;
+    if (closed_future.wait_for(wait_limit) == std::future_status::timeout)
+    {
+        tr_logAddWarn("Session shutdown timed out; forcing cleanup");
+    }
```

## Fixes applied by preflight script

| Fix | Setting | Default | Fixed | Persistent |
|-----|---------|---------|-------|-----------|
| Disable ECN | `net.inet.tcp.ecn` | 1 | 0 | Via LaunchDaemon |
| Disable disk sleep | `pmset disksleep` | 10 | 0 | No (reboot resets) |
| Disable App Nap | `NSAppSleepDisabled` | not set | YES | Yes |
| Reduce peers | `PeersTorrent`/`PeersTotal` | 120/400 | 60/200 | Yes |
| Reduce TCP connect timeout | `net.inet.tcp.keepinit` | 75000ms | 10000ms | No (reboot resets) |
| Disable uTP | `UTPGlobal` | YES | NO | Yes |
| Disable DHT | `DHTGlobal` | YES | NO | Yes |
| Disable UPnP/NAT-PMP | `NatTraversal` | YES | NO | Yes |

## Environment

- macOS Tahoe 26.4 Beta 2 (Mac15,6 / M4 Pro, 18 GB RAM)
- Transmission 4.1.1 (build 56442e2929)
- External SSD: WD Black 2TB (APFS, Thunderbolt)

## License

Scripts: MIT. Patch: follows Transmission's license (GPL-2.0-or-later).
