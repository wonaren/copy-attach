#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

if [ "${1:-}" = "--selftest" ]; then
    TMP_ROOT="$(mktemp -d /tmp/copyattach-guardrails-selftest.XXXXXX)"
    trap 'rm -rf "$TMP_ROOT"' EXIT
    BASH_BIN="/bin/bash"
    [ -x "$BASH_BIN" ] || BASH_BIN="bash"
    SELFTEST_FAIL=0
    REPO_TAG="$(git tag --list 'v[0-9]*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
    if [ -n "$REPO_TAG" ]; then
        mkdir -p "$TMP_ROOT/git-template"
        ( cd "$TMP_ROOT/git-template" && git init -q && git -c user.email=selftest@example.com -c user.name=selftest commit --allow-empty -qm selftest && git tag "$REPO_TAG" )
    fi
    fresh() {
        rm -rf "$TMP_ROOT/repo"
        mkdir -p "$TMP_ROOT/repo/build"
        cp build/package_dmg.sh "$TMP_ROOT/repo/build/"
        rsync -a src SwiftApp scripts docs perf build.sh stress_test.sh Cargo.toml CHANGELOG.md "$TMP_ROOT/repo/"
        if [ "${1:-}" != "--no-git" ] && [ -d "$TMP_ROOT/git-template/.git" ]; then
            cp -R "$TMP_ROOT/git-template/.git" "$TMP_ROOT/repo/.git"
        fi
    }
    run_guardrails() {
        set +e
        if [ "${1:-}" = "--strict-version" ]; then
            ALLOW_VERSION_MINOR_BUMP=0 "$BASH_BIN" "$TMP_ROOT/repo/scripts/guardrails.sh" >"$TMP_ROOT/out" 2>&1
        else
            "$BASH_BIN" "$TMP_ROOT/repo/scripts/guardrails.sh" >"$TMP_ROOT/out" 2>&1
        fi
        RUN_RC=$?
        set -e
    }
    expect_clean() {
        if [ "$RUN_RC" -eq 0 ]; then
            echo "✓ $1：干净副本通过"
        else
            echo "✗ $1：干净副本未通过（rc=${RUN_RC}）"
            tail -n 20 "$TMP_ROOT/out" | sed 's/^/    /'
            SELFTEST_FAIL=1
        fi
    }
    expect_fail() {
        local name="$1"
        local sec="${2%%-*}"
        if [ "$RUN_RC" -eq 0 ]; then
            echo "✗ ${name}：注入违规后 guardrails 仍然通过"
            SELFTEST_FAIL=1
        elif [ "$RUN_RC" -ne 1 ]; then
            echo "✗ ${name}：异常退出码 ${RUN_RC}（疑似脚本崩溃）"
            tail -n 10 "$TMP_ROOT/out" | sed 's/^/    /'
            SELFTEST_FAIL=1
        elif grep -qE 'unbound variable|syntax error|command not found' "$TMP_ROOT/out"; then
            echo "✗ ${name}：脚本错误而非命中检查"
            tail -n 10 "$TMP_ROOT/out" | sed 's/^/    /'
            SELFTEST_FAIL=1
        elif ! grep -q '^通过 ' "$TMP_ROOT/out"; then
            echo "✗ ${name}：缺少汇总输出"
            SELFTEST_FAIL=1
        elif ! awk -v sec="[$sec]" 'index($0,sec){f=1;next} f && /^\[G/{f=0} f && /✗/{found=1} END{exit found?0:1}' "$TMP_ROOT/out"; then
            echo "✗ ${name}：失败的不是 [$sec]"
            tail -n 20 "$TMP_ROOT/out" | sed 's/^/    /'
            SELFTEST_FAIL=1
        else
            echo "✓ ${name}：能抓到违规"
        fi
    }
    bump_minor_version() {
        python3 -c 'import sys,re;p=sys.argv[1];s=open(p).read();m=re.search(r"^version = \"(\d+)\.(\d+)\.(\d+)(?:-dev)?\"",s,re.M);nv="%s.%d.0-dev"%(m.group(1),int(m.group(2))+1);s=re.sub(r"^version = \"[^\"]+\"","version = \"%s\""%nv,s,count=1,flags=re.M);open(p,"w").write(s)' "$TMP_ROOT/repo/Cargo.toml"
    }
    fresh; run_guardrails; expect_clean baseline
    fresh; printf '\nlet url = "https://example.com/a // b";\n' >> "$TMP_ROOT/repo/src/lib.rs"; run_guardrails; expect_clean G002-string
    fresh; printf '\npub extern "C" fn clipboard_selftest_missing() {}\n' >> "$TMP_ROOT/repo/src/ffi/mod.rs"; run_guardrails; expect_fail G001 G001
    fresh; printf '\npub extern "C" fn clipboard_selftest_unused() {}\n' >> "$TMP_ROOT/repo/src/ffi/mod.rs"; printf '\nint32_t clipboard_selftest_unused(void);\n' >> "$TMP_ROOT/repo/SwiftApp/CopyAttach-Bridging-Header.h"; run_guardrails; expect_fail G001-unused G001
    fresh; printf '\n// selftest comment\n' >> "$TMP_ROOT/repo/src/lib.rs"; run_guardrails; expect_fail G002 G002
    fresh; printf '\nlet selftest = 1; // inline comment\n' >> "$TMP_ROOT/repo/src/lib.rs"; run_guardrails; expect_fail G002-inline G002
    fresh; printf '\n/* block comment */\n' >> "$TMP_ROOT/repo/src/lib.rs"; run_guardrails; expect_fail G002-block G002
    fresh; printf '\nfunc selftestCall() { clipboard_init(0, nil) }\n' >> "$TMP_ROOT/repo/SwiftApp/CopyAttachApp.swift"; run_guardrails; expect_fail G003 G003
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("PRAGMA mmap_size = 0;","PRAGMA mmap_size = 268435456;",1))' "$TMP_ROOT/repo/src/db/schema.rs"; run_guardrails; expect_fail G004 G004
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("PRAGMA mmap_size = 0;","PRAGMA mmap_size = 0x1000;",1))' "$TMP_ROOT/repo/src/db/schema.rs"; run_guardrails; expect_fail G004-hex G004
    fresh; printf '\nfn selftest() { conn.pragma_update(None, "mmap_size", 268435456); }\n' >> "$TMP_ROOT/repo/src/db/crud.rs"; run_guardrails; expect_fail G004-pragma G004
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();s=s.replace("CREATE TABLE IF NOT EXISTS clipboard_history (\n            id              INTEGER PRIMARY KEY AUTOINCREMENT,\n","CREATE TABLE IF NOT EXISTS clipboard_history (\n            id              INTEGER PRIMARY KEY AUTOINCREMENT,\n            deleted_at      INTEGER,\n",1);open(p,"w").write(s)' "$TMP_ROOT/repo/src/db/schema.rs"; run_guardrails; expect_fail G005 G005
    fresh; printf '\nALTER TABLE clipboard_history\n    ADD COLUMN deleted_at INTEGER;\n' >> "$TMP_ROOT/repo/src/db/schema.rs"; run_guardrails; expect_fail G005-alter G005
    fresh; printf '\nfn selftest() { let _ = unbounded_channel(); }\n' >> "$TMP_ROOT/repo/src/lib.rs"; run_guardrails; expect_fail G006 G006
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("mpsc::sync_channel::<ImagePhase2Job>(1)","mpsc::sync_channel::<ImagePhase2Job>(64)",1))' "$TMP_ROOT/repo/src/monitor.rs"; run_guardrails; expect_fail G006-capacity G006
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("mpsc::sync_channel::<ImagePhase2Job>(1)","mpsc::channel::<ImagePhase2Job>()",1))' "$TMP_ROOT/repo/src/monitor.rs"; run_guardrails; expect_fail G006-channel G006
    fresh; printf '\nfunc selftestCall() { malloc_zone_pressure_relief(nil, 0) }\n' >> "$TMP_ROOT/repo/SwiftApp/CopyAttachApp.swift"; run_guardrails; expect_fail G007 G007
    fresh --no-git
    TAG="v$(python3 -c 'import re,sys;m=re.search(r"^version = \"(\d+)\.(\d+)\.",open(sys.argv[1]).read(),re.M);print("%s.%s.0"%(m.group(1),m.group(2)))' "$TMP_ROOT/repo/Cargo.toml")"
    ( cd "$TMP_ROOT/repo" && git init -q && git add -A && git -c user.email=selftest@example.com -c user.name=selftest commit -qm selftest && git tag "$TAG" )
    bump_minor_version
    run_guardrails --strict-version; expect_fail G008 G008
    fresh --no-git
    bump_minor_version
    run_guardrails --strict-version; expect_fail G008-no-tag G008
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("Developer ID Application|Apple Development","codesigning",1))' "$TMP_ROOT/repo/build.sh"; run_guardrails; expect_fail G009 G009
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("<string>0.0.0</string>","<string>0.115.0</string>",1))' "$TMP_ROOT/repo/SwiftApp/Info.plist"; run_guardrails; expect_fail G010 G010
    fresh; printf '\nlet selftest = "license_server"\n' >> "$TMP_ROOT/repo/SwiftApp/CopyAttachApp.swift"; run_guardrails; expect_fail G011 G011
    fresh; printf '\nlet img = CGImageSourceCreateImageAtIndex(src, 0, nil)\n' >> "$TMP_ROOT/repo/SwiftApp/Backend/ImageDecode.swift"; run_guardrails; expect_fail G012 G012
    fresh; printf '\nlet img = CGImageSourceCreateImageAtIndex(src, 0, nil)\n' >> "$TMP_ROOT/repo/SwiftApp/Preview/PreviewContent.swift"; run_guardrails; expect_fail G012-preview G012
    fresh; printf '\nexport HOME=/tmp/fake-home\n' >> "$TMP_ROOT/repo/scripts/stress/common.sh"; run_guardrails; expect_fail G013 G013
    fresh; printf '\ncp "$DB_PATH" "$BACKUP_DB"\n' >> "$TMP_ROOT/repo/stress_test.sh"; run_guardrails; expect_fail G014 G014
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("| `capture` |","| `capturex` |",1))' "$TMP_ROOT/repo/docs/feature-map.md"; run_guardrails; expect_fail G015-unknown G015
    fresh; sed -i '' '/^SCOPES = {/a\
    "selftest": Scope("E0"),
