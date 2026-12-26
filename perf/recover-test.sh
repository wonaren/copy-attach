#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="${APP:-$ROOT/CopyAttach.app}"
LOG="${LOG:-/tmp/copyattach_debug.log}"
NPCUA_PY="$ROOT/scripts/stress/npcua_driver.py"
TESTDIR="/tmp/copyattach-recover-db-$$"
REALDB="$HOME/Library/Application Support/CopyAttach/history.db"
NPCUA_PIP="${NPCUA_PIP:-1}"
PIP_PID=""

npcua() { python3 "$NPCUA_PY" "$@"; }

cleanup() {
    npcua quit >/dev/null 2>&1 || true
    if [ -n "$PIP_PID" ]; then
        kill -TERM "$PIP_PID" 2>/dev/null || true
    fi
    rm -rf "$TESTDIR"
}
trap cleanup EXIT INT TERM

echo "REAL_DB_BEFORE: size=$(stat -f%z "$REALDB") mtime=$(stat -f%m "$REALDB") perms=$(stat -f%p "$REALDB")"
npcua health >/dev/null
if [ "$NPCUA_PIP" = "1" ]; then
    PIP_PID="$(npcua start-pip --run-dir "$TESTDIR/pip")"
fi

mkdir -p "$TESTDIR/data"
chmod 777 "$TESTDIR" "$TESTDIR/data"
sqlite3 "$TESTDIR/data/history.db" "CREATE TABLE seed(x INTEGER);" >/dev/null 2>&1
chmod 444 "$TESTDIR/data/history.db"
chmod 555 "$TESTDIR/data"
echo "TEST_DB_READONLY: perms=$(stat -f%p "$TESTDIR/data/history.db")"

MARK=$(stat -f%z "$LOG" 2>/dev/null || echo 0)
echo "LOG_MARK=$MARK"
echo "=== launch in cua_agent via npcua ==="
PID="$(npcua launch --app "$APP" --data-dir "$TESTDIR/data" --perf --debug-log --preserve-perms)"
echo "cua_agent pid=$PID"

i=0
for i in $(seq 1 20); do
    if tail -c +$((MARK + 1)) "$LOG" | grep -aqE "unusable in this environment|failed to create"; then break; fi
    sleep 1
done
echo "--- phase 1: failure + backoff (waited ${i}s) ---"
tail -c +$((MARK + 1)) "$LOG" | grep -aE "unusable in this environment|failed to create|retry in|failed attempt" | sed "s/.*+0800 //"

sleep 10
echo "--- phase 2: subsequent attempts ---"
tail -c +$((MARK + 1)) "$LOG" | grep -aE "attempt [0-9]+" | sed "s/.*+0800 //"

echo "=== restoring write permission ==="
chmod 777 "$TESTDIR/data"
chmod 666 "$TESTDIR/data/history.db"
echo "TEST_DB_RESTORED: perms=$(stat -f%p "$TESTDIR/data/history.db")"

RECOVERED=0
for i in $(seq 1 90); do
    if tail -c +$((MARK + 1)) "$LOG" | grep -aq "backoff reset"; then RECOVERED=1; break; fi
    sleep 1
done
echo "RECOVERED=$RECOVERED after ${i}s"
echo "--- full init/backoff timeline ---"
tail -c +$((MARK + 1)) "$LOG" | grep -aE "unusable in this environment|failed to create|retry in|failed attempt|backoff reset|starting Rust" | sed "s/.*+0800 //"

if [ "$RECOVERED" = "1" ]; then
    npcua pbcopy "post-recovery-capture-$(date +%s)"
    sleep 2
    echo "db.write after recovery: $(tail -c +$((MARK + 1)) "$LOG" | grep -ac "name=db.write")"
fi

if npcua alive --pid "$PID"; then
    echo "cua_agent app alive: 1"
else
    echo "cua_agent app alive: 0"
fi
npcua quit
echo "REAL_DB_AFTER: size=$(stat -f%z "$REALDB") mtime=$(stat -f%m "$REALDB") perms=$(stat -f%p "$REALDB")"
echo "DONE"
