#!/usr/bin/env bash
# Transmission preflight fixes for macOS 27.x and Tahoe 26.x (the tested ones)
# Applies: disable ECN, disable disk sleep, disable App Nap, reduce peer
# limits, reduce TCP connect timeout, disable uTP/DHT/UPnP.
# Usage: sudo bash scripts/transmission-preflight.sh
# Optional env: TORRENT_VOLUME=<VolumeName> — warn if that volume is not mounted.

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_ok()   { printf '%b[OK]%b   %s\n' "$GREEN" "$NC" "$1"; }
log_warn() { printf '%b[WARN]%b %s\n' "$YELLOW" "$NC" "$1"; }
log_fail() { printf '%b[FAIL]%b %s\n' "$RED" "$NC" "$1"; }
log_info() { printf '       %s\n' "$1"; }

# Disable ECN on whichever sysctl knobs this kernel exposes. Three knob sets
# are known (xnu tags are named because the xnu repo publishes no tag-to-macOS
# mapping; the third is an observation on this machine):
#   ecn_initiate_out + ecn_negotiate_in, no ecn — xnu-11215.1.10 source
#   ecn_initiate_out + ecn, aliases of one variable — xnu-12377.1.9 source
#   ecn only, ecn_initiate_out removed — observed on macOS 27.0 (26A428)
# On success prints the knobs it set; on failure prints why (which knob, the
# kernel's own message, or the value it read back) and returns 1.
# Mirrors the command in com.local.disable-ecn.plist; selftest-ecn.sh runs both.
disable_ecn() {
    local oid err val applied="" failed=""
    for oid in net.inet.tcp.ecn net.inet.tcp.ecn_initiate_out; do
        sysctl -n "$oid" >/dev/null 2>&1 || continue
        # The kernel's own message already names the oid; do not repeat it.
        if ! err=$(sysctl "$oid=0" 2>&1 >/dev/null); then
            failed="${failed:+$failed; }${err:-$oid: write failed}"
            continue
        fi
        # Read back: a write can be accepted and still not take effect.
        val=$(sysctl -n "$oid" 2>/dev/null)
        if [[ "$val" == "0" ]]; then
            applied="${applied:+$applied, }${oid#net.inet.tcp.}=0"
        else
            failed="${failed:+$failed; }${oid}: reads back ${val:-<empty>} after the write"
        fi
    done
    if [[ -n "$failed" ]]; then
        printf '%s' "$failed"
        return 1
    fi
    if [[ -z "$applied" ]]; then
        printf 'no net.inet.tcp.ecn / ecn_initiate_out knob exists on this kernel'
        return 1
    fi
    printf '%s' "$applied"
}

ERRORS=0

echo "============================================"
echo " Transmission Preflight — macOS Fixes (26.x, 27.x)"
echo "============================================"
echo ""

# --- Pre-checks ---
if [[ $EUID -ne 0 ]]; then
    log_fail "Root is required for sysctl/pmset. Run: sudo bash $0"
    exit 1
fi

# Refuse to guess the target user: running from a root shell would silently
# write Transmission preferences for root instead of the real user.
REAL_USER="${SUDO_USER:-}"
if [[ -z "$REAL_USER" || "$REAL_USER" == "root" ]]; then
    log_fail "Run via sudo from a regular user session (the user's Transmission preferences must be written)"
    exit 1
fi

if pgrep -x Transmission >/dev/null 2>&1; then
    log_warn "Transmission is running. Quit it first for settings to take effect."
    echo ""
fi

if [[ -n "${TORRENT_VOLUME:-}" ]] && ! mount | grep -q "/Volumes/${TORRENT_VOLUME}"; then
    log_warn "Download volume '${TORRENT_VOLUME}' is not mounted"
fi

echo "--- Phase 1.1: Disable ECN (TCP stall fix) ---"
if ecn_status=$(disable_ecn); then
    log_ok "ECN disabled ($ecn_status)"
else
    log_fail "Failed to disable ECN — $ecn_status"
    ERRORS=$((ERRORS + 1))
fi
echo ""

