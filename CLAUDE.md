# Transmission Tahoe Fix

Shell scripts fixing Transmission 4.1.1 issues on macOS Tahoe 26.x.

## Structure
- `scripts/` — bash scripts (preflight, monitor, safe-quit, LaunchDaemon plist)
- `patches/` — C++ patch for upstream Transmission (PR #8632)
- `docs/` — additional documentation

## Conventions
- Scripts: bash, `set -euo pipefail`, colored output with `[OK]`/`[WARN]`/`[FAIL]`
- Comments in code: English
- All scripts must pass `bash -n` syntax check
- `lsof` on macOS requires `-a` flag to AND filters (e.g., `-a -i -p PID`)
- External SSD: APFS synthesized disk ≠ physical disk (use `diskutil apfs list` to find physical)
- `defaults write` under sudo: always use `sudo -u "$SUDO_USER"` for user prefs

## Key context
- PR #8632 on transmission/transmission (fork: talkstream)
- All `defaults write org.m0k.transmission` settings are persistent across reboots
- sysctl/pmset settings reset on reboot — need LaunchDaemon or preflight script
