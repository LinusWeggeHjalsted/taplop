#!/usr/bin/env bash
# Pipe a console-channel script into the native exe - with the one-shot
# drive rules from AGENTS -> Running the Game baked in, so the documented
# traps are structural instead of prose:
#
#   - REBUILD FIRST (`zig build`): the recorded trap is driving a stale
#     exe after test-only edits (the suite rebuilds only the test
#     binary; a drive then "verifies" code the exe does not contain).
#     zig build is content-hash-authoritative, so no mtime assert is
#     added on top - a touched-but-unchanged file would false-positive
#     it while the rebuild itself already guarantees freshness.
#   - SCRATCH data dir, fresh per run: a drive writes REAL FILES into
#     its data dir, and the author's personal dir lives at the default
#     path - never drive there. --data-dir reuses a dir across runs
#     (multi-step flows that need the previous run's saves).
#   - `quit` auto-appended when the script lacks it, so the exe always
#     exits - check the propagated exit code (a popup-triggering drive
#     must still EXIT).
#   - timeout hang guard (a hung boot tells you nothing by itself - the
#     script warns about a live instance, the documented window-init
#     hang cause).
#
# Usage: scripts/drive.sh [--timeout N] [--data-dir DIR] '<commands>'
#   The commands are one argument; literal newlines work:
#     scripts/drive.sh 'report ui
#                      click_action new_game
#                      wait idle
#                      dump history.current_state.screen'
#   Prefer click_action over carried coordinates (the semantic verb -
#   see DONE.md, "the console channel's semantic click verb").
#
# Output: the game's console channel lands on stdout; diagnostics land
# on stderr. Exit code is the game's (124 = the timeout killed a hung
# run; 1 = the rebuild failed).

set -u

timeout_seconds=60
data_dir=""
while [ $# -gt 0 ]; do
    case "$1" in
        --timeout) timeout_seconds="$2"; shift 2 ;;
        --data-dir) data_dir="$2"; shift 2 ;;
        --*) printf 'drive.sh: unknown option %s\n' "$1" >&2; exit 2 ;;
        *) break ;;
    esac
done
if [ $# -ne 1 ]; then
    printf 'usage: scripts/drive.sh [--timeout N] [--data-dir DIR] <commands>\n' >&2
    exit 2
fi

# The documented hang cause #1: a live instance's render loop can make a
# second instance's window init hang indefinitely. Advisory, not a gate -
# the timeout below is the hard guard.
if pgrep -x taplop >/dev/null 2>&1; then
    printf 'drive.sh: WARNING - a taplop instance is already running; close it first (a second instance can hang in window init)\n' >&2
fi

# The whole point of the wrapper: never drive a stale exe.
zig build || exit 1

# Scratch dir: fresh per run unless --data-dir reuses one.
if [ -z "$data_dir" ]; then
    data_dir="$(mktemp -d /tmp/taplop-drive-XXXXXX)" || exit 1
    printf 'drive.sh: scratch data dir: %s\n' "$data_dir" >&2
fi

# Auto-append quit so the exe always exits (only when the script does not
# end with it; an extra appended quit after one is harmless - the game
# exits at the first).
script="$1"
case "$script" in
    *quit) ;;
    *) script="$script
quit" ;;
esac

printf '%s\n' "$script" | timeout "$timeout_seconds" ./zig-out/bin/taplop --data-dir "$data_dir"
status=$?
if [ "$status" -eq 124 ]; then
    printf 'drive.sh: TIMEOUT after %ss - the run hung (popup without quit? stuck wait? live instance?)\n' "$timeout_seconds" >&2
fi
exit "$status"
