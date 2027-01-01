#!/usr/bin/env bash
# ============================================================
# run.sh —— 跑 scripts/__tests__/ 里的全部脚本单元测试
#
#   bash scripts/__tests__/run.sh          # 全部（并行跑，按文件名顺序输出结果）
#   bash scripts/__tests__/run.sh kvm      # 只跑文件名含 kvm 的（串行，输出即时可见）
#   bash scripts/__tests__/run.sh kvm --filter apt_wait   # 再按用例名过滤（透传 bats --filter）
#
# 套件按后缀分派：
#   *.bats —— Bats（bats-helper.sh 复用 lib.sh 的桩与 run_fn，输出 Bats TAP）
#   *.bash —— 旧自研 harness（lib.sh + t_* + finish，输出用例级 TAP；当前已全部迁完）
# .bats 需要 bats（WSL 下 apt 安装，当前基线 1.11.1）；Git Bash 未装 bats 时无法运行套件。
# 每个测试文件在独立进程里跑，互不影响；任一失败则退出码非 0。
# 这些测试不碰系统、不联网：系统命令全部由桩替代（见 lib.sh）。
#
# 全量以 WSL 为基线（29 套 Bats / 527 用例，约 35 秒）；Windows Git Bash 的进程创建很贵，
# 且未装 bats 时只能跑零个套件。各套件使用各自的 TMP_DIR/stub 目录（per-process mktemp），
# 彼此无共享状态，可以安全并行；结果按文件名顺序汇总输出，与串行一致。
# ============================================================
cd "$(dirname "$0")" || exit 1

shopt -s nullglob
files=()
while IFS= read -r f; do
    [ -n "$f" ] && files+=("$f")
done < <(printf '%s\n' *.bash *.bats | LC_ALL=C sort)

run_suite() { # $1=套件文件名；stdout/stderr 由调用方决定
    case "$1" in
        *.bats)
            if [ -n "$bats_filter" ]; then
                bats --formatter tap --filter "$bats_filter" "$1"
            else
                bats --formatter tap "$1"
            fi
            ;;
        *) bash "$1" ;;
    esac
}

need_bats_for() { # $1=套件文件名；.bats 且无 bats 时返回非 0
    case "$1" in
        *.bats)
            if ! command -v bats >/dev/null 2>&1; then
                echo "[ERROR] bats not found: .bats suites need WSL/Linux with bats (apt-get install -y bats)" >&2
                return 1
            fi
            ;;
    esac
    return 0
}

rc=0
ran=0
bats_filter=""
keyword=""
while [ $# -gt 0 ]; do
    case "$1" in
        --filter)
            [ $# -ge 2 ] || { echo "run.sh: --filter needs a PATTERN" >&2; exit 2; }
            bats_filter="$2"; shift 2 ;;
        --filter=*)
            bats_filter="${1#--filter=}"; shift ;;
        -h|--help)
            sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'
            exit 0 ;;
        *)
            keyword="$1"; shift ;;
    esac
done

if [ -z "$keyword" ]; then
    # 全量模式：先确认所需工具都在，避免每个 .bats 各报一遍
    for f in "${files[@]}"; do
        if ! need_bats_for "$f"; then
            exit 2
        fi
    done
    logdir="$(mktemp -d)" || exit 1
    trap 'rm -rf "$logdir"' EXIT
    declare -A pids=()
    for f in "${files[@]}"; do
        ran=$((ran + 1))
        run_suite "$f" >"$logdir/$f.log" 2>&1 &
        pids[$f]=$!
    done
    for f in "${files[@]}"; do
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
for f in "${files[@]}"; do
    case "$f" in *"$keyword"*) ;; *) continue ;; esac
    if ! need_bats_for "$f"; then
        exit 2
    fi
    ran=$((ran + 1))
    if ! run_suite "$f"; then
        rc=1
    fi
done
if [ "$ran" -eq 0 ]; then
    echo "no test file matches '$keyword'" >&2
    exit 2
fi
exit $rc
