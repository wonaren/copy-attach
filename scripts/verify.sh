#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

usage() {
    printf '用法：bash scripts/verify.sh <scope> --claim "本次主张" [--with-suites] [--record label=path]...\n' >&2
    printf '追加证据：bash scripts/verify.sh append <proof 目录> label=path [label=path ...]\n' >&2
    printf 'scope: docs | rust | db | capture | ffi | preview | ui | update\n' >&2
    printf '退出码：0 COMPLETE；1 检查失败；2 参数错误；3 INCOMPLETE（证据未齐）\n' >&2
    exit 2
}

validate_record_content() {
    local label="$1"
    local path="$2"
    local mime
    case "$label" in
        screenshot)
            mime="$(file -b --mime-type "$path" 2>/dev/null || true)"
            case "$mime" in
                image/*|video/*) return 0 ;;
                *)
                    echo "✗ screenshot 必须是图片或视频文件（检测到的类型：${mime:-未知}）" >&2
                    return 1
                    ;;
            esac
            ;;
        perf)
            if grep -q '## Instrument validation' "$path" \
                && grep -q 'Verdict: \*\*VALID\*\*' "$path" \
                && ! grep -q 'Verdict: \*\*INVALID\*\*' "$path"; then
                return 0
            fi
            echo "✗ perf 必须是 perf/analyze.py 的完整输出且 Verdict 为 VALID（缺失或 INVALID 都不算）" >&2
            return 1
            ;;
        vmmap)
            if grep -qE 'Writable regions:.*written=.*resident=' "$path"; then
                return 0
            fi
            echo "✗ vmmap 必须包含 vmmap -summary 的 Writable regions 行（written=… resident=…）" >&2
            return 1
            ;;
        log|install-log)
            if grep -q '[^[:space:]]' "$path"; then
                return 0
            fi
            echo "✗ ${label} 不能只有空白字符" >&2
            return 1
            ;;
    esac
    return 0
}

evidence_dest() {
    local label="$1"
    local path="$2"
    local ext=""
    case "$path" in
        *.*)
            ext=".${path##*.}"
            case "${ext#.}" in
                ''|*[!A-Za-z0-9]*) ext="" ;;
            esac
            [ "${#ext}" -le 10 ] || ext=""
            ;;
    esac
    printf 'evidence/%s%s' "$label" "$ext"
}

drop_record() {
    local label="$1"
    RECORDED="$(printf '%s' "$RECORDED" | awk -F'\t' -v l="$label" 'NF && $1 != l')"
    if [ -n "$RECORDED" ]; then
        RECORDED="${RECORDED}"$'\n'
    fi
}

add_records() {
    local items="$1"
    local item label path src_sha sha dest
    if [ -z "$items" ]; then
        return 0
    fi
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        case "$item" in
            *=*) ;;
            *)
                echo "✗ 无效的 --record「${item}」：必须是 label=文件路径" >&2
                RECORD_FAIL=1
                continue
                ;;
        esac
        label="${item%%=*}"
        path="${item#*=}"
        if [ -z "$label" ] || [ -z "$path" ]; then
            echo "✗ 无效的 --record「${item}」：label 与路径都不能为空" >&2
            RECORD_FAIL=1
            continue
        fi
        case "$label" in
            *[!A-Za-z0-9._-]*)
                echo "✗ 无效的 label「${label}」：只允许字母、数字、点、下划线、连字符" >&2
                RECORD_FAIL=1
                continue
                ;;
        esac
        case "$path" in
            *$'\t'*|*$'\n'*)
                echo "✗ 路径不能包含制表符或换行：${path}" >&2
                RECORD_FAIL=1
                continue
                ;;
        esac
        if [ ! -f "$path" ] || [ ! -s "$path" ]; then
            echo "✗ 无效的 --record「${item}」：必须是存在的普通非空文件" >&2
            RECORD_FAIL=1
            continue
        fi
        if ! validate_record_content "$label" "$path"; then
            RECORD_FAIL=1
            continue
        fi
        mkdir -p "$DIR/evidence"
        dest="$(evidence_dest "$label" "$path")"
        src_sha="$(shasum -a 256 "$path" | awk '{print $1}')"
        cp "$path" "$DIR/$dest"
        sha="$(shasum -a 256 "$DIR/$dest" | awk '{print $1}')"
        if [ "$sha" != "$src_sha" ]; then
            echo "✗ 复制进收据后哈希不一致：${label}" >&2
            rm -f "$DIR/$dest"
            RECORD_FAIL=1
            continue
        fi
        drop_record "$label"
        RECORDED="${RECORDED}${label}"$'\t'"${sha}"$'\t'"${dest}"$'\t'"${path}"$'\n'
    done <<< "$items"
}

revalidate_records() {
    local out=""
    local item label rest sha dest src actual
    while IFS= read -r item; do
        [ -n "$item" ] || continue
        label="${item%%$'\t'*}"
        rest="${item#*$'\t'}"
        sha="${rest%%$'\t'*}"
        rest="${rest#*$'\t'}"
        dest="${rest%%$'\t'*}"
        src="${rest#*$'\t'}"
        if [ ! -f "$DIR/$dest" ] || [ ! -s "$DIR/$dest" ]; then
            echo "✗ 已登记证据丢失或为空：${label}（${DIR}/${dest}）" >&2
            RECORD_FAIL=1
            continue
        fi
        actual="$(shasum -a 256 "$DIR/$dest" | awk '{print $1}')"
        if [ "$actual" != "$sha" ]; then
            echo "✗ 已登记证据哈希不匹配：${label}（${DIR}/${dest}）" >&2
            RECORD_FAIL=1
            continue
        fi
        out="${out}${item}"$'\n'
    done <<< "$RECORDED"
    RECORDED="$out"
}

refresh_missing() {
    local req
    MISSING_RECORDS=""
    if [ -n "$REQ_RECORDS" ]; then
        for req in $REQ_RECORDS; do
            if ! printf '%s' "$RECORDED" | cut -f1 | grep -Fxq "$req"; then
                MISSING_RECORDS="${MISSING_RECORDS} ${req}"
            fi
        done
    fi
}

compute_status() {
    DONE=0
    if [ "$FAIL" -eq 0 ] && [ "$RECORD_FAIL" -eq 0 ]; then
        case "$LEVEL" in
            E0|E1) DONE=1 ;;
            E2|E3)
                SUITES_OK=1
                if [ -n "$SUITES" ] && [ "$WITH_SUITES" -eq 0 ]; then
                    SUITES_OK=0
                fi
                if [ "$SUITES_OK" -eq 1 ] && [ -z "$MISSING_RECORDS" ]; then
                    DONE=1
                fi
                ;;
        esac
    fi
    if [ "$FAIL" -gt 0 ] || [ "$RECORD_FAIL" -gt 0 ]; then
        STATUS="FAILED"
    elif [ "$DONE" -eq 1 ]; then
        STATUS="COMPLETE（已达到 ${LEVEL}）"
    else
        STATUS="INCOMPLETE（缺少 ${LEVEL} 证据）"
    fi
}

write_records_file() {
    : > "$DIR/.records"
    if [ -n "$RECORDED" ]; then
        printf '%s' "$RECORDED" > "$DIR/.records"
    fi
}

write_manifest() {
    {
        echo "# 验证收据"
        echo
        echo "- 状态：**${STATUS}**"
        echo "- 时间：${TIME}"
        echo "- 范围：\`${SCOPE}\`"
        echo "- 目标证据等级：**${LEVEL}**"
        echo "- 提交：\`${COMMIT}\`"
        echo "- 工作区：${WORKTREE}"
        echo "- 版本：\`${VERSION}\`"
        echo "- 主张：${CLAIM}"
        echo
        cat "$DIR/.body"
        if [ -n "$RECORDED" ]; then
            echo
            echo "## 已登记证据（已复制进收据，按 label 校验内容并记录 sha256）"
            echo
            printf '%s' "$RECORDED" | while IFS=$'\t' read -r r_label r_sha r_dest r_src; do
                [ -n "$r_label" ] || continue
                printf -- '- %s：`%s`（sha256 `%s`，来源 `%s`）\n' "$r_label" "$r_dest" "$r_sha" "$r_src"
            done
        fi
        echo
        if [ "$DONE" -eq 1 ]; then
            echo "## 证据命令（参考）"
        else
            echo "## 待补证据（${LEVEL}）"
        fi
        echo
        case "$SCOPE" in
            db)
                echo '```bash'
                echo 'bash scripts/stress/rust_suite.sh'
                echo 'bash scripts/stress/data_suite.sh'
                echo '```'
                echo '或：`bash scripts/verify.sh db --claim "..." --with-suites`'
                ;;
            capture)
                echo '需登记：log（真实路径日志 / 报告）。data_suite 只覆盖文本捕获；图片捕获、忽略规则、自写抑制必须另附真实证据。'
                echo '```bash'
                echo 'bash scripts/verify.sh capture --claim "..." --with-suites --record log=<log>'
                echo '```'
                ;;
            ffi)
                echo '需登记：log（隔离实例启动日志 / 对应功能的真实路径日志）。'
                echo '```bash'
                echo 'bash scripts/verify.sh ffi --claim "..." --record log=<log>'
                echo '```'
                ;;
            preview)
                echo '需登记：screenshot（真实预览截图/录屏）、perf（perf/analyze.py 完整输出，Verdict 必须为 VALID）、vmmap（含 Writable regions 行）。'
                echo '```bash'
                echo 'bash scripts/verify.sh preview --claim "..." --with-suites --record screenshot=<png|mov> --record perf=<analyze.txt> --record vmmap=<vmmap.txt>'
                echo '```'
                ;;
            ui)
                echo '需登记：screenshot（或录屏）、log（日志片段）、perf（perf/analyze.py 完整输出，Verdict 必须为 VALID）。ui_suite 只覆盖相邻基础项；粘贴 / 队列 / 拖拽 / 快捷槽位需 TextEdit / Finder 真实哨兵证据。'
                echo '```bash'
                echo 'bash scripts/verify.sh ui --claim "..." --with-suites --record screenshot=<png|mov> --record log=<log> --record perf=<analyze.txt>'
                echo '```'
                ;;
            update)
                echo '需登记：screenshot（更新/完成窗截图）、install-log（真实安装流程日志）。'
                echo '```bash'
                echo 'bash scripts/verify.sh update --claim "..." --record screenshot=<png> --record install-log=<log>'
                echo '```'
                ;;
            *)
                echo "无。"
                ;;
        esac
        if [ -n "$MISSING_RECORDS" ]; then
            echo
            echo "缺少登记：${MISSING_RECORDS}"
        fi
        if [ -n "$SUITES" ] && [ "$WITH_SUITES" -eq 0 ]; then
            echo
            echo "缺少套件：需加 \`--with-suites\` 运行 ${SUITES}"
        fi
        echo
        echo "结果：${PASS} 项通过，${FAIL} 项失败。收据本身不等于「已实测」：COMPLETE 才可作为证据块的一部分。"
    } > "$DIR/manifest.md"
}

if [ "${1:-}" = "append" ]; then
    DIR="${2:-}"
    if [ -z "$DIR" ] || [ ! -f "$DIR/.meta" ]; then
        echo "append 需要 verify 收据目录：proof/<时间>-<scope>" >&2
        exit 2
    fi
    shift 2
    while IFS='=' read -r k v; do
        case "$k" in
            SCOPE) SCOPE="$v" ;;
            LEVEL) LEVEL="$v" ;;
            REQ_RECORDS) REQ_RECORDS="$v" ;;
            PASS) PASS="$v" ;;
            FAIL) FAIL="$v" ;;
            RECORD_FAIL) RECORD_FAIL="$v" ;;
            SUITES) SUITES="$v" ;;
            WITH_SUITES) WITH_SUITES="$v" ;;
            TIME) TIME="$v" ;;
            COMMIT) COMMIT="$v" ;;
            VERSION) VERSION="$v" ;;
            WORKTREE) WORKTREE="$v" ;;
        esac
    done < "$DIR/.meta"
    CLAIM="$(cat "$DIR/.claim")"
    RECORDED="$(cat "$DIR/.records" 2>/dev/null || true)"
    if [ -n "$RECORDED" ]; then
        RECORDED="${RECORDED}"$'\n'
    fi
    NEW_RECORDS=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --record) NEW_RECORDS="${NEW_RECORDS}${2:-}"$'\n'; shift 2 ;;
            *) NEW_RECORDS="${NEW_RECORDS}${1}"$'\n'; shift ;;
        esac
    done
    revalidate_records
    add_records "$NEW_RECORDS"
    refresh_missing
    compute_status
    write_records_file
    write_manifest
    printf '\n状态：%s\n收据：%s/manifest.md\n' "$STATUS" "$DIR"
    if [ "$FAIL" -gt 0 ] || [ "$RECORD_FAIL" -gt 0 ]; then
        exit 1
    fi
    [ "$DONE" -eq 1 ] && exit 0
    exit 3
fi

SCOPE="${1:-}"
[ -n "$SCOPE" ] || usage
shift

CLAIM=""
WITH_SUITES=0
RECORDS=""
while [ $# -gt 0 ]; do
    case "$1" in
        --claim) CLAIM="${2:-}"; shift 2 ;;
        --with-suites) WITH_SUITES=1; shift ;;
        --record) RECORDS="${RECORDS}${2:-}"$'\n'; shift 2 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
done
if [ -z "$CLAIM" ]; then
    echo "--claim 必填：写清本次主张，例如 \"修复拖拽后目标应用不激活\"" >&2
    exit 2
fi

case "$SCOPE" in
    docs)    LEVEL="E0"; RUN_CODE=0; RUN_BUILD=0; SUITES=""; REQ_RECORDS="" ;;
    rust)    LEVEL="E1"; RUN_CODE=1; RUN_BUILD=0; SUITES=""; REQ_RECORDS="" ;;
    db)      LEVEL="E2"; RUN_CODE=1; RUN_BUILD=0; SUITES="rust_suite data_suite"; REQ_RECORDS="" ;;
    capture) LEVEL="E2"; RUN_CODE=1; RUN_BUILD=0; SUITES="data_suite"; REQ_RECORDS="log" ;;
    ffi)     LEVEL="E2"; RUN_CODE=1; RUN_BUILD=1; SUITES=""; REQ_RECORDS="log" ;;
    preview) LEVEL="E3"; RUN_CODE=1; RUN_BUILD=1; SUITES="ui_suite"; REQ_RECORDS="screenshot perf vmmap" ;;
    ui)      LEVEL="E3"; RUN_CODE=1; RUN_BUILD=1; SUITES="ui_suite"; REQ_RECORDS="screenshot log perf" ;;
    update)  LEVEL="E3"; RUN_CODE=1; RUN_BUILD=1; SUITES=""; REQ_RECORDS="screenshot install-log" ;;
    *) echo "unknown scope: $SCOPE" >&2; usage ;;
esac

STAMP="$(date +%Y%m%d-%H%M%S)"
DIR="proof/${STAMP}-${SCOPE}"
N=1
while [ -e "$DIR" ]; do
    DIR="proof/${STAMP}-${SCOPE}-${N}"
    N=$((N + 1))
done
mkdir -p "$DIR"
: > "$DIR/.body"
: > "$DIR/.records"

COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
VERSION="$(sed -n 's/^version = "\([^"]*\)".*/\1/p' Cargo.toml | head -1)"
TIME="$(date '+%Y-%m-%d %H:%M:%S %z')"
if [ -z "$(git status --porcelain 2>/dev/null | head -1)" ]; then
    WORKTREE="clean"