' "$TMP_ROOT/repo/scripts/verify.py"; run_guardrails; expect_fail G015-missing G015
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();old="    touch_history: bool,\n) -> c_int {\n";assert old in s;open(p,"w").write(s.replace(old,old+"    if let Ok(mut _cb) = Clipboard::new() { let _ = _cb.set_text(\"selftest\"); }\n",1))' "$TMP_ROOT/repo/src/ffi/paste.rs"; run_guardrails; expect_fail G016 G016
    fresh; run_guardrails; expect_clean G017-dual-arch
    fresh; sed -i '' 's/^MIN_MACOS=.*/MIN_MACOS="15.0"/' "$TMP_ROOT/repo/build.sh"; run_guardrails; expect_fail G017-minos G017
    fresh; sed -i '' 's/-target ".*-apple-macosx.*"/-target arm64-apple-macosx15.0/' "$TMP_ROOT/repo/build.sh"; run_guardrails; expect_fail G017-target G017
    fresh; sed -i '' 's/^ARCH=.*/ARCH="$(uname -m)"/' "$TMP_ROOT/repo/build/package_dmg.sh"; run_guardrails; expect_fail G017-package G017
    fresh; printf '\nARCH="$(uname -m)"\n' >> "$TMP_ROOT/repo/build/package_dmg.sh"; run_guardrails; expect_fail G017-override G017
    fresh; printf '\nprintf x | pbcopy\n' >> "$TMP_ROOT/repo/scripts/stress/data_suite.sh"; run_guardrails; expect_fail G018-pbcopy G018
    fresh; printf '\nopen "$APP"\n' >> "$TMP_ROOT/repo/perf/collect.sh"; run_guardrails; expect_fail G018-open G018
    fresh; printf '\nkillall CopyAttach\n' >> "$TMP_ROOT/repo/stress_test.sh"; run_guardrails; expect_fail G018-kill G018
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();open(p,"w").write(s.replace("FontCacheGuard.applyCap()","",1))' "$TMP_ROOT/repo/SwiftApp/App/AppDelegate.swift"; run_guardrails; expect_fail G019-no-cap G019
    fresh; python3 -c 'import sys;p=sys.argv[1];s=open(p).read();old=".contentTransition(ReduceMotion.isOn ? .identity : .numericText())";assert old in s;open(p,"w").write(s.replace(old,old+"\n                .drawingGroup()",1))' "$TMP_ROOT/repo/SwiftApp/Popup/HistoryPopupContent.swift"; run_guardrails; expect_fail G019-drawingGroup G019
    exit "$SELFTEST_FAIL"
