#!/usr/bin/env bash
# Self-test for the ECN-disable logic shared by com.local.disable-ecn.plist
# and transmission-preflight.sh (Phase 1.1).
#
# The ECN sysctl knobs differ per kernel generation. Three sets are known —
# xnu tags are named rather than macOS releases because the xnu repo publishes
# no tag-to-release mapping; the third set is an observation, not source:
#   ecn_initiate_out + ecn_negotiate_in, no ecn — xnu-11215.1.10 source
#   ecn_initiate_out + ecn (aliases of one variable) — xnu-12377.1.9 source
#   ecn only, ecn_initiate_out removed — seen on macOS 27.0 (26A428)
# Only one kernel can run on the test machine, so `sysctl` is replaced by a
# stub that emulates each knob set.
# MOCK-JUSTIFY: the kernel sysctl table is an OS boundary — no test can make a
# running kernel expose or drop an oid, and writing the real knobs needs root.
#
# Usage: bash scripts/selftest-ecn.sh
# Exit 0 when every case passes, 1 otherwise. No root required.

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
PLIST="$HERE/com.local.disable-ecn.plist"
PREFLIGHT="$HERE/transmission-preflight.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/selftest-ecn.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

STUB_DIR="$WORK/bin"
STATE="$WORK/state"
mkdir -p "$STUB_DIR"

# Stub sysctl(8): the knob table lives in $STATE as "oid value" lines, and
# every invocation appends a line to $STATE.calls so a case cannot pass by
# never reaching sysctl at all.
# Emulates the BSD behaviours the scripts rely on: `-n oid` prints the value,
# an unknown oid prints "sysctl: unknown oid" to stderr and makes the exit
# status 1 even when other arguments succeed, and `oid=value` (with or
# without -w) updates the table. Two failure modes are injectable:
#   STUB_READONLY=1      — the write is refused (root-less kernel write)
#   STUB_IGNORE_WRITES=1 — the write is accepted but the value does not change
# The second one is why both callers must read the knob back after writing.
cat > "$STUB_DIR/sysctl" <<'STUB'
#!/bin/sh
state="$STUB_STATE"
echo "$*" >> "$state.calls"
quiet=0
rc=0
for a in "$@"; do
    case "$a" in
        -n) quiet=1; continue ;;
        -w) continue ;;
    esac
    oid=${a%%=*}
    cur=$(awk -v o="$oid" '$1 == o { print $2 }' "$state")
    if [ -z "$cur" ]; then
        echo "sysctl: unknown oid '$oid'" >&2
        rc=1
        continue
    fi
    case "$a" in
        *=*)
            new=${a#*=}
            if [ "${STUB_READONLY:-0}" = "1" ]; then
                # Real sysctl prints the current value on stdout as well.
                echo "$oid: $cur"
                echo "sysctl: $oid: Operation not permitted" >&2
                rc=1
                continue
            fi
            if [ "${STUB_IGNORE_WRITES:-0}" = "1" ]; then
                echo "$oid: $cur -> $cur"
                continue
            fi
            awk -v o="$oid" -v n="$new" '$1 == o { $2 = n } { print }' "$state" > "$state.tmp"
            mv "$state.tmp" "$state"
            echo "$oid: $cur -> $new"
            ;;
        *)
            if [ "$quiet" = "1" ]; then echo "$cur"; else echo "$oid: $cur"; fi
            ;;
    esac
done
exit "$rc"
STUB
chmod +x "$STUB_DIR/sysctl"

# The plist runs /bin/sh -c "<command>" with an absolute sysctl path. Strip the
# directory so the stub is found via PATH instead: interpolating $STUB_DIR into
# a string that /bin/sh re-parses would word-split on a TMPDIR containing a
# space, and the negative cases would then pass without running anything.
PLIST_CMD=$(plutil -extract ProgramArguments.2 raw -o - "$PLIST")
PLIST_CMD=${PLIST_CMD//\/usr\/sbin\/sysctl/sysctl}
case "$PLIST_CMD" in
    */usr/sbin/sysctl*) printf '[FAIL] absolute sysctl path left in the plist command\n'; exit 1 ;;
esac

