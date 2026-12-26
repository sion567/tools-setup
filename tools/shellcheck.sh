#!/usr/bin/env bash
# ============================================================
# ShellCheck 基线：在 WSL/Linux 上检查脚本源码、生成物与测试脚本。
#   bash tools/shellcheck.sh          # 门禁：error / warning 都当失败（当前基线 0 error / 0 warning）
#   bash tools/shellcheck.sh --full   # 全量报告（info/style 仅提示）
# -s bash：tools/script-src/ 的片段没有 shebang，按 bash 方言检查，避免误报 SC2148。
# ============================================================
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

if ! command -v shellcheck >/dev/null 2>&1; then
    echo "[ERROR] shellcheck not found (WSL: sudo apt-get install -y shellcheck)" >&2
    exit 127
fi

shopt -s nullglob
files=(tools/*.sh tools/script-src/*.sh scripts/*.sh scripts/__tests__/*.sh scripts/__tests__/*.bash scripts/__tests__/*.bats)

if [ "${1:-}" = "--full" ]; then
    shift
    exec shellcheck -s bash "${files[@]}" "$@"
fi
exec shellcheck -s bash --severity=warning "${files[@]}"