fi

PASS=0
FAIL=0
pass() { PASS=$((PASS + 1)); printf '  ✓ %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  ✗ %s\n' "$1"; }
section() { printf '\n[%s] %s\n' "$1" "$2"; }

section G001 "FFI 导出 ↔ Bridging Header 1:1"
exports="$(grep -rhoE 'pub (unsafe )?extern "C" fn clipboard_[A-Za-z0-9_]+' src --include='*.rs' | sed -E 's/.*fn //' | sort -u)"
decls="$(grep -oE 'clipboard_[A-Za-z0-9_]+[[:space:]]*\(' SwiftApp/CopyAttach-Bridging-Header.h | sed -E 's/[[:space:]]*\($//' | sort -u)"
missing="$(comm -23 <(printf '%s\n' "$exports") <(printf '%s\n' "$decls") || true)"
extra="$(comm -13 <(printf '%s\n' "$exports") <(printf '%s\n' "$decls") || true)"
used="$(grep -rhoE 'clipboard_[A-Za-z0-9_]+' SwiftApp --include='*.swift' | sort -u)"
unused="$(comm -23 <(printf '%s\n' "$exports") <(printf '%s\n' "$used") | grep -vxE 'clipboard_get_image_encoding_counter|clipboard_perf_enabled|clipboard_prepare_quick_paste_by_id' || true)"
if [ -z "$missing" ] && [ -z "$extra" ] && [ -z "$unused" ]; then
    pass "$(printf '%s\n' "$exports" | wc -l | tr -d ' ') 个导出 = 声明，SwiftApp 引用齐全（3 个 Rust 内部导出豁免）"