echo "--- Phase 1.2: Disable disk sleep ---"
if pmset -a disksleep 0 >/dev/null 2>&1; then
    val=$(pmset -g | awk '/disksleep/{print $2}')
    if [[ "$val" == "0" ]]; then
        log_ok "Disk sleep disabled (disksleep=0)"
    else
        log_fail "disksleep value unexpected: $val"
        ERRORS=$((ERRORS + 1))
    fi
else
    log_fail "Failed to set disksleep"
    ERRORS=$((ERRORS + 1))
fi
echo ""

echo "--- Phase 1.3: Disable App Nap for Transmission ---"
sudo -u "$REAL_USER" defaults write org.m0k.transmission NSAppSleepDisabled -bool YES
val=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission NSAppSleepDisabled 2>/dev/null || true)
if [[ "$val" == "1" ]]; then
    log_ok "App Nap disabled for Transmission"
else
    log_fail "NSAppSleepDisabled value unexpected: $val"
    ERRORS=$((ERRORS + 1))
fi
echo ""

echo "--- Phase 1.4: Reduce peer limits ---"
sudo -u "$REAL_USER" defaults write org.m0k.transmission PeersTorrent -int 60
sudo -u "$REAL_USER" defaults write org.m0k.transmission PeersTotal -int 200
pt=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission PeersTorrent 2>/dev/null || true)
pp=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission PeersTotal 2>/dev/null || true)
if [[ "$pt" == "60" && "$pp" == "200" ]]; then
    log_ok "Peer limits: per-torrent=60 (default 120), total=200 (default 400)"
else
    log_fail "Peer values unexpected: PeersTorrent=$pt, PeersTotal=$pp"
    ERRORS=$((ERRORS + 1))
fi
echo ""

echo "--- Phase 1.5: Reduce TCP connect timeout ---"
if sysctl net.inet.tcp.keepinit=10000 >/dev/null 2>&1; then
    val=$(sysctl -n net.inet.tcp.keepinit)
    if [[ "$val" == "10000" ]]; then
        log_ok "TCP keepinit=10000ms (default 75000ms)"
    else
        log_fail "keepinit value unexpected: $val"
        ERRORS=$((ERRORS + 1))
    fi
else
    log_fail "Failed to set keepinit"
    ERRORS=$((ERRORS + 1))
fi
echo ""

echo "--- Phase 1.6: Disable uTP, DHT, and UPnP/NAT-PMP ---"
# The most impactful stability fix on 26.x: uTP (UDP) connections die after
# ~2 minutes; DHT and UPnP add connection churn that aggravates the stalls.
sudo -u "$REAL_USER" defaults write org.m0k.transmission UTPGlobal -bool NO
sudo -u "$REAL_USER" defaults write org.m0k.transmission DHTGlobal -bool NO
sudo -u "$REAL_USER" defaults write org.m0k.transmission NatTraversal -bool NO
utp=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission UTPGlobal 2>/dev/null || true)
dht=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission DHTGlobal 2>/dev/null || true)
nat=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission NatTraversal 2>/dev/null || true)
if [[ "$utp" == "0" && "$dht" == "0" && "$nat" == "0" ]]; then
    log_ok "uTP, DHT, and UPnP/NAT-PMP disabled"
else
    log_fail "Values unexpected: UTPGlobal=$utp DHTGlobal=$dht NatTraversal=$nat"
    ERRORS=$((ERRORS + 1))
fi
echo ""

echo "============================================"
if [[ $ERRORS -eq 0 ]]; then
    log_ok "All fixes applied successfully"
    echo ""
    log_info "Temporary fixes (reset on reboot): ECN, disksleep, keepinit"
    log_info "Persistent fixes: App Nap, peer limits, uTP/DHT/UPnP"
    log_info "For a persistent ECN fix, install the LaunchDaemon:"
    log_info "  sudo cp scripts/com.local.disable-ecn.plist /Library/LaunchDaemons/"
    log_info "  sudo launchctl bootstrap system /Library/LaunchDaemons/com.local.disable-ecn.plist"
else
    log_fail "$ERRORS fix(es) failed — check output above"
fi
echo ""
echo "Next: start Transmission and run the enhanced monitor:"
echo "  sudo bash scripts/transmission-enhanced-monitor.sh 3"
echo "============================================"

exit "$ERRORS"
