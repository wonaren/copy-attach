#!/bin/bash
set -euo pipefail

if [ "${1:-}" = "" ] || [ "${2:-}" = "" ]; then
    printf '用法：bash scripts/proof_capture.sh <proof 目录> <名字> [window_id]\n' >&2
    exit 2
fi

DIR="$1"
NAME="$2"
WINDOW_ID="${3:-}"
mkdir -p "$DIR"
OUT="$DIR/${NAME}.png"

if [ -n "$WINDOW_ID" ]; then
    screencapture -x -l "$WINDOW_ID" "$OUT"
else
    screencapture -x "$OUT"
fi

printf '%s\n' "$OUT"