else
    fail "Rust 导出与 Bridging Header / SwiftApp 不一致：改 FFI 必须同步 src/ffi、CopyAttach-Bridging-Header.h、ClipboardBackend.swift"
    [ -n "$missing" ] && printf '    缺声明：%s\n' "$(printf '%s\n' "$missing" | tr '\n' ' ')"
    [ -n "$extra" ] && printf '    缺导出：%s\n' "$(printf '%s\n' "$extra" | tr '\n' ' ')"
    [ -n "$unused" ] && printf '    SwiftApp 未引用：%s\n' "$(printf '%s\n' "$unused" | tr '\n' ' ')"
fi

section G002 "产品代码不写注释"
hits="$(python3 - <<'PY'
import re
from pathlib import Path

def scan_line(line, state):
    i, n = 0, len(line)
    while i < n:
        if state["block"]:
            end = line.find("*/", i)
            if end == -1:
                return False
            state["block"] = False
            i = end + 2
            continue
        if state["triple"]:
            end = line.find('"""', i)
            if end == -1:
                return False
            state["triple"] = False
            i = end + 3
            continue
        if state["raw"]:
            end = line.find('"' + "#" * state["raw"], i)
            if end == -1:
                return False
            state["raw"] = 0
            i = end + 1
            continue
        c = line[i]
        if c == '"':
            if line.startswith('"""', i):
                state["triple"] = True
                i += 3
                continue
            i += 1
            while i < n:
                if line[i] == "\\":
                    i += 2
                    continue
                if line[i] == '"':
                    i += 1
                    break
                i += 1
            continue
        if c == "r" and i + 1 < n and line[i + 1] in ('"', "#"):
            j = i + 1
            h = 0
            while j < n and line[j] == "#":
                h += 1
                j += 1
            if j < n and line[j] == '"':
                state["raw"] = h
                i = j + 1
                continue
        if c == "'":
            m = re.match(r"'(\\.|[^'\\])'", line[i:])
            if m:
                i += m.end()
                continue
        if line.startswith("//", i):
            return True
        if line.startswith("/*", i):
            if line.find("*/", i + 2) == -1:
                state["block"] = True
            return True
        i += 1
    return False