else
    DIFF_HASH="$(git diff HEAD 2>/dev/null | shasum -a 256 | awk '{print $1}')"
    UNTRACKED_HASH="$(git ls-files --others --exclude-standard 2>/dev/null | while IFS= read -r f; do shasum -a 256 "$f"; done | shasum -a 256 | awk '{print $1}')"
    WORKTREE="dirty（diff ${DIFF_HASH} / untracked ${UNTRACKED_HASH}）"
fi

PASS=0
FAIL=0
RECORD_FAIL=0
RECORDED=""

run_step() {
    local id="$1" desc="$2"
    shift 2
    local log="$DIR/$id.log"
    printf '==> %s %s\n' "$id" "$desc"
    if "$@" >"$log" 2>&1; then
        printf -- '- %s %s：PASS（`%s`）\n' "$id" "$desc" "$log" >> "$DIR/.body"
        PASS=$((PASS + 1))
        printf '  ✓ PASS\n'
    else
        printf -- '- %s %s：FAIL（`%s`）\n' "$id" "$desc" "$log" >> "$DIR/.body"
        FAIL=$((FAIL + 1))
        printf '  ✗ FAIL（日志：%s）\n' "$log"
        tail -n 40 "$log" | sed 's/^/    /'
    fi
}

run_suite() {
    case "$1" in
        rust_suite) run_step e2-rust-suite "真实路径删除/撤销 + 不变量" bash scripts/stress/rust_suite.sh ;;
        data_suite) run_step e2-data-suite "数据集/捕获/弹窗开合" bash scripts/stress/data_suite.sh ;;
        ui_suite)   run_step e2-ui-suite "GUI 基础交互" bash scripts/stress/ui_suite.sh ;;
    esac
}

