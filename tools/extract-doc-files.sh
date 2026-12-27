#!/usr/bin/env bash
# 从改进文档里把带 path= 标注的代码块抽回仓库（docs/脚本改进计划-POSIX日志与测试.md 的附录 A–C）。
# 用法: bash extract-doc-files.sh <文档> <仓库根目录>
#   path=<路径>            整文件写入（覆盖同名文件——先确认工作区干净）
#   path=<路径> append     追加到该文件末尾
# 注意：附录是文档定稿时的快照，实现已并入仓库并继续演进；重抽取会用旧内容**覆盖** HEAD。
# 只在对照 git diff 确认没有覆盖到新实现后，才把抽取结果留在工作区。
# 只用 POSIX awk（mawk / gawk / busybox 都能跑）。
set -Eeuo pipefail
doc=${1:?usage: extract-doc-files.sh <doc.md> <repo-root>}
root=${2:?usage: extract-doc-files.sh <doc.md> <repo-root>}
[ -f "$doc" ] || { echo "not found: $doc" >&2; exit 1; }
[ -d "$root" ] || { echo "not a directory: $root" >&2; exit 1; }

# 目标目录不存在时 awk 的 > 会直接失败；先把每个 path= 的父目录建出来
# （文档里没有任何 path= 块时 grep 无匹配，|| true 兜住 pipefail，让 END 报 extracted 0）
grep -oE '^````[a-z]+ path=[^ ]+' "$doc" | sed -E 's/^````[a-z]+ path=//' \
    | while IFS= read -r p; do mkdir -p "$(dirname "$root/$p")"; done || true

awk -v root="$root" '
    # 围栏开始：四个反引号 + 语言 + path=路径 [append]
    /^````[a-z]+ path=/ {
        tag = $0
        sub(/^````[a-z]+ path=/, "", tag)
        n = split(tag, f, /[ \t]+/)
        out = root "/" f[1]
        # awk 的 > 只在本次运行里第一次写到该文件时清空，之后都是追加；>> 永远追加
        if (!(n > 1 && f[2] == "append")) printf "" > out
        on = 1
        count++
        next
    }
    /^````$/ && on { on = 0; next }
    on { print >> out }
    END { printf "extracted %d blocks into %s\n", count, root }
' "$doc"
