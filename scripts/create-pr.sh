#!/usr/bin/env bash
# HISTORICAL: this script already served its purpose — the PR exists as
# https://github.com/transmission/transmission/pull/8632
# Kept for reference. It refuses to run if the PR is already open.
# Usage: bash scripts/create-pr.sh

set -euo pipefail

existing=$(gh pr list --repo transmission/transmission \
    --head talkstream:fix/quit-hang-timeout --state all --json number --jq '.[0].number' 2>/dev/null || true)
if [[ -n "$existing" ]]; then
    echo "PR already exists: https://github.com/transmission/transmission/pull/$existing — nothing to do."
    exit 0
fi

echo "Creating PR on transmission/transmission..."

PR_URL=$(gh api repos/transmission/transmission/pulls -X POST \
  -f title="fix: add timeout to session shutdown to prevent deadlock on quit" \
  -f head="talkstream:fix/quit-hang-timeout" \
  -f base="main" \
  -f body="$(cat <<'PREOF'
## Summary

Replace `closed_future.wait()` with `closed_future.wait_for()` in `tr_sessionClose()` to prevent the main thread from blocking indefinitely during application shutdown.

## Problem

When quitting Transmission on macOS, the main thread calls `tr_sessionClose()` which posts a shutdown task to the session thread and then calls `closed_future.wait()` — an unconditional, indefinite wait. If the session thread is stuck in a blocking kernel call, the future is never fulfilled and the application hangs.

**Observed scenarios:**

1. **macOS with ECN enabled** (`net.inet.tcp.ecn`; before macOS 27 the same setting was also reachable as `net.inet.tcp.ecn_initiate_out`, an oid 27 removed): TCP `connect()` calls to peers that don't support ECN can block for 75+ seconds in the kernel (`lck_mtx_sleep` in `__connect`). Multiple simultaneous connections compound the issue.
2. **External USB/Thunderbolt drives**: Disk I/O operations can become uninterruptible when macOS puts external drives to sleep (`disksleep=10`), blocking the session thread in kernel I/O wait.
3. **UPnP shutdown**: `UPNP_GetValidIGD()` performs a blocking HTTP request that can hang for 30+ seconds (ref #4759).

In all cases, the session thread cannot reach `closeImplPart1`/`closeImplPart2` to fulfill the promise, and the main thread waits forever.

**Evidence from hang reports** (macOS spindump):
```
Thread 0 (Main):    applicationWillTerminate: → tr_sessionClose() → std::future::wait()
Thread 3 (Session): __connect() → lck_mtx_sleep [blocked 26+ seconds]
```

## Fix

```diff
-    closed_future.wait();
+    auto const wait_limit = std::chrono::milliseconds{static_cast<int64_t>(timeout_secs * 1000.0)} + 5s;
+    if (closed_future.wait_for(wait_limit) == std::future_status::timeout)
+    {
+        tr_logAddWarn(fmt::format("Session shutdown timed out after {:.0f}s; forcing cleanup", timeout_secs + 5.0));
+    }
```

The timeout is `timeout_secs + 5s` (default: 20s total), giving the internal shutdown phases their full deadline plus a grace period. If the session thread doesn't complete, a warning is logged and `delete session` proceeds — which is safe because the process is terminating anyway.

**Note:** The internal deadline mechanism in `closeImplPart1`/`closeImplPart2` already handles graceful degradation (skipping pending announces, web requests, etc.). This fix only adds a safety net for when the session thread itself is blocked before reaching that code.

## Testing

- Tested on macOS Tahoe 26.4 Beta 2, Mac15,6 (M4 Pro), Transmission 4.1.1
- Confirmed quit completes in <20s vs hanging indefinitely before
- Normal quit path (no stuck connections) is unaffected — `wait_for()` returns immediately when the promise is fulfilled

## Related Issues

- Fixes #7642 — Stall on quit (labeled "pr welcome")
- Ref #7784 — macOS Tahoe frozen by quit
- Ref #4759 — Appears to hang in UPNP_GetValidIGD() while quitting
- Ref #6654 — Hangs and cannot be force quit if using USB drives
- Ref #5243 — 4.0.2 freezes when quitting on macOS
- Ref #5625 — Failed to quit after hanging
PREOF
)" --jq '.html_url')

echo "PR created: $PR_URL"