hits = []
for root, exts in (("src", (".rs",)), ("SwiftApp", (".swift",))):
    for p in Path(root).rglob("*"):
        if p.suffix not in exts:
            continue
        state = {"block": False, "triple": False, "raw": 0}
        for ln, line in enumerate(p.read_text(errors="ignore").splitlines(), 1):
            if scan_line(line, state):
                hits.append(f"{p}:{ln}: {line.strip()[:120]}")
print("\n".join(hits))
PY
)"
if [ -z "$hits" ]; then
    pass "src/ 与 SwiftApp/ 无注释（字符串内的 // 与 /* 不计）"
else
    fail "代码里不写注释（规则见 CLAUDE.md「行为约定」）："
    printf '%s\n' "$hits" | sed 's/^/    /'
fi

section G003 "不存在 clipboard_init"
hits="$(grep -rnw 'clipboard_init' SwiftApp src/ffi SwiftApp/CopyAttach-Bridging-Header.h 2>/dev/null || true)"
if [ -n "$hits" ]; then
    fail "初始化 FFI 只有 clipboard_init_with_threshold_and_favorites，不存在 clipboard_init："
    printf '%s\n' "$hits" | sed 's/^/    /'
elif ! grep -q 'clipboard_init_with_threshold_and_favorites' SwiftApp/CopyAttach-Bridging-Header.h; then
    fail "Bridging Header 缺少 clipboard_init_with_threshold_and_favorites"
else
    pass "只存在 clipboard_init_with_threshold_and_favorites"
fi

section G004 "产品代码禁用 mmap"
bad_mmap="$(grep -rnE '(mmap_size[[:space:]]*=|pragma_update[^;]*mmap_size)' src --include='*.rs' | grep -vE '^src/(tests|bench_tests|stress)/' | grep -vE 'mmap_size[[:space:]]*=[[:space:]]*0[[:space:]]*;' || true)"
if [ -n "$bad_mmap" ]; then
    fail "产品代码的 mmap_size 必须精确等于 0（只允许 src/db/schema.rs 的 PRAGMA mmap_size = 0;，不要用 pragma_update）："
    printf '%s\n' "$bad_mmap" | sed 's/^/    /'
elif ! grep -q 'PRAGMA mmap_size = 0;' src/db/schema.rs; then
    fail "src/db/schema.rs 缺少 PRAGMA mmap_size = 0;"
else
    pass "产品代码只有 PRAGMA mmap_size = 0;"
fi

section G005 "软删除用 clipboard_deleted 侧表，clipboard_history 不得有 deleted_at 列"
hist_block="$(awk '/CREATE TABLE IF NOT EXISTS clipboard_history/{f=1} f{print} f&&/\);/{exit}' src/db/schema.rs)"
alter_deleted="$(python3 - <<'PY'
import re
from pathlib import Path
for p in Path("src").rglob("*.rs"):
    s = p.read_text(errors="ignore")
    for m in re.finditer(r"ALTER\s+TABLE\s+(?:IF\s+EXISTS\s+)?clipboard_history\b(.*?);", s, re.S | re.I):
        if "deleted_at" in m.group(1):
            print(f"{p}: ALTER TABLE clipboard_history … deleted_at")
PY
)"
if printf '%s' "$hist_block" | grep -q 'deleted_at' || [ -n "$alter_deleted" ]; then
    fail "clipboard_history 表定义出现 deleted_at 列——软删除必须用 clipboard_deleted 侧表（整行重写会读写 blob）"
elif ! grep -q 'CREATE TABLE IF NOT EXISTS clipboard_deleted' src/db/schema.rs; then
    fail "src/db/schema.rs 缺少 clipboard_deleted 侧表"
else
    pass "clipboard_history 无 deleted_at 列，clipboard_deleted 侧表存在"
fi

section G006 "Phase 2 图片队列保持单槽有界"
bad_chan="$(grep -rnE 'unbounded_channel|unbounded\(\)|mpsc::channel\b' src --include='*.rs' || true)"
p2_other="$(grep -nE 'sync_channel|mpsc::channel' src/monitor.rs | grep -vF 'mpsc::sync_channel::<ImagePhase2Job>(1)' || true)"
if [ -n "$bad_chan" ] || [ -n "$p2_other" ]; then
    fail "Phase 2 是单 worker + 单槽有界队列，必须是 mpsc::sync_channel::<ImagePhase2Job>(1)，不要改回无界或增大容量："
    printf '%s\n%s\n' "$bad_chan" "$p2_other" | sed '/^$/d; s/^/    /'
