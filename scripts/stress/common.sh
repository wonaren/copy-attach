#!/bin/bash
set -euo pipefail

STRESS_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP="${APP:-$STRESS_ROOT/CopyAttach.app}"
BIN="$APP/Contents/MacOS/CopyAttach"
REAL_SUPPORT="$HOME/Library/Application Support/CopyAttach"
REAL_DB="$REAL_SUPPORT/history.db"
BACKUP_DIR="$REAL_SUPPORT/backups"
RUN_ID="${RUN_ID:-$(date +%Y%m%d_%H%M%S)}"
RUN_DIR="${RUN_DIR:-/tmp/copyattach-stress/$RUN_ID}"
SCRATCH_DATA="$RUN_DIR/data"
REPORT="$RUN_DIR/report.md"
LOG="${LOG:-/tmp/copyattach_debug.log}"
NPCUA_PY="$STRESS_ROOT/scripts/stress/npcua_driver.py"
NPCUA_PIP="${NPCUA_PIP:-1}"

FAILED=0
ISOLATED_PID=""
PIP_PID=""

mkdir -p "$RUN_DIR" "$SCRATCH_DATA"
chmod 777 "$RUN_DIR" "$SCRATCH_DATA" 2>/dev/null || true

log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$REPORT"; }
h1()   { printf '\n=== %s ===\n\n' "$*" | tee -a "$REPORT"; }
warn() { printf '[%s] WARN: %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$REPORT"; }
fail() { printf '[%s] FAIL: %s\n' "$(date '+%H:%M:%S')" "$*" | tee -a "$REPORT"; FAILED=1; }

npcua() { python3 "$NPCUA_PY" "$@"; }

summary() {
    echo
    if [ "$FAILED" -eq 0 ]; then
        log "全部通过"
    else
        log "存在失败项，见 $REPORT"
    fi
    exit "$FAILED"
}

report_header() {
    {
        echo "# CopyAttach Stress Report"
        echo
        echo "- Run: $RUN_ID"
        echo "- Verification nonce: ${COPYATTACH_VERIFY_NONCE:-unbound}"
        echo "- Verification feature: ${COPYATTACH_VERIFY_FEATURE:-scope}"
        echo "- Verification rounds: ${COPYATTACH_VERIFY_ROUNDS:-unbound}"
        echo "- Generated: $(date '+%Y-%m-%d %H:%M:%S %z')"
        echo "- Platform: $(sw_vers -productName) $(sw_vers -productVersion) ($(uname -m))"
        echo "- Commit: $(git -C "$STRESS_ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
        echo "- Version: $(sed -n 's/^version = "\([^"]*\)".*/\1/p' "$STRESS_ROOT/Cargo.toml" | head -1)"
        echo
    } > "$REPORT"
}

ensure_npcua_ready() {
    npcua ensure >>"$REPORT" 2>&1 || { fail "npcua daemon 不可用或未就绪（需打开弹窗/启动隔离 App 的实机测试须在 cua_agent 副会话运行；先尝试 python3 scripts/stress/npcua_driver.py ensure，若冷启动或锁屏请在 /Users/wonaren/XCCCC/vs/npcua-rs 执行 ./target/release/npcua --config config/local.json session up）"; return 1; }
    if [ "${NPCUA_PIP:-1}" = "1" ] && [ -z "${PIP_PID:-}" ]; then
        PIP_PID="$(npcua start-pip --run-dir "$RUN_DIR/pip")" || { fail "npcua-pip 启动失败"; return 1; }
        log "npcua-pip 已启动（pid=${PIP_PID}）"
    fi
}

cleanup_all() {
    if [ -n "${ISOLATED_PID:-}" ]; then
        npcua quit >/dev/null 2>&1 || true
        ISOLATED_PID=""
    fi
    if [ -n "${PIP_PID:-}" ]; then
        kill -TERM "$PIP_PID" 2>/dev/null || true
        PIP_PID=""
    fi
}

sql_scalar() {
    local db="$1" query="$2"
    sqlite3 "$db" "$query" 2>/dev/null || echo "ERR"
}

db_count() {
    sql_scalar "$1" "SELECT COUNT(*) FROM clipboard_history;"
}

checked_backup() {
    local src="$1" target="$2" expected actual
    if [ ! -f "$src" ] || [ -e "$target" ] || [ -L "$target" ]; then
        fail "备份源不存在或目标已存在：$src → $target"
        return 1
    fi
    if ! expected="$(db_count "$src")" || ! [[ "$expected" =~ ^[0-9]+$ ]]; then
        fail "无法读取源库行数：$src"
        return 1
    fi
    if ! sqlite3 -readonly "$src" ".backup '$target'"; then
        fail "SQLite 备份失败：$target"
        return 1
    fi
    if ! actual="$(db_count "$target")" || [ "$expected" != "$actual" ]; then
        fail "备份行数核对失败：$expected → $actual"
        return 1
    fi
    log "备份核对通过：${target}（$actual 行）"
}

backup_real_db() {
    BACKUP_PATH=""
    local target="$BACKUP_DIR/stress_before_${RUN_ID}.db"
    mkdir -p "$BACKUP_DIR" || return 1
    checked_backup "$REAL_DB" "$target" || return 1
    BACKUP_PATH="$target"
}

copy_db_into_scratch() {
    local src="$1" target="$SCRATCH_DATA/history.db"
    if [ "$src" -ef "$target" ] || [ "$REAL_DB" -ef "$target" ]; then
        fail "隔离库路径指向源库或真实库，拒绝覆盖"
        return 1
    fi
    rm -f "$target" "$target-wal" "$target-shm" || return 1
    checked_backup "$src" "$target"
    chmod 666 "$target" 2>/dev/null || true
}

log_size() {
    if [ -f "$LOG" ]; then wc -c < "$LOG" | tr -d ' '; else echo 0; fi
}

wait_log_line() {
    local offset="$1" pattern="$2" timeout="${3:-30}"
    local deadline=$((SECONDS + timeout))
    while [ "$SECONDS" -lt "$deadline" ]; do
        if tail -c +$((offset + 1)) "$LOG" 2>/dev/null | grep -q "$pattern"; then
            return 0
        fi
        sleep 0.2
    done
    return 1
}

launch_isolated() {
    ensure_npcua_ready || return 1
    LAUNCH_LOG_OFFSET="$(log_size)"
    if ! ISOLATED_PID="$(npcua launch --app "$APP" --data-dir "$SCRATCH_DATA" --perf "$@")"; then
        fail "cua_agent 隔离实例启动失败"
        ISOLATED_PID=""
        return 1
    fi
    if [ -z "$ISOLATED_PID" ]; then
        fail "cua_agent 隔离实例未返回 PID"
        return 1
    fi
    log "cua_agent 隔离实例已启动：pid=${ISOLATED_PID}，数据目录=$SCRATCH_DATA"
    sleep 1.0
}

wait_migration_if_needed() {
    local db="$SCRATCH_DATA/history.db"
    local deadline=$((SECONDS + 45))
    while [ "$SECONDS" -lt "$deadline" ]; do
        local uv
        uv="$(sql_scalar "$db" 'PRAGMA user_version;')"
        if [[ "$uv" =~ ^[0-9]+$ ]] && [ "$uv" -ge 4 ]; then
            return 0
        fi
        sleep 0.25
    done
    warn "等待元数据迁移超时（user_version=$(sql_scalar "$db" 'PRAGMA user_version;')）"
}

quit_isolated() {
    [ -n "${ISOLATED_PID:-}" ] || return 0
    local old_pid="$ISOLATED_PID"
    npcua quit >/dev/null 2>&1 || true
    log "cua_agent 隔离实例已退出：pid=$old_pid"
    ISOLATED_PID=""
}

agent_pbcopy() {
    npcua pbcopy "$1"
}

agent_pbcopy_batch() {
    npcua pbcopy-batch "$@"
}

agent_toggle_popup() {
    npcua toggle-popup --app "$APP"
}

agent_alive() {
    npcua alive --pid "$1"
}

agent_kill_hard() {
    npcua kill-hard --pid "$1"
}

vmmap_writable() {
    local pid="$1"
    npcua vmmap --pid "$pid"
}

mem_checkpoint() {
    local label="$1" pid="${2:-$ISOLATED_PID}"
    [ -n "$pid" ] || return 0
    {
        echo "### $label"
        echo '```'
        vmmap_writable "$pid"
        echo '```'
    } >> "$REPORT"
}

app_threshold() {
    local value
    value="$(defaults read cc.wonaren.copyattach CleanupThreshold 2>/dev/null || echo 3000)"
    case "$value" in ''|*[!0-9]*) echo 3000 ;; *) echo "$value" ;; esac
}

run_invariants() {
    local db="$1" mode="${2:-rest}"
    python3 "$STRESS_ROOT/scripts/stress/invariants.py" \
        --db "$db" --threshold "$(app_threshold)" --mode "$mode" \
        --report "$REPORT"
}
