#!/usr/bin/env bash
# Safe quit for Transmission — pauses torrents, drains connections, then quits
# Usage: bash scripts/transmission-safe-quit.sh
# Escalation: AppleScript pause/quit -> SIGTERM -> SIGKILL
#
# NOTE: this script intentionally uses `set -uo pipefail` WITHOUT -e:
# non-zero exits from pgrep/lsof/osascript are expected states the script
# must handle, not fatal errors.

set -uo pipefail

DRAIN_WAIT=10       # seconds to wait after pausing for connections to drain
QUIT_TIMEOUT=30     # seconds to wait for clean quit before escalating
OSA_TIMEOUT=5       # seconds before declaring an AppleScript call hung

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

ts() { date "+%H:%M:%S"; }
log()      { printf '[%s] %s\n' "$(ts)" "$1"; }
log_ok()   { printf '[%s] %b[OK]%b   %s\n' "$(ts)" "$GREEN" "$NC" "$1"; }
log_warn() { printf '[%s] %b[WARN]%b %s\n' "$(ts)" "$YELLOW" "$NC" "$1"; }
log_fail() { printf '[%s] %b[FAIL]%b %s\n' "$(ts)" "$RED" "$NC" "$1"; }

# macOS ships no `timeout` command — emulate it with a background watchdog.
# Returns 124 if osascript had to be killed (i.e. Transmission is hung).
osascript_with_timeout() {
    local secs="$1"
    shift
    local osa_pid dog_pid rc=0
    osascript "$@" 2>/dev/null &
    osa_pid=$!
    ( sleep "$secs" && kill "$osa_pid" 2>/dev/null ) &
    dog_pid=$!
    wait "$osa_pid" 2>/dev/null || rc=$?
    kill "$dog_pid" 2>/dev/null
    wait "$dog_pid" 2>/dev/null
    # 143/137 = killed by the watchdog (TERM/KILL) -> map to timeout(1) rc
    if [[ $rc -eq 143 || $rc -eq 137 ]]; then
        return 124
    fi
    return "$rc"
}

# Send a signal to a PID only if it still belongs to Transmission —
# guards against the PID being reused by an unrelated process.
kill_transmission() {
    local pid="$1" sig="$2" comm
    comm=$(ps -p "$pid" -o comm= 2>/dev/null || true)
    if [[ "$comm" == *Transmission* ]]; then
        kill "-${sig}" "$pid" 2>/dev/null
        return 0
    fi
    return 1
}

# Connected UDP sockets show 'local->remote' in lsof output; listeners show
# '*:*' or no arrow at all — count only real peer connections.
count_udp_peers() {
    echo "$1" | grep 'UDP' | grep -- '->' | grep -vc -- '->\*:\*' || true
}

# Check if Transmission is running
PID=$(pgrep -x Transmission 2>/dev/null | head -1)
if [[ -z "$PID" ]]; then
    log_ok "Transmission is not running"
    exit 0
fi
log "Transmission is running (pid=$PID)"

# Step 1: Pause all torrents via AppleScript (with watchdog)
log "Pausing all torrents (${OSA_TIMEOUT}s timeout)..."
osascript_with_timeout "$OSA_TIMEOUT" -e 'tell application "Transmission" to pause every torrent'
pause_rc=$?

if [[ $pause_rc -eq 0 ]]; then
    log_ok "Torrents paused"
elif [[ $pause_rc -eq 124 ]]; then
    log_warn "Pause timed out (Transmission is hung) — skipping drain, going to SIGTERM"
    PID=$(pgrep -x Transmission 2>/dev/null | head -1)
    if [[ -n "$PID" ]]; then
        log_warn "Sending SIGTERM (pid=$PID)..."
        kill_transmission "$PID" TERM
        sleep 3
        if ! pgrep -x Transmission >/dev/null 2>&1; then
            log_ok "Transmission exited after SIGTERM"
            exit 0
        fi
        log_fail "SIGTERM failed. Sending SIGKILL..."
        kill_transmission "$PID" KILL
        sleep 2
        if ! pgrep -x Transmission >/dev/null 2>&1; then
            log_warn "Transmission killed with SIGKILL"
            exit 0
        else
            log_fail "Process $PID is unkillable (stuck in kernel I/O)"
            exit 1
        fi
    fi
    exit 0
else
    log_warn "Could not pause torrents (AppleScript failed, rc=$pause_rc)"
fi

# Step 2: Wait for connections to drain
log "Waiting ${DRAIN_WAIT}s for connections to drain..."
for i in $(seq 1 "$DRAIN_WAIT"); do
    lsof_out=$(lsof -a -i -n -P -p "$PID" 2>/dev/null || true)
    tcp_conns=$(echo "$lsof_out" | grep -c "ESTABLISHED" || true)
    udp_conns=$(count_udp_peers "$lsof_out")
    conns=$((tcp_conns + udp_conns))
    if [[ "$conns" -eq 0 ]]; then
        log_ok "All connections drained after ${i}s"
        break
    fi
    printf '\r  [%s] Connections remaining: %d (tcp=%d udp=%d) (%d/%ds)' \
        "$(ts)" "$conns" "$tcp_conns" "$udp_conns" "$i" "$DRAIN_WAIT"
    sleep 1
done
echo ""

# Check remaining connections
lsof_out=$(lsof -a -i -n -P -p "$PID" 2>/dev/null || true)
tcp_conns=$(echo "$lsof_out" | grep -c "ESTABLISHED" || true)
udp_conns=$(count_udp_peers "$lsof_out")
conns=$((tcp_conns + udp_conns))
if [[ "$conns" -gt 0 ]]; then
    log_warn "$conns connections still open after drain (tcp=$tcp_conns, udp=$udp_conns)"
fi

# Step 3: Send quit (with watchdog, then fall through to SIGTERM)
log "Sending quit to Transmission..."
osascript_with_timeout "$OSA_TIMEOUT" -e 'tell application "Transmission" to quit'
if [[ $? -eq 124 ]]; then
    log_warn "Quit AppleScript timed out — will try SIGTERM"
fi

# Step 4: Wait for clean exit
log "Waiting up to ${QUIT_TIMEOUT}s for clean exit..."
for i in $(seq 1 "$QUIT_TIMEOUT"); do
    if ! pgrep -x Transmission >/dev/null 2>&1; then
        log_ok "Transmission exited cleanly after ${i}s"
        exit 0
    fi
    printf '\r  [%s] Waiting... %d/%ds' "$(ts)" "$i" "$QUIT_TIMEOUT"
    sleep 1
done
echo ""

# Step 5: Still running — try SIGTERM
PID=$(pgrep -x Transmission 2>/dev/null | head -1)
if [[ -n "$PID" ]]; then
    log_warn "Clean quit timed out. Sending SIGTERM (pid=$PID)..."
    kill_transmission "$PID" TERM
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
    kill_transmission "$PID" KILL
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