elif ! grep -qF 'mpsc::sync_channel::<ImagePhase2Job>(1)' src/monitor.rs; then
    fail "src/monitor.rs 缺少 mpsc::sync_channel::<ImagePhase2Job>(1)"
else
    pass "Phase 2 单槽有界队列"
fi

section G007 "不调用 malloc_zone_pressure_relief"
hits="$(grep -rn 'malloc_zone_pressure_relief' src SwiftApp --include='*.rs' --include='*.swift' || true)"
if [ -z "$hits" ]; then
    pass "无 malloc_zone_pressure_relief"
else
    fail "不要加 malloc_zone_pressure_relief（实测收不回任何东西）："
    printf '%s\n' "$hits" | sed 's/^/    /'
fi

section G008 "版本号只允许改 patch"
version="$(sed -n 's/^version = "\([^"]*\)".*/\1/p' Cargo.toml | head -1)"
tag="$(git tag --list 'v[0-9]*' --sort=-v:refname | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
source="git tag"
base="${version%-dev}"
if [ -z "$tag" ]; then
    prev="$(grep -E '^## \[[0-9]+\.[0-9]+\.[0-9]+\]' CHANGELOG.md | sed -E 's/^## \[([^]]+)\].*/\1/' | awk -v cur="$base" '$0 != cur {print; exit}' || true)"
    if [ -n "$prev" ]; then
        tag="v$prev"
        source="CHANGELOG"
    fi
fi
if [ -z "$tag" ]; then
    fail "既无 release tag 也无 CHANGELOG 发布章节，无法校验版本只动 patch（当前 ${version}）"
else
    tver="${tag#v}"
    if [ "${base%.*}" = "${tver%.*}" ]; then
        pass "${version} 相对 ${source} ${tag}：major.minor 未变"
    elif [ "${ALLOW_VERSION_MINOR_BUMP:-0}" = "1" ]; then
        pass "${version} 相对 ${source} ${tag}：用户已指示改 minor（ALLOW_VERSION_MINOR_BUMP=1）"
    else
        fail "版本 ${version} 改了 major/minor（${source} ${tag}）。只允许改末尾 patch；若用户已明确指示联动，设 ALLOW_VERSION_MINOR_BUMP=1 重跑"
    fi
fi

section G009 "build.sh 保留签名身份过滤"
if grep -q 'Developer ID Application|Apple Development' build.sh; then
    pass "签名身份按 Developer ID Application|Apple Development 过滤"
else
    fail "build.sh 必须按 Developer ID Application|Apple Development 过滤取签名身份，不要取第一个 codesigning 身份"
fi

section G010 "SwiftApp/Info.plist 版本保持 0.0.0 占位"
plist_version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' SwiftApp/Info.plist 2>/dev/null || true)"
if [ "$plist_version" = "0.0.0" ]; then
    pass "Info.plist 的 CFBundleShortVersionString 是 0.0.0（由 build.sh 注入产物）"
else
    fail "SwiftApp/Info.plist 的 CFBundleShortVersionString 应为 0.0.0（唯一版本源是 Cargo.toml）：实际 $plist_version"
fi

section G011 "不重新引入 License Server"
hits="$(grep -rniE 'license[ _-]?server|licenseserver|license[ _-]?key|activation[ _-]?server' src SwiftApp --include='*.rs' --include='*.swift' || true)"
if [ -z "$hits" ]; then
    pass "无授权服务代码"
else
    fail "v0.108.0 起免费开源，不要重新引入授权代码："
    printf '%s\n' "$hits" | sed 's/^/    /'
fi

section G012 "预览解码走 Rust，不走 ImageIO"
hits="$(grep -rnE 'CGImageSource|ImageIO' SwiftApp/Backend/ImageDecode.swift SwiftApp/Preview --include='*.swift' || true)"
if [ -n "$hits" ]; then
    fail "预览解码走 Rust（clipboard_decode_preview_into 写入 IOSurface），不要在 Swift 侧用 ImageIO："
    printf '%s\n' "$hits" | sed 's/^/    /'
elif ! grep -q 'clipboard_decode_preview_into' SwiftApp/Backend/ImageDecode.swift; then
    fail "SwiftApp/Backend/ImageDecode.swift 未调用 clipboard_decode_preview_into"
else
    pass "ImageDecode.swift 走 Rust 预览解码"
fi

section G013 "测试脚本不覆盖 HOME"
hits="$(grep -rnE '(^|[[:space:]])HOME=' scripts perf stress_test.sh --include='*.sh' 2>/dev/null | grep -v '^scripts/guardrails.sh:' || true)"
if [ -z "$hits" ]; then
    pass "测试脚本只用 COPYATTACH_DATA_DIR 隔离"
else
    fail "测试脚本不覆盖 HOME（隔离数据库只用 COPYATTACH_DATA_DIR，覆盖 HOME 会让环境路径失真）："
    printf '%s\n' "$hits" | sed 's/^/    /'
fi

section G014 "写真实库用 sqlite3 .backup，不用 cp"
hits="$(grep -rnE '(^|[^[:alnum:]_])cp[[:space:]].*(\$DB_PATH|history\.db)' scripts stress_test.sh perf 2>/dev/null || true)"
if [ -z "$hits" ]; then
    pass "无 cp 复制真实库"
else
    fail "真实库备份/恢复必须用 sqlite3 .backup 并核对行数（cp 不处理 WAL，可能在运行中破坏库）："
    printf '%s\n' "$hits" | sed 's/^/    /'
fi

section G015 "feature-map ↔ verification profiles ↔ verify.sh 一致"
set +e
g15_out="$(python3 - <<'PY'
from scripts.verify import SCOPES, features, profiles
try:
    print(f'{len(features())} 行功能，验证配置完整，范围覆盖：{" ".join(SCOPES)}')
    profiles()
except ValueError as error:
    print(error)
    raise SystemExit(1)
PY
)"
g15_rc=$?
set -e
if [ "$g15_rc" -eq 0 ]; then
    pass "$g15_out"
else
    fail "feature-map、verification-profiles.json 与 verify.sh 的 scope 必须一一对应（新增/改名功能时同步两份配置）："
    printf '%s\n' "$g15_out" | sed 's/^/    /'
fi

section G016 "粘贴权限检查早于任何剪贴板写入"
set +e
g16_out="$(python3 - <<'PY'
import re
import sys
from pathlib import Path

src = Path('src/ffi/paste.rs').read_text()
m = re.search(r'fn prepare_paste_impl\([^)]*\)\s*->\s*c_int\s*\{', src, re.S)
if not m:
    print('未找到 prepare_paste_impl')
    sys.exit(1)
start = m.end() - 1
depth = 0
end = None
for i in range(start, len(src)):
    if src[i] == '{':
        depth += 1
    elif src[i] == '}':
        depth -= 1
        if depth == 0:
            end = i
            break
if end is None:
    print('prepare_paste_impl 函数体解析失败')
    sys.exit(1)
body = src[m.end():end]
permission = body.find('macos::check_permission()')
writes = [body.find(t) for t in ('cb.set_text(', 'macos::set_pasteboard_file_url(') if body.find(t) >= 0]
problems = []
if permission < 0:
    problems.append('prepare_paste_impl 缺少 macos::check_permission()')
if not writes:
    problems.append('prepare_paste_impl 未找到剪贴板写入调用')
if permission >= 0 and writes and permission > min(writes):
    problems.append('macos::check_permission() 位于剪贴板写入之后（未授权时不得先写剪贴板）')
if 'pending_self_write.lock()' not in body:
    problems.append('prepare_paste_impl 写入后未设置 pending_self_write（会二次捕获）')
if problems:
    print('\n'.join(problems))
    sys.exit(1)
print('prepare_paste_impl：权限检查在写入之前，写入后设置 pending_self_write')
PY
)"
g16_rc=$?
set -e
if [ "$g16_rc" -eq 0 ]; then
    pass "$g16_out"
