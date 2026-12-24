#!/usr/bin/env bash
# ============================================================
# Bats 公共辅助：复用 lib.sh 的桩目录 / command -v 假查询表 /
# 脚本加载，但断言改为返回非零让 Bats 判红；run_fn 保持 OUT/ERR/RC 三分口径。
# 每个 @test 由 Bats 在独立进程里跑，lib.sh 会为它创建独立 TMP_DIR；
# teardown() 统一清理，桩与临时文件不会跨用例泄漏。
# 脱离会话的后台桩（如 setsid）必须关 fd 3（exec "$@" 3>&-），否则继承 Bats 的
# TAP 输出 fd，会让用例白等后台进程结束。
# ============================================================

# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# 与旧 load_script 相同，但源码加载完后恢复 -e：Bats 靠测试命令非零判失败，
# 断言返回非零后必须让用例立即结束。
bats_load_script() { # $1=scripts/ 下的文件名
    unset DEBUG
    # shellcheck disable=SC1090
    source "$SCRIPTS_DIR/$1"
    trap - ERR
    set -u
    set -o pipefail
    set -e
}

# 断言失败返回非零（不再累计 PASS/FAIL 计数，Bats 按用例计结果）
assert_eq() { # $1=期望值 $2=实际值 $3=说明
    if [ "$1" != "$2" ]; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] $3" >&2
        echo "       expected: [$1]" >&2
        echo "       actual  : [$2]" >&2
        return 1
    fi
}

# 断言 $2（文本）包含 $1（子串）
assert_contains() { # $1=子串 $2=文本 $3=说明
    case "$2" in
        *"$1"*) ;;
        *)
            echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] $3" >&2
            echo "       missing  : [$1]" >&2
            echo "       in       : [$2]" >&2
            return 1
            ;;
    esac
}

# 等价于旧 run_fn：分别收集 stdout / stderr / 退出码；
# 内部用 || 吞掉被测函数的预期非零退出码，避免触发 Bats 的 errexit。
run_fn() { # 其余参数=函数名与参数；结果写入 OUT / ERR / RC
    local rc=0
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    OUT=$( ("$@") 2>"$TMP_DIR/bats-stderr" ) || rc=$?
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    RC=$rc
# run_fn 的输出全局变量，由各测试套件读取
# shellcheck disable=SC2034
    ERR=$(cat "$TMP_DIR/bats-stderr")
    return 0
}

teardown() {
    rm -rf "$TMP_DIR"
}
