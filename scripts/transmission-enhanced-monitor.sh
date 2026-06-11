#!/usr/bin/env bash
# Enhanced Transmission monitor with quit-hang detection and auto-spindump
# Usage: sudo bash scripts/transmission-enhanced-monitor.sh [interval_seconds]
#   (sudo recommended: spindump needs root; GUI quit detection is delegated
#    back to the invoking user via `launchctl asuser`)
# Optional env: TORRENT_VOLUME=<VolumeName> — enable disk I/O stats for it.
# Log and spindumps: $TMPDIR/transmission-samples-<uid>/ (mode 700)
#
# NOTE: this script intentionally uses `set -uo pipefail` WITHOUT -e:
# non-zero exits from pgrep/lsof/osascript are expected states the monitoring
# loop must survive, not fatal errors.

set -uo pipefail
umask 077

INTERVAL="${1:-3}"
# 1..3600s: the 4-digit regex cap keeps the value safely inside bash
# integer arithmetic before the numeric comparison
if ! [[ "$INTERVAL" =~ ^[1-9][0-9]{0,3}$ ]] || (( INTERVAL > 3600 )); then
    echo "Usage: $0 [interval_seconds] — integer 1..3600 expected, got: '$INTERVAL'" >&2
    exit 2
fi

PROC_NAME="Transmission"
STALL_THRESHOLD=5         # intervals without peers before stall alert
QUIT_HANG_THRESHOLD=15    # seconds in QUITTING before HUNG alert
QUIT_POLL_INTERVAL=1      # poll interval during quit phase

# Private per-user work dir: avoids root/user ownership clashes and /tmp
# squatting (refuse symlinks and dirs owned by someone else).
SAMPLES_DIR="${TMPDIR:-/tmp}/transmission-samples-$(id -u)"
# umask 077 above makes the dir 0700 at creation time
mkdir -p "$SAMPLES_DIR" 2>/dev/null
if [[ -L "$SAMPLES_DIR" || ! -d "$SAMPLES_DIR" || ! -O "$SAMPLES_DIR" ]]; then
    echo "Refusing to use unsafe samples dir: $SAMPLES_DIR" >&2
    exit 1
fi
chmod 700 "$SAMPLES_DIR"
LOG="$SAMPLES_DIR/monitor.log"

# State machine
STATE="WAITING"           # WAITING -> RUNNING -> {QUITTING -> HUNG} -> EXITED -> WAITING (EXITED is transient)
STALL_COUNT=0
QUIT_START=0
QUIT_PID=""
SPINDUMP_TAKEN=0
LAST_DUMP_ELAPSED=0
PREV_STATE=""
GUI_DEGRADED_WARNED=0

ts() { date "+%Y-%m-%d %H:%M:%S"; }

log() {
    local msg
    msg="[$(ts)] $1"
    echo "$msg" | tee -a "$LOG"
}

log_section() {
    echo "--- $1 ---" | tee -a "$LOG"
}

get_pid() {
    pgrep -x "$PROC_NAME" 2>/dev/null | head -1
}

# Run osascript as the GUI user even when the monitor runs under sudo
# (System Events rejects connections from root).
gui_osascript() {
    local gui_user="${SUDO_USER:-}"
    if [[ $EUID -eq 0 && -n "$gui_user" && "$gui_user" != "root" ]]; then
        launchctl asuser "$(id -u "$gui_user")" sudo -u "$gui_user" osascript "$@" 2>/dev/null
    else
        osascript "$@" 2>/dev/null
    fi
}

# Connected UDP sockets show 'local->remote' in lsof output; listeners show
# '*:*' or no arrow at all — count only real peer connections.
count_udp_peers() {
    echo "$1" | grep 'UDP' | grep -- '->' | grep -vc -- '->\*:\*' || true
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

    local lsof_out tcp_est tcp_listen tcp_closing udp_peers udp_total peer_ips
    lsof_out=$(lsof -a -i -n -P -p "$pid" 2>/dev/null)

    tcp_est=$(echo "$lsof_out" | grep -c "ESTABLISHED" || true)
    tcp_listen=$(echo "$lsof_out" | grep -c "LISTEN" || true)
    tcp_closing=$(echo "$lsof_out" | grep -cE "CLOSE_WAIT|TIME_WAIT|FIN_WAIT" || true)
    udp_peers=$(count_udp_peers "$lsof_out")
    udp_total=$(echo "$lsof_out" | grep -c "UDP" || true)
    # Strip '-> ', the '(STATE)' suffix, then the trailing :port — keeps
    # bracketed IPv6 addresses ([2001:db8::1]) intact, unlike cut -d:
    peer_ips=$(echo "$lsof_out" | grep -- '->' | sed 's/.*->//; s/ .*//; s/:[0-9]*$//' | grep -v '^\*' | sort -u | grep -c . || true)

    local total_peers=$((tcp_est + udp_peers))
    echo "  Network: tcp_est=$tcp_est tcp_listen=$tcp_listen tcp_closing=$tcp_closing udp_peers=$udp_peers udp_total=$udp_total unique_ips=$peer_ips total_peers=$total_peers"
}

