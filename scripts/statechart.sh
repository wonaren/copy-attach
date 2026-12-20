#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SKILL="${ROOT}/.agents/skills/statechart/scripts/statechart"
if [ ! -x "${SKILL}" ]; then
    echo "缺少 statechart skill：${SKILL}" >&2
    exit 2
fi

TLA_VERSION="1.7.4"
TLA_SHA256="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"
TLA_URL="https://github.com/tlaplus/tlaplus/releases/download/v${TLA_VERSION}/tla2tools.jar"

find_java() {
    local candidate
    for candidate in "$(command -v java 2>/dev/null || true)" \
        /opt/homebrew/opt/openjdk@21/bin/java \
        /opt/homebrew/opt/openjdk/bin/java \
        /opt/homebrew/opt/java/bin/java \
        /Library/Java/JavaVirtualMachines/*/Contents/Home/bin/java; do
        [ -n "${candidate}" ] || continue
        [ -x "${candidate}" ] || continue
        if "${candidate}" -version >/dev/null 2>&1; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    done
    return 1
}

if [ -n "${JAVA:-}" ]; then
    if ! "${JAVA}" -version >/dev/null 2>&1; then
        echo "JAVA 不可用：${JAVA}" >&2
        exit 2
    fi
    JAVA_BIN="${JAVA}"
else
    if ! JAVA_BIN="$(find_java)"; then
        echo "未找到可用 Java（需要 11 或更高）；安装 OpenJDK 或设置 JAVA=/path/to/java" >&2
        exit 2
    fi
fi
export JAVA="${JAVA_BIN}"

if [ -z "${TLA2TOOLS:-}" ]; then
    CACHE_DIR="${XDG_DATA_HOME:-${HOME}/.local/share}/copyattach-statechart"
    JAR="${CACHE_DIR}/tla2tools.jar"
    if [ ! -f "${JAR}" ]; then
        mkdir -p "${CACHE_DIR}"
        TMP_JAR="${JAR}.tmp.$$"
        if ! curl -fsSL --max-time 180 -o "${TMP_JAR}" "${TLA_URL}"; then
            rm -f "${TMP_JAR}"
            echo "下载 tla2tools.jar 失败：${TLA_URL}" >&2
            exit 2
        fi
        DIGEST="$(shasum -a 256 "${TMP_JAR}" | awk '{print $1}')"
        if [ "${DIGEST}" != "${TLA_SHA256}" ]; then
            rm -f "${TMP_JAR}"
            echo "tla2tools.jar 校验失败：${DIGEST}" >&2
            exit 2
        fi
        mv "${TMP_JAR}" "${JAR}"
    fi
    TLA2TOOLS="${JAR}"
    export TLA2TOOLS
elif [ ! -f "${TLA2TOOLS}" ]; then
    echo "TLA2TOOLS 不存在：${TLA2TOOLS}" >&2
    exit 2
fi

exec "${SKILL}" "$@"
