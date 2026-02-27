#!/usr/bin/env bash
# Transmission 4.1.1 preflight fixes for macOS Tahoe 26.4
# Addresses: ECN drops, disk sleep, App Nap, aggressive peers, TCP connect timeout
# Run with: sudo bash /tmp/transmission-preflight.sh

set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log_ok()   { printf "${GREEN}[OK]${NC}   %s\n" "$1"; }
log_warn() { printf "${YELLOW}[WARN]${NC} %s\n" "$1"; }
log_fail() { printf "${RED}[FAIL]${NC} %s\n" "$1"; }
log_info() { printf "       %s\n" "$1"; }

ERRORS=0

echo "============================================"
echo " Transmission Preflight — macOS Tahoe Fixes"
echo "============================================"
echo ""

# --- Pre-checks ---
if pgrep -x Transmission >/dev/null 2>&1; then
    log_warn "Transmission is running. Quit it first for settings to take effect."
    echo ""
fi

if ! mount | grep -q WDBLACK; then
    log_warn "External SSD (WDBLACK) is not mounted"
fi

echo "--- Phase 1.1: Disable ECN (main download fix) ---"
if sysctl -w net.inet.tcp.ecn_initiate_out=0 >/dev/null 2>&1 && \
   sysctl -w net.inet.tcp.ecn=0 >/dev/null 2>&1; then
    # Verify
    val_out=$(sysctl -n net.inet.tcp.ecn_initiate_out)
    val_ecn=$(sysctl -n net.inet.tcp.ecn)
    if [[ "$val_out" == "0" && "$val_ecn" == "0" ]]; then
        log_ok "ECN disabled (ecn_initiate_out=0, ecn=0)"
    else
        log_fail "ECN values unexpected: ecn_initiate_out=$val_out, ecn=$val_ecn"
        ((ERRORS++))
    fi
else
    log_fail "Failed to set ECN sysctls (need sudo?)"
    ((ERRORS++))
fi
echo ""

echo "--- Phase 1.2: Disable disk sleep ---"
if pmset -a disksleep 0 >/dev/null 2>&1; then
    val=$(pmset -g | awk '/disksleep/{print $2}')
    if [[ "$val" == "0" ]]; then
        log_ok "Disk sleep disabled (disksleep=0)"
    else
        log_fail "disksleep value unexpected: $val"
        ((ERRORS++))
    fi
else
    log_fail "Failed to set disksleep (need sudo?)"
    ((ERRORS++))
fi
echo ""

echo "--- Phase 1.3: Disable App Nap for Transmission ---"
REAL_USER="${SUDO_USER:-$USER}"
sudo -u "$REAL_USER" defaults write org.m0k.transmission NSAppSleepDisabled -bool YES
val=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission NSAppSleepDisabled 2>/dev/null)
if [[ "$val" == "1" ]]; then
    log_ok "App Nap disabled for Transmission"
else
    log_fail "NSAppSleepDisabled value unexpected: $val"
    ((ERRORS++))
fi
echo ""

echo "--- Phase 1.4: Reduce peer limits ---"
sudo -u "$REAL_USER" defaults write org.m0k.transmission PeersTorrent -int 60
sudo -u "$REAL_USER" defaults write org.m0k.transmission PeersTotal -int 200
pt=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission PeersTorrent 2>/dev/null)
pp=$(sudo -u "$REAL_USER" defaults read org.m0k.transmission PeersTotal 2>/dev/null)
if [[ "$pt" == "60" && "$pp" == "200" ]]; then
    log_ok "Peer limits: per-torrent=60 (was 120), total=200 (was 400)"
else
    log_fail "Peer values unexpected: PeersTorrent=$pt, PeersTotal=$pp"
    ((ERRORS++))
fi
echo ""

echo "--- Phase 1.5: Reduce TCP connect timeout ---"
if sysctl -w net.inet.tcp.keepinit=10000 >/dev/null 2>&1; then
    val=$(sysctl -n net.inet.tcp.keepinit)
    if [[ "$val" == "10000" ]]; then
        log_ok "TCP keepinit=10000ms (was 75000ms)"
    else
        log_fail "keepinit value unexpected: $val"
        ((ERRORS++))
    fi
else
    log_fail "Failed to set keepinit (need sudo?)"
    ((ERRORS++))
fi
echo ""

# --- Create samples directory ---
mkdir -p /tmp/transmission-samples

echo "============================================"
if [[ $ERRORS -eq 0 ]]; then
    log_ok "All fixes applied successfully"
    echo ""
    log_info "Temporary fixes (reset on reboot): ECN, disksleep, keepinit"
    log_info "Persistent fixes: App Nap, peer limits"
    log_info "For persistent ECN fix, install the LaunchDaemon:"
    log_info "  sudo cp /tmp/com.local.disable-ecn.plist /Library/LaunchDaemons/"
    log_info "  sudo launchctl load /Library/LaunchDaemons/com.local.disable-ecn.plist"
else
    log_fail "$ERRORS fix(es) failed — check output above"
fi
echo ""
echo "Next: start Transmission and run the enhanced monitor:"
echo "  sudo bash /tmp/transmission-enhanced-monitor.sh 3"
echo "============================================"

exit $ERRORS