# The preflight keeps its logic in disable_ecn(); pull the function out so it
# can run without the script's root check.
PREFLIGHT_FN=$(sed -n '/^disable_ecn() {/,/^}/p' "$PREFLIGHT")

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf '[OK]   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$1"; }

# knobs_zeroed — true when every ECN knob the stub kernel exposes reads 0.
knobs_zeroed() {
    awk '($1 == "net.inet.tcp.ecn" || $1 == "net.inet.tcp.ecn_initiate_out") && $2 != 0 { bad = 1 } END { exit bad }' "$STATE"
}

# stub_ran — true when the case actually invoked the stub. Without this a case
# whose command never runs (a broken substitution, a typo) would "pass" every
# expect-1 assertion for the wrong reason.
stub_ran() {
    [[ -s "$STATE.calls" ]]
}

# check <arm> <label> <exit code> <expected exit> <output file>
check() {
    local arm=$1 label=$2 rc=$3 expect=$4 out=$5
    if [[ $rc -ne $expect ]]; then
        fail "$arm $label (exit $rc, expected $expect); output: $(tr '\n' ' ' < "$out")"
    elif ! stub_ran; then
        fail "$arm $label (exit $rc as expected, but sysctl was never called)"
    elif [[ $expect -eq 0 ]] && ! knobs_zeroed; then
        fail "$arm $label (exit 0 but a knob is still non-zero: $(tr '\n' ' ' < "$STATE"))"
    else
        pass "$arm $label (exit $rc, reported: $(tr '\n' ' ' < "$out"))"
    fi
}

# run_case <label> <expected exit> <knob table...>
run_case() {
    local label=$1 expect=$2 rc
    shift 2

    # plist command
    printf '%s\n' "$@" | tr ' ' '\n' | sed 's/=/ /' > "$STATE"
    : > "$STATE.calls"
    rc=0
    STUB_STATE="$STATE" STUB_READONLY="${STUB_READONLY:-0}" \
        STUB_IGNORE_WRITES="${STUB_IGNORE_WRITES:-0}" PATH="$STUB_DIR:$PATH" \
        /bin/sh -c "$PLIST_CMD" >"$WORK/plist.out" 2>&1 || rc=$?
    check "plist    " "$label" "$rc" "$expect" "$WORK/plist.out"

    # preflight function
    printf '%s\n' "$@" | tr ' ' '\n' | sed 's/=/ /' > "$STATE"
    : > "$STATE.calls"
    rc=0
    STUB_STATE="$STATE" STUB_READONLY="${STUB_READONLY:-0}" \
        STUB_IGNORE_WRITES="${STUB_IGNORE_WRITES:-0}" PATH="$STUB_DIR:$PATH" \
        bash -c "set -euo pipefail; $PREFLIGHT_FN; disable_ecn" \
        >"$WORK/preflight.out" 2>&1 || rc=$?
    check "preflight" "$label" "$rc" "$expect" "$WORK/preflight.out"
}

if [[ -z "$PREFLIGHT_FN" ]]; then
    fail "disable_ecn() not found in $PREFLIGHT"
    exit 1
fi

echo "=== ECN self-test (stub sysctl, no root) ==="
run_case "initiate_out + negotiate_in (xnu-11215.1.10)" 0 \
    "net.inet.tcp.ecn_initiate_out=2 net.inet.tcp.ecn_negotiate_in=2"
run_case "initiate_out + ecn (xnu-12377.1.9)" 0 \
    "net.inet.tcp.ecn_initiate_out=2 net.inet.tcp.ecn=1"
run_case "ecn only (macOS 27.0)" 0 \
    "net.inet.tcp.ecn=1"
run_case "no ECN knobs at all" 1 \
    "net.inet.tcp.keepinit=75000"

STUB_READONLY=1 run_case "knobs exist but writes fail" 1 \
    "net.inet.tcp.ecn=1"

# A write can be accepted and still not take effect; only a read-back catches
# it. Both callers must fail here — this is the case that keeps them aligned.
STUB_IGNORE_WRITES=1 run_case "write accepted but value unchanged" 1 \
    "net.inet.tcp.ecn=1"

echo "=== $PASS passed, $FAIL failed ==="
[[ $FAIL -eq 0 ]]