else
    fail "粘贴路径破坏权限顺序或自写抑制（权限检查必须早于任何剪贴板写入）："
    printf '%s\n' "$g16_out" | sed 's/^/    /'
fi

section G017 "双架构 macOS 13.3 构建与 DMG 命名"
if [ "$(grep '^MIN_MACOS=' build.sh)" = 'MIN_MACOS="13.3"' ] &&
   grep -Fq 'MACOSX_DEPLOYMENT_TARGET="${MIN_MACOS}" cargo build --release --target "${RUST_TARGET}"' build.sh &&
   grep -Fq -- '-target "${ARCH}-apple-macosx${MIN_MACOS}"' build.sh &&
   ! grep -Eq '(arm64|x86_64)-apple-macosx' build.sh &&
   grep -Fq 'ARCH=$(lipo -archs "${APP_PATH}/Contents/MacOS/CopyAttach")' build/package_dmg.sh &&
   ! grep -Eq 'uname[[:space:]]+-m' build/package_dmg.sh; then
    pass "Swift 与 Rust 共用 13.3，DMG 读取产物架构"
else
    fail "构建必须使用 ARCH 和 MIN_MACOS=13.3，DMG 必须从 lipo 读取架构"
fi

section G018 "会弹窗/干扰画面的实机测试脚本经 npcua 在 cua_agent 运行"
g18_hits="$(python3 - <<'PY'
import re
from pathlib import Path

