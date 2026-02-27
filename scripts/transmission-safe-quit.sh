#!/usr/bin/env bash
# Safe quit for Transmission — pauses torrents, drains connections, then quits
# Usage: bash /tmp/transmission-safe-quit.sh
# Falls back to kill -9 if quit hangs

set -uo pipefail

DRAIN_WAIT=10       # seconds to wait after pausing for connections to drain
QUIT_TIMEOUT=30     # seconds to wait for clean quit before kill -9

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

ts() { date "+%H:%M:%S"; }
log()      { printf "[$(ts)] %s\n" "$1"; }
log_ok()   { printf "[$(ts)] ${GREEN}[OK]${NC}   %s\n" "$1"; }
log_warn() { printf "[$(ts)] ${YELLOW}[WARN]${NC} %s\n" "$1"; }
log_fail() { printf "[$(ts)] ${RED}[FAIL]${NC} %s\n" "$1"; }

# Check if Transmission is running
PID=$(pgrep -x Transmission 2>/dev/null | head -1)
if [[ -z "$PID" ]]; then
    log_ok "Transmission is not running"
    exit 0
fi
log "Transmission is running (pid=$PID)"

# Step 1: Pause all torrents via AppleScript
log "Pausing all torrents..."
osascript -e '
tell application "Transmission"
    pause every torrent
end tell
' 2>/dev/null

if [[ $? -eq 0 ]]; then
    log_ok "Torrents paused"
else
    log_warn "Could not pause torrents (AppleScript failed)"
fi

# Step 2: Wait for connections to drain
log "Waiting ${DRAIN_WAIT}s for connections to drain..."
for i in $(seq 1 "$DRAIN_WAIT"); do
    conns=$(lsof -i -n -P -p "$PID" 2>/dev/null | grep -c "ESTABLISHED" || true)
    if [[ "$conns" -eq 0 ]]; then
        log_ok "All connections drained after ${i}s"
        break
    fi
    printf "\r  [$(ts)] Connections remaining: $conns (${i}/${DRAIN_WAIT}s)"
    sleep 1
done
echo ""

# Check remaining connections
conns=$(lsof -i -n -P -p "$PID" 2>/dev/null | grep -c "ESTABLISHED" || true)
if [[ "$conns" -gt 0 ]]; then
    log_warn "$conns connections still open after drain"
fi

# Step 3: Send quit
log "Sending quit to Transmission..."
osascript -e 'tell application "Transmission" to quit' 2>/dev/null

# Step 4: Wait for clean exit
log "Waiting up to ${QUIT_TIMEOUT}s for clean exit..."
for i in $(seq 1 "$QUIT_TIMEOUT"); do
    if ! pgrep -x Transmission >/dev/null 2>&1; then
        log_ok "Transmission exited cleanly after ${i}s"
        exit 0
    fi
    printf "\r  [$(ts)] Waiting... ${i}/${QUIT_TIMEOUT}s"
    sleep 1
done
echo ""

# Step 5: Still running — try SIGTERM
PID=$(pgrep -x Transmission 2>/dev/null | head -1)
if [[ -n "$PID" ]]; then
    log_warn "Clean quit timed out. Sending SIGTERM (pid=$PID)..."
    kill "$PID" 2>/dev/null
    sleep 3

    if ! pgrep -x Transmission >/dev/null 2>&1; then
        log_ok "Transmission exited after SIGTERM"
        exit 0
    fi
fi

# Step 6: Last resort — SIGKILL
PID=$(pgrep -x Transmission 2>/dev/null | head -1)
if [[ -n "$PID" ]]; then
    log_fail "SIGTERM failed. Sending SIGKILL (pid=$PID)..."
    kill -9 "$PID" 2>/dev/null
    sleep 2

    if ! pgrep -x Transmission >/dev/null 2>&1; then
        log_warn "Transmission killed with SIGKILL"
        exit 0
    else
        log_fail "Process $PID is unkillable (likely stuck in kernel I/O)"
        log_fail "Options: wait for I/O to complete, or restart the Mac"
        exit 1
    fi
fi

log_ok "Transmission is no longer running"
exit 0
