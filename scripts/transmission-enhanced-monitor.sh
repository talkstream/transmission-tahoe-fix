#!/usr/bin/env bash
# Enhanced Transmission monitor with quit-detection and auto-spindump
# Usage: sudo bash /tmp/transmission-enhanced-monitor.sh [interval_seconds]
# Log: /tmp/transmission-enhanced-monitor.log
# Spindumps: /tmp/transmission-samples/

set -uo pipefail

INTERVAL="${1:-3}"
LOG="/tmp/transmission-enhanced-monitor.log"
SAMPLES_DIR="/tmp/transmission-samples"
PROC_NAME="Transmission"
STALL_THRESHOLD=5         # intervals without peers before stall alert
QUIT_HANG_THRESHOLD=15    # seconds in QUITTING before HUNG alert
QUIT_POLL_INTERVAL=1      # poll interval during quit phase

# State machine
STATE="WAITING"           # WAITING -> RUNNING -> QUITTING -> HUNG/EXITED
STALL_COUNT=0
QUIT_START=0
SPINDUMP_TAKEN=0
PREV_STATE=""

mkdir -p "$SAMPLES_DIR"

ts() { date "+%Y-%m-%d %H:%M:%S"; }

log() {
    local msg="[$(ts)] $1"
    echo "$msg" | tee -a "$LOG"
}

log_section() {
    echo "--- $1 ---" | tee -a "$LOG"
}

get_pid() {
    pgrep -x "$PROC_NAME" 2>/dev/null | head -1
}

