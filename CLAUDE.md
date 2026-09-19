# Transmission macOS Fix

Shell scripts and patches fixing Transmission 4.1.x issues on macOS 27.x and Tahoe 26.x. The repo name keeps "tahoe" (existing links); the content tracks current macOS.

## Structure
- `scripts/` — bash scripts (preflight, monitor, safe-quit, LaunchDaemon plist)
- `patches/` — C++ patches for upstream Transmission (0001 = PR #8632 against main, 0002 = backport to 4.1.2)

## Conventions
- Scripts: bash, colored output with `[OK]`/`[WARN]`/`[FAIL]`
- Error handling: `set -euo pipefail` for one-shot scripts (preflight, create-pr); the monitor and safe-quit intentionally use `set -uo pipefail` WITHOUT `-e` — non-zero exits from pgrep/lsof/osascript are expected states their loops must survive, not fatal errors
- Comments in code: English
- All scripts must pass `bash -n` and `shellcheck -S style` with zero findings
- ECN knob sets per kernel are documented in the README; name them by xnu tag, not by macOS release (no tag-to-release mapping is published). The plist command and `disable_ecn()` must agree on which knobs to set and on the exit status, and `bash scripts/selftest-ecn.sh` must pass after any change to either. Two coupling constraints the selftest enforces: it extracts the function by `sed -n '/^disable_ecn() {/,/^}/p'`, so keep that signature at column 0; it runs the plist command via `PATH`, so keep `sysctl` calls in it absolute and every other path out
- Target stock macOS: /bin/bash 3.2 only; no `timeout`/`gtimeout` command exists (use the watchdog pattern in safe-quit); BSD userland (sed/awk/sort/date)
- `lsof` on macOS requires `-a` flag to AND filters (e.g., `-a -i -p PID`); connected UDP sockets show `local->remote`, listeners show `*:*` — count peers via `grep -- '->' | grep -vc -- '->\*:\*'`
- `spindump` writes via `-o <path>` (needs root); `sample` uses `-file <path>`
- External SSD: APFS synthesized disk ≠ physical disk (use `diskutil apfs list` to find physical)
- `defaults write` under sudo: always use `sudo -u "$SUDO_USER"` for user prefs; refuse to run if `SUDO_USER` is empty or root
- C++ patches: format with clang-format-20 (upstream pins it; other versions reformat the whole tree); compile gate = `cmake --build build --target transmission`

## Key context
- PR #8632 on transmission/transmission (fork: talkstream, branch fix/quit-hang-timeout)
- On the patch timeout path the session and the promise are intentionally leaked — freeing either would be a use-after-free while the session thread is stuck in a kernel call
- All `defaults write org.m0k.transmission` settings are persistent across reboots
- sysctl/pmset settings reset on reboot — need the LaunchDaemon (ECN) or re-running the preflight
