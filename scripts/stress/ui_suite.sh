#!/bin/bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

DB=""
ROUNDS="${COPYATTACH_VERIFY_ROUNDS:-8}"
SCENARIO="${COPYATTACH_VERIFY_SCENARIO:-all}"

while [ $# -gt 0 ]; do
    case "$1" in
        --db) DB="$2"; shift 2 ;;
        --rounds) ROUNDS="$2"; shift 2 ;;
        --scenario) SCENARIO="$2"; shift 2 ;;
        --pip) NPCUA_PIP=1; shift ;;
        --no-pip) NPCUA_PIP=0; shift ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done

trap cleanup_all EXIT INT TERM
report_header
RUN_START_EPOCH="$(date +%s)"

ensure_npcua_ready || summary

if [ -z "$DB" ]; then
    DB="$RUN_DIR/dataset.db"
    cargo build --release --features stress-test --bin stress-gen >>"$REPORT" 2>&1
    "$STRESS_ROOT/target/release/stress-gen" --count 300 --text-ratio 0.5 --seed 11 \
        --db-path "$DB" --threshold "$(app_threshold)" --report >>"$REPORT" 2>&1
fi

copy_db_into_scratch "$DB"
DBF="$SCRATCH_DATA/history.db"

launch_isolated || summary
PID="$ISOLATED_PID"
wait_migration_if_needed

popup_id() { npcua popup-id 2>/dev/null || true; }
preview_open() { npcua preview-id 2>/dev/null || true; }

ensure_open() {
    WID="$(npcua open-popup --app "$APP" 2>&1)" || { fail "弹窗未打开：$WID"; WID=""; return 1; }
    [ -n "$WID" ] || { fail "弹窗 window_id 缺失"; return 1; }
}

ensure_closed() {
    npcua close-popup >/dev/null 2>&1
}

ax_json() {
    npcua ax --pid "$PID" 2>/dev/null
}

npcua_action() {
    local label="$1"; shift
    local out rc
    set +e
    out="$("$@" 2>&1)"
    rc=$?
    set -e
    if [ "$rc" -ne 0 ]; then
        fail "$label 调用失败 rc=$rc: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
        return 1
    fi
    return 0
}

hotkey() { npcua_action "hotkey $1" npcua hotkey "$1"; }
press() { npcua_action "press $1" npcua key "$1"; }

db_count_live() {
    sql_scalar "$DBF" "SELECT COUNT(*) FROM clipboard_history h WHERE NOT EXISTS (SELECT 1 FROM clipboard_deleted d WHERE d.row_id=h.id);"
}

db_count_deleted() {
    sql_scalar "$DBF" "SELECT COUNT(*) FROM clipboard_deleted;"
}

top_entry_id() {
    sql_scalar "$DBF" "SELECT entry_id FROM clipboard_history h WHERE NOT EXISTS (SELECT 1 FROM clipboard_deleted d WHERE d.row_id=h.id) ORDER BY timestamp DESC, id DESC LIMIT 1;"
}

favorite_state() {
    sql_scalar "$DBF" "SELECT COUNT(*) FROM clipboard_favorites WHERE entry_id=$1;"
}

scenario_enabled() {
    [ "$SCENARIO" = "all" ] || [ "$SCENARIO" = "$1" ]
}

for round in $(seq 1 "$ROUNDS"); do
    h1 "UI round $round"
    ensure_open || continue

    if scenario_enabled search; then
        press up
        sleep 0.25
        npcua_action "type_text" npcua type "zzz"
        sleep 0.6
        if ax_json | python3 -c '
import json, sys
d = json.load(sys.stdin)
elems = d.get("elements") or []
tf = next((e for e in elems if e.get("role") == "AXTextField"), None)
rows = [e for e in elems if e.get("role") == "AXButton" and not e.get("label") and (e.get("frame_logical") or [0])[0] > 880]
sys.exit(0 if (tf and tf.get("label") == "zzz" and len(rows) == 0) else 1)
'; then
            log "搜索无结果状态正确（AXTextField=zzz，列表 0 行）"
        else
            fail "搜索未进入无匹配结果状态"
        fi
        press escape
        sleep 0.5
        if [ -z "$(popup_id)" ]; then
            log "Esc 关闭弹窗"
        else
            fail "Esc 未关闭弹窗"
        fi
        ensure_open || continue
    fi

    if scenario_enabled favorite; then
        TOP="$(top_entry_id)"
        BEFORE_FAV="$(favorite_state "$TOP")"
        hotkey "option,p"
        sleep 0.5
        AFTER_FAV="$(favorite_state "$TOP")"
        if [ "$BEFORE_FAV" != "$AFTER_FAV" ]; then
            log "收藏切换生效（entry_id=$TOP ${BEFORE_FAV}→${AFTER_FAV}）"
        else
            fail "收藏未切换（entry_id=${TOP}）"
        fi

        LIVE="$(db_count_live)"
        DELETED="$(db_count_deleted)"
        hotkey "control,backspace"
        sleep 0.6
        LIVE2="$(db_count_live)"
        DELETED2="$(db_count_deleted)"
        if [ "$LIVE2" -eq $((LIVE - 1)) ] && [ "$DELETED2" -eq $((DELETED + 1)) ]; then
            log "删除生效（live ${LIVE}→${LIVE2}）"
        else
            fail "删除未生效（live ${LIVE}→$LIVE2 deleted ${DELETED}→${DELETED2}）"
        fi
        hotkey "command,z"
        sleep 0.6
        LIVE3="$(db_count_live)"
        DELETED3="$(db_count_deleted)"
        if [ "$LIVE3" -eq "$LIVE" ] && [ "$DELETED3" -eq "$DELETED" ]; then
            log "撤销生效（live 恢复 ${LIVE3}）"
        else
            fail "撤销未恢复（live $LIVE3 deleted ${DELETED3}）"
        fi
    fi

    if scenario_enabled preview; then
        sleep 0.2
        press space
        sleep 0.8
        if [ -n "$(preview_open)" ]; then
            log "Space 打开预览"
        else
            fail "Space 未打开预览"
        fi
        press escape
        sleep 0.6
        if [ -z "$(preview_open)" ]; then
            log "Esc 关闭预览"
        else
            fail "Esc 未关闭预览"
        fi
    fi

    if scenario_enabled queue; then
        press down
        sleep 0.3
        hotkey "command,c"
        sleep 0.5
        if ax_json | python3 -c '
import json, sys
d = json.load(sys.stdin)
labels = {e.get("label") or e.get("title") or "" for e in (d.get("elements") or []) if e.get("role") == "AXButton"}
sys.exit(0 if ("开始" in labels and "清空" in labels) else 1)
'; then
            log "⌘C 进入队列模式（底栏出现开始/清空按钮）"
        else
            fail "⌘C 未进入队列模式"
        fi
        press escape
        sleep 0.5
    fi

    ensure_closed || fail "轮次结束时弹窗未关闭"
done

h1 "汇总"
mem_checkpoint "UI 轮次后"
quit_isolated
run_invariants "$DBF" rest || fail "UI 操作后不变量检查失败"
bash "$STRESS_ROOT/scripts/stress/crash_scan.sh" --since-epoch "$RUN_START_EPOCH" --report "$REPORT" || fail "指定窗口内存在崩溃报告"
log "报告：$REPORT"
summary