targets = sorted(Path("scripts/stress").glob("*.sh")) + sorted(Path("perf").glob("*.sh")) + [Path("stress_test.sh")]
patterns = [
    ("主用户剪贴板读写", re.compile(r"(?:^|[|;&\x60(]\s*)(?:pbcopy|pbpaste)\b")),
    ("主用户直接启动 App", re.compile(r"(?:^|[|;&]\s*)open\s+[^\n]*(?:\$APP|CopyAttach\.app)")),
    ("主用户直接执行二进制", re.compile(r"(?:^|[|;&]\s*)(?:COPYATTACH_\w+=\S+\s+)*(?:nohup\s+)?\"?\$BIN\"?\b")),
    ("主用户杀进程或启停旧函数", re.compile(r"(?:^|[|;&]\s*)(?:killall\s+CopyAttach|pkill\b[^\n]*(?:CopyAttach|\$BIN)|quit_app\b|relaunch_real\b)")),
    ("修改主用户 defaults", re.compile(r"(?:^|[|;&]\s*)defaults\s+write\s+cc\.wonaren\.copyattach\b")),
]
hits = []
for p in targets:
    if not p.is_file():
        continue
    for ln, raw in enumerate(p.read_text(errors="ignore").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        for reason, rx in patterns:
            if rx.search(line):
                hits.append(f"{p}:{ln}: [{reason}] {line[:120]}")
print("\n".join(hits))
PY
)"
if [ -z "$g18_hits" ]; then
    pass "需打开弹窗/驱动实机 App 的压测与性能脚本均经 npcua 在 cua_agent 运行，不干扰主用户画面"
else
    fail "需打开弹窗/启动实机 App 的脚本不得在主用户直接 open App、执行 \$BIN、杀主用户进程或写主用户剪贴板（必须经 scripts/stress/npcua_driver.py 在 cua_agent 运行）："
    printf '%s\n' "$g18_hits" | sed 's/^/    /'
fi

section G019 "numericText 不配 drawingGroup 且启动时应用 FontCacheGuard 上限"
g19_dg="$(grep -rn '\.drawingGroup(' SwiftApp --include='*.swift' || true)"
if [ -n "$g19_dg" ]; then
    fail "不要给 SwiftUI 视图加 .drawingGroup()（切 Metal 会带来 +40MB 瞬时峰值；numericText 滞留由 FontCacheGuard.applyCap() 根治）："
    printf '%s\n' "$g19_dg" | sed 's/^/    /'
elif ! grep -q 'FontCacheGuard\.applyCap(' SwiftApp/App/AppDelegate.swift; then
    fail "SwiftApp/App/AppDelegate.swift 缺少 FontCacheGuard.applyCap() 启动压限"
else
    pass "无 .drawingGroup()，AppDelegate 已调用 FontCacheGuard.applyCap()"
fi

printf '\n通过 %d，失败 %d\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
