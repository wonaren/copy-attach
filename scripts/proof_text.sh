#!/bin/bash
set -euo pipefail

if [ "$#" -ne 3 ]; then
    printf '用法：bash scripts/proof_text.sh <proof 目录> <名字> <源文本>\n' >&2
    exit 2
fi

DIR="$1"
NAME="$2"
SOURCE="$3"
STATE="$DIR/.state.json"
OUT="$DIR/${NAME}.txt"

[ -f "$STATE" ] || { echo "proof 目录缺少 .state.json" >&2; exit 1; }
[ -f "$SOURCE" ] || { echo "源文本不存在：$SOURCE" >&2; exit 1; }

python3 - "$STATE" "$SOURCE" "$OUT" <<'PY'
import hashlib
import json
import sys
from datetime import datetime
from pathlib import Path

state_path, source_path, output_path = map(Path, sys.argv[1:])
state = json.loads(state_path.read_text())
source = source_path.read_bytes()
header = (
    f"Verification nonce: {state['nonce']}\n"
    f"Verification source-sha256: {hashlib.sha256(source).hexdigest()}\n"
    f"Verification captured-at: {datetime.now().astimezone().isoformat(timespec='seconds')}\n"
    "\n"
).encode()
output_path.write_bytes(header + source)
PY

printf '%s\n' "$OUT"
