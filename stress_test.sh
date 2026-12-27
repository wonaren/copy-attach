#!/bin/bash
set -euo pipefail

COUNT=${COUNT:-10000}
TEXT_RATIO=${TEXT_RATIO:-0.6}
SEED=${SEED:-42}
THRESHOLD=10000
NPCUA_PIP=${NPCUA_PIP:-0}

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP="${APP:-$PROJECT_DIR/CopyAttach.app}"
NPCUA_PY="$PROJECT_DIR/scripts/stress/npcua_driver.py"
DB_PATH="${HOME}/Library/Application Support/CopyAttach/history.db"
STRESS_DB="/tmp/copyattach_stress.db"
WORK_DIR="/tmp/copyattach-stress-legacy-$$"
DATA_DIR="$WORK_DIR/data"
REPORT="/tmp/copyattach_stress_report.md"
PIP_PID=""

npcua() { python3 "$NPCUA_PY" "$@"; }
log()   { echo "[$(date '+%H:%M:%S')] $*" | tee -a "$REPORT"; }
h1()    { echo; echo "══════════════════════════════════════════════════════════════"; echo "  $*"; echo; }

cleanup() {
    log "清理 cua_agent 隔离实例..."
    npcua quit >/dev/null 2>&1 || true
    if [ -n "$PIP_PID" ]; then
        kill -TERM "$PIP_PID" 2>/dev/null || true
        PIP_PID=""
    fi
    rm -rf "$WORK_DIR"
}

trap cleanup EXIT INT TERM

cat > "$REPORT" <<'HEADER'
# CopyAttach Stress Test Report (cua_agent isolated via npcua)
HEADER
echo "Generated: $(date)" >> "$REPORT"
echo "Platform: $(sw_vers -productName) $(sw_vers -productVersion) ($(uname -m))" >> "$REPORT"
echo "" >> "$REPORT"

MODE="${1:-}"

h1 "Phase 1: Build stress-gen CLI"
cd "$PROJECT_DIR"
log "Building stress-gen (cargo build --features stress-test)..."
cargo build --release --features stress-test 2>&1 | tail -5
log "Build complete"

if [ "$MODE" = "--measure-only" ]; then
    log "跳过数据生成（--measure-only）"
else
    h1 "Phase 2: Generate test data"
    rm -f "$STRESS_DB"
    log "运行 stress-gen (${COUNT} 条, 文本 ${TEXT_RATIO})..."
    cargo run --release --bin stress-gen --features stress-test -- \
        --count "$COUNT" --text-ratio "$TEXT_RATIO" --seed "$SEED" \
        --db-path "$STRESS_DB" --threshold "$THRESHOLD" --report 2>&1 | tee -a "$REPORT"
    log "数据生成完成"
fi

if [ "$MODE" = "--generate-only" ]; then
    log "跳过指标采集（--generate-only）"
    echo "Test data generated at: ${STRESS_DB}" >> "$REPORT"
    trap '' EXIT
    exit 0
fi

SRC_DB="$STRESS_DB"
if [ "$MODE" = "--measure-only" ]; then
    SRC_DB="$DB_PATH"
    log "使用现有库只读备份到隔离目录：${SRC_DB}"
fi

h1 "Phase 3: Stage isolated database (never touches real DB)"
mkdir -p "$DATA_DIR"
chmod 777 "$WORK_DIR" "$DATA_DIR"
TARGET_DB="$DATA_DIR/history.db"
EXPECTED_ROWS="$(sqlite3 "$SRC_DB" "select count(*) from clipboard_history;")"
sqlite3 -readonly "$SRC_DB" ".backup '$TARGET_DB'"
ACTUAL_ROWS="$(sqlite3 "$TARGET_DB" "select count(*) from clipboard_history;")"
if [ "$EXPECTED_ROWS" != "$ACTUAL_ROWS" ]; then
    log "隔离库备份行数不一致：$EXPECTED_ROWS -> $ACTUAL_ROWS"
    exit 1
fi
chmod 666 "$TARGET_DB"
DB_SIZE=$(stat -f%z "$TARGET_DB" 2>/dev/null || stat -c%s "$TARGET_DB" 2>/dev/null)
log "隔离库就绪：$TARGET_DB（${ACTUAL_ROWS} 行，$(echo "scale=2; $DB_SIZE/1048576" | bc) MB）"
echo "DB Size: $(echo "scale=2; $DB_SIZE/1048576" | bc) MB" >> "$REPORT"

h1 "Phase 4: Launch isolated app in cua_agent via npcua"
npcua health >>"$REPORT" 2>&1
if [ "$NPCUA_PIP" = "1" ]; then
    PIP_PID="$(npcua start-pip --run-dir "$WORK_DIR/pip")"
    log "npcua-pip 已启动（pid=${PIP_PID}）"
fi
PID="$(npcua launch --app "$APP" --data-dir "$DATA_DIR" --perf)"
sleep 4
log "cua_agent PID: ${PID}"

h1 "Phase 5: Memory & process metrics (cua_agent)"
{
    echo "=== vmmap (Writable regions) ==="
    npcua vmmap --pid "$PID"
    echo ""
    echo "=== proc-stats ==="
    npcua proc-stats --pid "$PID"
    echo ""
} | tee -a "$REPORT"

h1 "Phase 6: Cold-start timing measurement (cua_agent)"
npcua quit
sleep 1
START_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
PID="$(npcua launch --app "$APP" --data-dir "$DATA_DIR" --perf)"
END_MS="$(python3 -c 'import time; print(int(time.time()*1000))')"
STARTUP_MS=$((END_MS - START_MS))
log "冷启动时间（含 npcua 启动探测）: ${STARTUP_MS} ms（pid=${PID}）"
echo "Cold start: ${STARTUP_MS} ms" >> "$REPORT"
sleep 3
{
    echo "=== post cold-start vmmap ==="
    npcua vmmap --pid "$PID"
    npcua proc-stats --pid "$PID"
} | tee -a "$REPORT"

h1 "Phase 7: Summary"
cat "$REPORT"
echo ""
echo "══════════════════════════════════════════════════════════════"
echo "  完成！报告保存至: ${REPORT}"
echo "  主用户 CopyAttach、真实库与剪贴板均未受干扰"
echo "══════════════════════════════════════════════════════════════"