monitor_disk_io() {
    # Per-volume stats are opt-in: set TORRENT_VOLUME to your download volume.
    if [[ -z "${TORRENT_VOLUME:-}" ]]; then
        return
    fi
    if ! mount | grep -q "/Volumes/${TORRENT_VOLUME}"; then
        echo "  Disk I/O: ${TORRENT_VOLUME} not mounted"
        return
    fi

    # APFS: the volume lives on a synthesized disk; iostat needs the physical
    # store (find it via `diskutil apfs list`).
    local synth_disk phys_disk
    synth_disk=$(diskutil info "/Volumes/${TORRENT_VOLUME}" 2>/dev/null | awk '/Device Node/ {print $NF}' | sed 's|/dev/||;s/s[0-9]*$//')
    if [[ -z "$synth_disk" ]]; then
        echo "  Disk I/O: cannot determine disk for ${TORRENT_VOLUME}"
        return
    fi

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
        STALL_COUNT=$((STALL_COUNT + 1))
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
    # Unpredictable suffix: the dir is private (0700), this is defense in depth
    local dump_file
    dump_file="$SAMPLES_DIR/transmission-hang-$(date +%Y%m%d-%H%M%S)-$$-$RANDOM.txt"
    log "  Capturing spindump -> $dump_file"
    # spindump writes via -o (needs root); sample uses -file (works without root)
    if spindump "$pid" 3 -o "$dump_file" 2>/dev/null; then
        log "  Spindump saved: $dump_file"
    else
        log "  spindump failed (needs root?), trying sample..."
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
if [[ -z "${TORRENT_VOLUME:-}" ]]; then
    log "  Disk I/O stats: disabled (set TORRENT_VOLUME=<VolumeName> to enable)"
else
    log "  Disk I/O stats: /Volumes/${TORRENT_VOLUME}"
fi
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
                QUIT_PID=""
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

            # Detect quit: process exists but no longer in GUI process list.
            # Empty output = osascript unavailable (e.g. headless session):
            # warn once and keep treating the app as present.
            in_gui=$(gui_osascript -e 'tell application "System Events" to (name of processes) contains "Transmission"') || in_gui=""
            if [[ -z "$in_gui" ]]; then
                if [[ $GUI_DEGRADED_WARNED -eq 0 ]]; then
                    log "  [WARN] GUI quit detection unavailable (osascript failed) — QUITTING state will not be detected"
                    GUI_DEGRADED_WARNED=1
                fi
                in_gui="true"
            fi
            if [[ "$in_gui" == "false" ]] && [[ -n "$pid" ]]; then
                transition_state "QUITTING"
                QUIT_START=$SECONDS
                QUIT_PID="$pid"
                STALL_COUNT=0
                SPINDUMP_TAKEN=0
                local_interval="$QUIT_POLL_INTERVAL"
            fi

            log_section "Monitor $(ts)"
            monitor_process "$pid" | tee -a "$LOG"
            monitor_network "$pid" | tee -a "$LOG"
            monitor_disk_io | tee -a "$LOG"

            # Peer count for stall detection: TCP ESTABLISHED + connected UDP
            # (uTP) — listeners excluded, see count_udp_peers()
            lsof_data=$(lsof -a -i -n -P -p "$pid" 2>/dev/null || true)
            peers_tcp=$(echo "$lsof_data" | grep -c "ESTABLISHED" || true)
            peers_udp=$(count_udp_peers "$lsof_data")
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

            # A different PID means the old process exited and a new instance
            # started — do not attribute the new process to the old quit.
            if [[ -n "$QUIT_PID" && "$pid" != "$QUIT_PID" ]]; then
                log "Old process (pid=$QUIT_PID) gone; new instance detected (pid=$pid)"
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
                LAST_DUMP_ELAPSED=$elapsed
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

            if [[ -n "$QUIT_PID" && "$pid" != "$QUIT_PID" ]]; then
                log "Old process (pid=$QUIT_PID) gone; new instance detected (pid=$pid)"
                transition_state "WAITING"
                continue
            fi

            elapsed=$((SECONDS - QUIT_START))
            log "HUNG: ${elapsed}s (pid=$pid) — consider: kill $pid or kill -9 $pid"
            monitor_process "$pid" | tee -a "$LOG"

            # Take a fresh spindump every 30s while hung
            if [[ $((elapsed - LAST_DUMP_ELAPSED)) -ge 30 ]]; then
                SPINDUMP_TAKEN=0
                auto_spindump "$pid"
                LAST_DUMP_ELAPSED=$elapsed
            fi
            ;;
    esac

    sleep "$local_interval"
done