monitor_process() {
    local pid="$1"
    if [[ -z "$pid" ]]; then
        echo "  Process: not running"
        return 1
    fi

    local ps_out
    ps_out=$(ps -p "$pid" -o pid=,stat=,%cpu=,%mem=,rss=,nwchan= 2>/dev/null | tail -1)
    if [[ -z "$ps_out" ]]; then
        echo "  Process: vanished (pid=$pid)"
        return 1
    fi

    local stat cpu mem rss wchan
    stat=$(echo "$ps_out" | awk '{print $2}')
    cpu=$(echo "$ps_out" | awk '{print $3}')
    mem=$(echo "$ps_out" | awk '{print $4}')
    rss=$(echo "$ps_out" | awk '{print $5}')
    wchan=$(echo "$ps_out" | awk '{print $6}')
    local rss_mb=$((rss / 1024))

    local threads
    threads=$(ps -M -p "$pid" 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')

    echo "  Process: pid=$pid state=$stat cpu=${cpu}% mem=${mem}% rss=${rss_mb}MB threads=$threads wchan=$wchan"
    return 0
}

monitor_network() {
    local pid="$1"
    if [[ -z "$pid" ]]; then
        echo "  Network: n/a"
        return
    fi

    # Count TCP states from lsof
    local tcp_est=0 tcp_listen=0 tcp_closing=0 udp=0 peer_ips=0

    local lsof_out
    lsof_out=$(lsof -a -i -n -P -p "$pid" 2>/dev/null)

    tcp_est=$(echo "$lsof_out" | grep -c "ESTABLISHED" 2>/dev/null || true)
    tcp_listen=$(echo "$lsof_out" | grep -c "LISTEN" 2>/dev/null || true)
    tcp_closing=$(echo "$lsof_out" | grep -cE "CLOSE_WAIT|TIME_WAIT|FIN_WAIT" 2>/dev/null || true)
    udp=$(echo "$lsof_out" | grep -c "UDP" 2>/dev/null || true)
    peer_ips=$(echo "$lsof_out" | grep -v "LISTEN" | awk -F'>' '{print $2}' | awk -F: '{print $1}' | sort -u | grep -c "." 2>/dev/null || true)

    local total_peers=$((tcp_est + udp))
    echo "  Network: tcp_est=$tcp_est tcp_listen=$tcp_listen tcp_closing=$tcp_closing udp(uTP)=$udp unique_ips=$peer_ips total_peers=$total_peers"
}

monitor_disk_io() {
    # Auto-detect WDBLACK physical disk for iostat
    if ! mount | grep -q WDBLACK; then
        echo "  Disk I/O: WDBLACK not mounted"
        return
    fi

    # APFS: volume is on synthesized disk (disk5), physical disk is different (disk4)
    # Find physical disk via: diskutil info disk5 -> "Part of Whole" or via diskutil list
    local synth_disk phys_disk
    synth_disk=$(diskutil info /Volumes/WDBLACK 2>/dev/null | awk '/Device Node/ {print $NF}' | sed 's|/dev/||;s/s[0-9]*$//')
    if [[ -z "$synth_disk" ]]; then
        echo "  Disk I/O: cannot determine disk for WDBLACK"
        return
    fi

    # Get physical store from APFS container (e.g., "APFS Physical Store Disk:   disk4s2")
    phys_disk=$(diskutil apfs list "$synth_disk" 2>/dev/null | awk '/APFS Physical Store Disk:/ {print $NF}' | sed 's/s[0-9]*$//' | head -1)
    if [[ -z "$phys_disk" ]]; then
        # Fallback: try the synthesized disk itself
        phys_disk="$synth_disk"
    fi

    local io_out
    io_out=$(iostat -d -c 2 -w 1 "$phys_disk" 2>/dev/null | tail -1)
    if [[ -n "$io_out" ]]; then
        local kbt tps mbs
        kbt=$(echo "$io_out" | awk '{print $1}')
        tps=$(echo "$io_out" | awk '{print $2}')
        mbs=$(echo "$io_out" | awk '{print $3}')
        echo "  Disk I/O: $phys_disk KB/t=$kbt tps=$tps MB/s=$mbs"
    else
        echo "  Disk I/O: iostat unavailable for $phys_disk"
    fi
}

detect_stall() {
    local peers="$1"
    if [[ "$peers" -eq 0 ]]; then
        ((STALL_COUNT++))
        if [[ $STALL_COUNT -ge $STALL_THRESHOLD ]]; then
            log "  *** STALL ALERT: 0 peers for $((STALL_COUNT * INTERVAL))s ***"
        fi
    else
        if [[ $STALL_COUNT -ge $STALL_THRESHOLD ]]; then
            log "  Stall recovered after $((STALL_COUNT * INTERVAL))s"
        fi
        STALL_COUNT=0
    fi
}

auto_spindump() {
    local pid="$1"
    if [[ $SPINDUMP_TAKEN -eq 1 ]]; then
        return
    fi
    local dump_file="$SAMPLES_DIR/transmission-hang-$(date +%Y%m%d-%H%M%S).txt"
    log "  Capturing spindump -> $dump_file"
    if spindump "$pid" 3 -file "$dump_file" 2>/dev/null; then
        log "  Spindump saved: $dump_file"
    else
        # Fallback to sample
        log "  spindump failed, trying sample..."
        sample "$pid" 3 -file "$dump_file" 2>/dev/null || true
    fi
    SPINDUMP_TAKEN=1
}

transition_state() {
    local new_state="$1"
    if [[ "$STATE" != "$new_state" ]]; then
        PREV_STATE="$STATE"
        STATE="$new_state"
        log "  State: $PREV_STATE -> $STATE"
    fi
}

# --- Main loop ---
log "=========================================="
log "Transmission Enhanced Monitor started"
log "  Interval: ${INTERVAL}s (${QUIT_POLL_INTERVAL}s during quit)"
log "  Stall threshold: $((STALL_THRESHOLD * INTERVAL))s"
log "  Quit hang threshold: ${QUIT_HANG_THRESHOLD}s"
log "  Log: $LOG"
log "  Spindumps: $SAMPLES_DIR"
log "=========================================="
echo ""
echo "Press Ctrl+C to stop monitoring."
echo ""

cleanup() {
    log "Monitor stopped (signal received)"
    exit 0
}
trap cleanup INT TERM

while true; do
    local_interval="$INTERVAL"
    pid=$(get_pid)

    case "$STATE" in
        WAITING)
            if [[ -n "$pid" ]]; then
                transition_state "RUNNING"
                STALL_COUNT=0
                SPINDUMP_TAKEN=0
            else
                # Quiet waiting, log every 10th interval
                if (( SECONDS % (INTERVAL * 10) < INTERVAL )); then
                    log "Waiting for Transmission to start..."
                fi
                sleep "$local_interval"
                continue
            fi
            ;;

        RUNNING)
            if [[ -z "$pid" ]]; then
                transition_state "EXITED"
                log "Transmission exited cleanly"
                transition_state "WAITING"
                continue
            fi

            # Detect quit: process exists but no longer in GUI process list
            # This is more reliable than counting windows (which can be 0 during minimization)
            in_gui=$(osascript -e 'tell application "System Events" to (name of processes) contains "Transmission"' 2>/dev/null || echo "true")
            if [[ "$in_gui" == "false" ]] && [[ -n "$pid" ]]; then
                transition_state "QUITTING"
                QUIT_START=$SECONDS
                SPINDUMP_TAKEN=0
                local_interval="$QUIT_POLL_INTERVAL"
            fi

            log_section "Monitor $(ts)"
            monitor_process "$pid" | tee -a "$LOG"
            monitor_network "$pid" | tee -a "$LOG"
            monitor_disk_io | tee -a "$LOG"

            # Extract peer count for stall detection (TCP + UDP, since uTP uses UDP)
            lsof_data=$(lsof -a -i -n -P -p "$pid" 2>/dev/null || true)
            peers_tcp=$(echo "$lsof_data" | grep -c "ESTABLISHED" || true)
            peers_udp=$(echo "$lsof_data" | grep -c "UDP" || true)
            peers=$((peers_tcp + peers_udp))
            detect_stall "$peers"
            echo "" | tee -a "$LOG"
            ;;

        QUITTING)
            local_interval="$QUIT_POLL_INTERVAL"
            pid=$(get_pid)

            if [[ -z "$pid" ]]; then
                elapsed=$((SECONDS - QUIT_START))
                transition_state "EXITED"
                log "Transmission exited after ${elapsed}s quit time"
                transition_state "WAITING"
                continue
            fi

            elapsed=$((SECONDS - QUIT_START))
            log "QUITTING: ${elapsed}s elapsed (pid=$pid)"
            monitor_process "$pid" | tee -a "$LOG"
            monitor_network "$pid" | tee -a "$LOG"

            if [[ $elapsed -ge $QUIT_HANG_THRESHOLD ]]; then
                transition_state "HUNG"
                log "  *** HUNG ALERT: quit taking ${elapsed}s (threshold=${QUIT_HANG_THRESHOLD}s) ***"
                auto_spindump "$pid"
            fi
            ;;

        HUNG)
            local_interval="$QUIT_POLL_INTERVAL"
            pid=$(get_pid)

            if [[ -z "$pid" ]]; then
                elapsed=$((SECONDS - QUIT_START))
                log "Transmission finally exited after ${elapsed}s (was HUNG)"
                transition_state "WAITING"
                continue
            fi

            elapsed=$((SECONDS - QUIT_START))
            log "HUNG: ${elapsed}s (pid=$pid) — consider: kill $pid or kill -9 $pid"
            monitor_process "$pid" | tee -a "$LOG"

            # Take another spindump every 30s
            if [[ $((elapsed % 30)) -lt $QUIT_POLL_INTERVAL ]] && [[ $SPINDUMP_TAKEN -eq 1 ]]; then
                SPINDUMP_TAKEN=0
                auto_spindump "$pid"
            fi
            ;;
    esac

    sleep "$local_interval"
done