echo "## 已执行" >> "$DIR/.body"
echo >> "$DIR/.body"
run_step e0-guardrails "静态不变量 guardrails" bash scripts/guardrails.sh
if [ "$RUN_CODE" -eq 1 ]; then
    run_step e0-clippy "cargo clippy --all-targets -- -D warnings" cargo clippy --all-targets -- -D warnings
    run_step e1-cargo-test "cargo test（默认特性）" cargo test
fi
if [ "$RUN_BUILD" -eq 1 ]; then
    run_step e0-build "build.sh（Rust + Swift 编译与签名）" bash build.sh
fi
if [ "$SCOPE" = "preview" ]; then
    run_step e1-preview-session "预览会话缓存 / 取消 / 关闭失效" bash scripts/check_preview_session.sh
fi
if [ "$SCOPE" = "update" ]; then
    run_step e1-update-notes "更新说明清理（URLProtocol 拦截测试）" bash scripts/check_update_notes.sh
fi
if [ "$WITH_SUITES" -eq 1 ]; then
    for suite in $SUITES; do
        run_suite "$suite"
    done
fi

add_records "$RECORDS"
refresh_missing
compute_status

{
    echo "SCOPE=${SCOPE}"
    echo "LEVEL=${LEVEL}"
    echo "REQ_RECORDS=${REQ_RECORDS}"
    echo "PASS=${PASS}"
    echo "FAIL=${FAIL}"
    echo "RECORD_FAIL=${RECORD_FAIL}"
    echo "SUITES=${SUITES}"
    echo "WITH_SUITES=${WITH_SUITES}"
    echo "TIME=${TIME}"
    echo "COMMIT=${COMMIT}"
    echo "VERSION=${VERSION}"
    echo "WORKTREE=${WORKTREE}"
} > "$DIR/.meta"
printf '%s' "$CLAIM" > "$DIR/.claim"
write_records_file

write_manifest

printf '\n状态：%s\n收据：%s/manifest.md\n' "$STATUS" "$DIR"
if [ "$FAIL" -gt 0 ] || [ "$RECORD_FAIL" -gt 0 ]; then
    exit 1
fi
if [ "$DONE" -eq 1 ]; then
    exit 0
fi
exit 3
