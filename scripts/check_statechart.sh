#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RENDERED="${ROOT}/docs/statecharts/rendered/paste_queue"
TMP="$(mktemp -d)"
cleanup() {
    rm -rf "${TMP}"
}
trap cleanup EXIT

bash "${ROOT}/scripts/statechart.sh" \
    "${ROOT}/docs/statecharts/paste_queue/PasteQueue.tla" \
    --config "${ROOT}/docs/statecharts/paste_queue/PasteQueue.cfg" \
    --view "${ROOT}/docs/statecharts/paste_queue/view.mjs" \
    --out "${TMP}/out"

check_same() {
    if ! cmp -s "$1" "$2"; then
        echo "不一致：$2（重新生成：见 docs/statecharts/README.md）" >&2
        exit 1
    fi
}

check_same "${TMP}/out/chart.mmd" "${RENDERED}/chart.mmd"
check_same "${TMP}/out/report.md" "${RENDERED}/report.md"

cp "${TMP}/out/chart.mmd" "${TMP}/chart.mmd"
node "${ROOT}/scripts/statechart_render.mjs" "${TMP}/chart.mmd" >/dev/null
check_same "${TMP}/chart.svg" "${RENDERED}/chart.svg"

echo "PasteQueue: TLC 规则成立，状态图、报告与 SVG 与入库版本一致"
