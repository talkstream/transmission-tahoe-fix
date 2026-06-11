#!/usr/bin/env bash
# Transmission preflight fixes for macOS Tahoe 26.x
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

ERRORS=0

echo "============================================"
echo " Transmission Preflight — macOS Tahoe Fixes"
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
if sysctl net.inet.tcp.ecn_initiate_out=0 >/dev/null 2>&1 && \
   sysctl net.inet.tcp.ecn=0 >/dev/null 2>&1; then
    # Verify
    val_out=$(sysctl -n net.inet.tcp.ecn_initiate_out)
    val_ecn=$(sysctl -n net.inet.tcp.ecn)
    if [[ "$val_out" == "0" && "$val_ecn" == "0" ]]; then
        log_ok "ECN disabled (ecn_initiate_out=0, ecn=0)"
    else
        log_fail "ECN values unexpected: ecn_initiate_out=$val_out, ecn=$val_ecn"
        ERRORS=$((ERRORS + 1))
    fi
else
    log_fail "Failed to set ECN sysctls"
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
# The most impactful stability fix on Tahoe: uTP (UDP) connections die after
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
