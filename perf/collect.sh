#!/bin/bash
# CopyAttach perf-session collector (cua_agent via npcua, zero main-user interference).
#
# Usage:
#   perf/collect.sh launch                 # start isolated app in cua_agent with tracing on
#   perf/collect.sh quit                   # stop cua_agent app
#   perf/collect.sh begin                  # print session start wall-ms
#   perf/collect.sh analyze [start_ms]     # run the analyzer over the window
#   perf/collect.sh toggle                 # open/close popup in cua_agent via real reopen path
#   perf/collect.sh smoke [n]              # toggle the popup n times in cua_agent (default 5)
#
# Environment:
#   APP                  path to the .app (default ./CopyAttach.app)
#   LOG                  trace log path (default /tmp/copyattach_debug.log)
#   COPYATTACH_DATA_DIR  isolated data dir under /tmp (default /tmp/copyattach-perf/data)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${APP:-$ROOT/CopyAttach.app}"
LOG="${LOG:-/tmp/copyattach_debug.log}"
BIN="$APP/Contents/MacOS/CopyAttach"
NPCUA_PY="$ROOT/scripts/stress/npcua_driver.py"

npcua() { python3 "$NPCUA_PY" "$@"; }
wall_ms() { python3 -c "import time;print(int(time.time()*1000))"; }

wait_for_verdict() {
    local want_pid="$1"
    local deadline=$(( $(date +%s) + 25 ))
    while [ "$(date +%s)" -lt "$deadline" ]; do
        local rec
        rec=$(grep -a "pid=$want_pid " "$LOG" 2>/dev/null | grep "name=verdict" | tail -1 || true)
        if [ -n "$rec" ]; then
            echo "self-check record (pid=$want_pid): $rec"
            if echo "$rec" | grep -q "val=1"; then
                echo "instrument self-check: PASS"
                return 0
            fi
            echo "instrument self-check: FAIL" >&2
            return 3
        fi
        sleep 0.25
    done
    echo "timed out waiting for self-check verdict from pid=$want_pid" >&2
    return 4
}

cmd_launch() {
    [ -x "$BIN" ] || { echo "missing binary: $BIN" >&2; exit 1; }
    local data_dir="${COPYATTACH_DATA_DIR:-/tmp/copyattach-perf/data}"
    mkdir -p "$data_dir"
    chmod 777 "$(dirname "$data_dir")" "$data_dir" 2>/dev/null || true
    npcua ensure >/dev/null
    local pid
    pid="$(npcua launch --app "$APP" --data-dir "$data_dir" --perf)"
    if [ -z "$pid" ]; then
        echo "process did not start in cua_agent" >&2
        exit 5
    fi
    echo "launched cua_agent pid $pid (data_dir=$data_dir)"
    wait_for_verdict "$pid"
}

cmd_quit() {
    npcua quit
    echo "stopped cua_agent instance"
}

cmd_begin() { echo "$(wall_ms)"; }

cmd_toggle() {
    npcua toggle-popup --app "$APP"
}

cmd_smoke() {
    local n="${1:-5}"
    local i=0
    while [ "$i" -lt "$n" ]; do
        npcua toggle-popup --app "$APP"
        sleep 1.2
        i=$((i + 1))
    done
    echo "completed $n popup toggles in cua_agent"
}

cmd_analyze() {
    local start="${1:-0}"
    local byte="${2:-0}"
    python3 "$ROOT/perf/analyze.py" "$LOG" --session-start "$start" --session-byte "$byte"
}

case "${1:-}" in
    launch) cmd_launch ;;
    quit) cmd_quit ;;
    begin) cmd_begin ;;
    toggle) cmd_toggle ;;
    smoke) shift; cmd_smoke "$@" ;;
    analyze) shift; cmd_analyze "$@" ;;
    *) sed -n "2,17p" "$0"; exit 1 ;;
esac
