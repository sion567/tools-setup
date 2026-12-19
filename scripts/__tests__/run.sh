#!/usr/bin/env bash
# ============================================================
# run.sh —— 跑 scripts/__tests__/ 里的全部脚本单元测试
#
#   bash scripts/__tests__/run.sh          # 全部
#   bash scripts/__tests__/run.sh kvm      # 只跑文件名含 kvm 的
#
# 每个测试文件（*.bash）在独立的 bash 进程里跑，互不影响；任一失败则退出码非 0。
# 这些测试不碰系统、不联网：系统命令全部由桩替代（见 lib.sh）。
# ============================================================
cd "$(dirname "$0")" || exit 1

rc=0
ran=0
for f in *.bash; do
    if [ -n "${1:-}" ]; then
        case "$f" in *"$1"*) ;; *) continue ;; esac
    fi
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
