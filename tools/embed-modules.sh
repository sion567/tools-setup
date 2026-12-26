#!/usr/bin/env bash
# ============================================================
# embed-modules.sh —— 把规范模块内嵌进各独立脚本
#
# 用法: bash tools/embed-modules.sh <retry|log> [--add]
#   <模块>  规范源是 tools/script-src/<模块>.sh
#   不带 --add：只刷新 scripts/ 下已经带「>>> XXX-MODULE-BEGIN」标记行的脚本
#   --add     对还没有该标记的独立脚本，在第一个函数定义之前插一对空标记行，再一起刷新
#
# 脚本按单文件分发（脚本内嵌进 exe，远端机器只有这一个文件），所以规范模块要整段复制进
# 每个独立脚本；逐字一致由 scripts/__tests__ 的 parity 用例把关，改了规范源就跑一遍本脚本。
# 生成物（setup-deb.sh / setup-rhel.sh / kvm-setup.sh）走模板占位符，由 gen-setup.sh 注入，这里不碰。
# 内容没变的文件不重写（避免无谓的 mtime 变化）。
# ============================================================
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/tools/script-src"
GENERATED="setup-deb.sh setup-rhel.sh kvm-setup.sh"

die() { echo "[ERROR] embed-modules.sh: $*" >&2; exit 1; }

[ $# -ge 1 ] || { sed -n '2,/^# =====*$/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; exit 1; }
name="$1"; shift
add=0
while [ $# -gt 0 ]; do
    case "$1" in
        --add) add=1; shift ;;
        *) die "unknown argument: $1" ;;
    esac
done
[ -s "$SRC/$name.sh" ] || die "missing canonical module: tools/script-src/$name.sh"
upper="$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')"
begin="# >>> $upper-MODULE-BEGIN (copied from tools/script-src/$name.sh; keep in sync) >>>"
end="# <<< $upper-MODULE-END <<<"

is_generated() {
    local g
    for g in $GENERATED; do [ "$1" = "$g" ] && return 0; done
    return 1
}

# 在第一个函数定义（行首 name() {）之前插一对空标记行；已经在别的模块块（如 RETRY）里的函数不算，
# 没有函数定义的文件跳过
add_markers() { # $1=文件
    local tmp="$1.tmp.$$"
    if ! grep -q '^[A-Za-z_][A-Za-z0-9_]*() *{' "$1"; then
        echo "[warn] no function definition found, markers not added: ${1#$ROOT/}"
        return 0
    fi
    awk -v begin="$begin" -v end="$end" '
        BEGIN { inmod = 0; done = 0 }
        /^# >>> [A-Z]+-MODULE-BEGIN/ { inmod = 1 }
        /^# <<< [A-Z]+-MODULE-END/ { inmod = 0; print; next }
        !inmod && !done && /^[A-Za-z_][A-Za-z0-9_]*\(\) *\{/ { print begin; print end; print ""; done = 1 }
        { print }
    ' "$1" > "$tmp"
    mv -f "$tmp" "$1"
}

# 标记块之间的内容整段换成规范源；标记行原样保留
refresh() { # $1=文件
    local tmp="$1.tmp.$$"
    awk -v begin="# >>> $upper-MODULE-BEGIN" -v end="# <<< $upper-MODULE-END" -v mod="$SRC/$name.sh" '
        index($0, begin) == 1 { print; while ((getline line < mod) > 0) print line; inblock = 1; next }
        inblock && index($0, end) == 1 { inblock = 0; print; next }
        !inblock { print }
    ' "$1" > "$tmp"
    if cmp -s "$1" "$tmp"; then
        rm -f "$tmp"
    else
        mv -f "$tmp" "$1"
        echo "[ok] embedded $name.sh -> ${1#$ROOT/}"
    fi
}

f=""
for f in "$ROOT"/scripts/*.sh; do
    is_generated "${f##*/}" && continue
    if ! grep -q "^# >>> $upper-MODULE-BEGIN" "$f"; then
        [ "$add" = "1" ] || continue
        add_markers "$f"
    fi
    refresh "$f"
done
