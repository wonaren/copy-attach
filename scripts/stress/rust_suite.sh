#!/bin/bash
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

trap cleanup_all EXIT INT TERM

report_header
RUN_START_EPOCH="$(date +%s)"

h1 "P1: 真实路径撤销/删除批量测试"
backup_real_db
copy_db_into_scratch "$BACKUP_PATH"
sqlite3 "$SCRATCH_DATA/history.db" \
    "INSERT INTO clipboard_meta (key, value) VALUES ('undo_budget_bytes', 0)
     ON CONFLICT(key) DO UPDATE SET value = 0;"

if COPYATTACH_DATA_DIR="$SCRATCH_DATA" cargo test --release --features stress-test --lib \
        tests::soft_delete_real:: -- --ignored --nocapture --test-threads=1 2>&1 | tee -a "$REPORT"; then
    log "真实路径删除/撤销/内存断言通过"
else
    fail "真实路径删除/撤销/内存断言失败"
fi

run_invariants "$SCRATCH_DATA/history.db" rest || fail "批量删除/撤销后不变量检查失败"
bash "$STRESS_ROOT/scripts/stress/crash_scan.sh" --since-epoch "$RUN_START_EPOCH" --report "$REPORT" || fail "指定窗口内存在崩溃报告"

h1 "产物"
log "运行目录：$RUN_DIR"
log "报告：$REPORT"

summary
