#!/usr/bin/env bash
# ============================================================
# run.sh —— 跑 scripts/__tests__/ 里的全部脚本单元测试
#
#   bash scripts/__tests__/run.sh          # 全部（并行跑，按文件名顺序输出结果）
#   bash scripts/__tests__/run.sh kvm      # 只跑文件名含 kvm 的（串行，输出即时可见）
#
# 每个测试文件（*.bash）在独立的 bash 进程里跑，互不影响；任一失败则退出码非 0。
# 这些测试不碰系统、不联网：系统命令全部由桩替代（见 lib.sh）。
#
# 为什么全量要并行：Windows Git Bash 的进程创建很贵（fork 模拟），1017 条断言背后
# 是几千次 stub 子进程调用，串行全量要跑 5 分钟左右。各套件使用各自的 TMP_DIR/stub
# 目录（lib.sh 里 per-process mktemp），彼此无共享状态，可以安全并行；结果按文件名
# 顺序汇总输出，与串行一致。
# ============================================================
cd "$(dirname "$0")" || exit 1

rc=0
ran=0

if [ -z "${1:-}" ]; then
    # 全量模式：并行跑，逐文件收日志，按文件名顺序输出（与串行口径一致）
    logdir="$(mktemp -d)" || exit 1
    trap 'rm -rf "$logdir"' EXIT
    declare -A pids=()
    for f in *.bash; do
        ran=$((ran + 1))
        bash "$f" >"$logdir/$f.log" 2>&1 &
        pids[$f]=$!
    done
    for f in *.bash; do
        if wait "${pids[$f]}"; then
            cat "$logdir/$f.log"
        else
            cat "$logdir/$f.log"
            echo "^^ suite failed: $f" >&2
            rc=1
        fi
    done
    [ "$ran" -gt 0 ] || { echo "no test files found" >&2; exit 2; }
    exit $rc
fi

# 过滤模式：串行，输出即时可见（只跑一个套件，并行没有收益）
for f in *.bash; do
    case "$f" in *"$1"*) ;; *) continue ;; esac
    ran=$((ran + 1))
    if ! bash "$f"; then
        rc=1
    fi
done
if [ "$ran" -eq 0 ]; then
    echo "no test file matches '$1'" >&2
    exit 2
fi
exit $rc
