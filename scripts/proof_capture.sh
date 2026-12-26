#!/bin/bash
set -euo pipefail

if [ "${1:-}" = "" ] || [ "${2:-}" = "" ]; then
    printf '用法：bash scripts/proof_capture.sh <proof 目录> <名字> [--npcua|window_id]\n' >&2
    exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIR="$1"
NAME="$2"
WINDOW_ID="${3:-}"
mkdir -p "$DIR"
OUT="$DIR/${NAME}.png"
STATE="$DIR/.state.json"

if [ ! -f "$STATE" ]; then
    echo "proof 目录缺少 .state.json，不能绑定本次验证运行" >&2
    exit 1
fi

if [ -z "$WINDOW_ID" ] || [ "$WINDOW_ID" = "--npcua" ]; then
    python3 "$SCRIPT_DIR/stress/npcua_driver.py" screenshot --out "$OUT" --format png >/dev/null
    WINDOW_ID="npcua"
else
    screencapture -x -l "$WINDOW_ID" "$OUT"
fi

python3 - "$STATE" "$OUT" "$WINDOW_ID" <<'PY'
import hashlib
import json
import sys
from datetime import datetime
from pathlib import Path

state_path, image_path, window_id = sys.argv[1:]
state = json.loads(Path(state_path).read_text())
h = hashlib.sha256(Path(image_path).read_bytes()).hexdigest()
metadata = {
    "nonce": state["nonce"],
    "proof": Path(state_path).parent.name,
    "captured_at": datetime.now().astimezone().isoformat(timespec="seconds"),
    "window_id": window_id or None,
    "sha256": h,
    "source": str(Path(image_path).resolve()),
}
Path(image_path).with_suffix(".json").write_text(json.dumps(metadata, ensure_ascii=False, indent=2) + "\n")
PY

printf '%s\n' "$OUT"
