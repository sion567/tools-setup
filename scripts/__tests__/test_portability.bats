#!/usr/bin/env bats
# 可移植性基线（docs/脚本改进计划-POSIX日志与测试.md §2.5）的静态用例：只读扫描 scripts/*.sh，不改任何文件。
# 三类用例：① 守住现状（今天就绿）；② 棘轮（数字只能降，降下来就改上限）；③ 红测——规则落地前 skip 并注明编号。
# 运行: bash scripts/__tests__/run.sh portability

source "$BATS_TEST_DIRNAME/bats-helper.sh"
ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
SCRIPTS="$ROOT/scripts"

# 去掉注释行和空行之后的代码行，带「文件名:行号:」前缀
_code_lines() { # $@=文件
    grep -nHvE '^[[:space:]]*(#|$)' "$@"
}

# ---------- ① 守住现状 ----------

# P14：bash 版本底线 4.0——4.2 及以后才有的写法一个都不该出现（新代码默认 POSIX 写法，见 §2.5 对照表）
@test "t_port_bash_floor_40" {
    local hits
    hits=$(_code_lines "$SCRIPTS"/*.sh \
        | grep -E 'declare -n|local -n|\$\{[A-Za-z_0-9]+@|declare -g|local -g|\[\[ -v |wait -n|%\([a-zA-Z]\)T|lastpipe' \
        || true)
    assert_eq "" "$hits" "bash 4.2+ constructs found"
}

# AGENTS.md：脚本一律 LF（离线拷贝 scripts/ 目录到 Linux 机器，CRLF 会让 shebang 和 heredoc 一起坏）
@test "t_port_lf_only" {
    local f
    for f in "$SCRIPTS"/*.sh; do
        assert_eq 0 "$(grep -c $'\r' "$f" || true)" "$(basename "$f"): CR bytes"
    done
}

# P2 的现状锚点：已有防呆段的 8 个脚本，段的位置（紧跟 shebang 注释）和 exec 行要一致。
# 日志底座的 log_header 也引用 $BASH_VERSION，所以只认「^if [ -z … ]; then」这一整行
@test "t_port_sh_guard_shape" {
    local f guard='if \[ -z "\${BASH_VERSION:-}" \]; then' n=0
    for f in "$SCRIPTS"/*.sh; do
        grep -q "^$guard\$" "$f" || continue
        n=$((n + 1))
        assert_eq 3 "$(grep -n "^$guard\$" "$f" | head -n1 | cut -d: -f1)" "$(basename "$f"): guard sits below the shebang comment"
        assert_eq 1 "$(grep -c "^$guard\$" "$f")" "$(basename "$f"): exactly one guard"
        assert_eq 'if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"' "$(grep -A1 "^$guard\$" "$f")" "$(basename "$f"): guard and exec lines"
    done
    assert_eq 15 "$n" "all 15 scripts carry the guard"
}

# P2 的验收：用 dash 调用时自动改用 bash 重跑，输出用法而不是语法错误。
# 只跑「--help 在任何写操作之前」的 4 个脚本；其余脚本的帮助路径有副作用，等 P2 补齐防呆段时一起加进来。
@test "t_port_reexec_under_dash" {
    command -v dash >/dev/null 2>&1 || skip "需要 dash（Debian/Ubuntu 的 /bin/sh）"
    local f out rc names="export-images import-images push-images sync-images"
    # 防呆之后是 bash 真跑：日志底座在非 root 下不落盘，这里再明确关一次
    export LOG_DIR=""
    for f in $names; do
        rc=0
        out=$(dash "$SCRIPTS/$f.sh" --help 2>&1) || rc=$?
        assert_eq 0 "$rc" "$f --help under dash: exit code"
        case "$out" in
            *[Uu]sage*|*用法*) ;;
            *)
                echo "  FAIL [$BATS_TEST_DESCRIPTION] $f: no usage printed; got:" >&2
                printf '%s\n' "$out" >&2
                return 1 ;;
        esac
        case "$out" in
            *"Syntax error"*|"*not found"*)
                echo "  FAIL [$BATS_TEST_DESCRIPTION] $f: dash error leaked: $out" >&2
                return 1 ;;
        esac
    done
}

# ---------- ② 棘轮 ----------

# P3：输出统一 printf。echo -e / echo -n 的处数只能降；改到 0 之后把这条换成 assert_eq 0
@test "t_port_echo_flags_ratchet" {
    local n
    n=$(_code_lines "$SCRIPTS"/*.sh | grep -cE '(^|[^-])echo (-e|-n)( |$)' || true)
    assert_eq 0 "${n:-0}" "echo -e/-n must be 0 (use printf)"
}

# ---------- ③ 红测：规则落地前 skip，编号见 §2.5 ----------

@test "t_port_shebang_parity" { # P1：15 个脚本 shebang 统一
    local f
    for f in "$SCRIPTS"/*.sh; do
        assert_eq '#!/usr/bin/env bash' "$(head -n1 "$f")" "$(basename "$f"): shebang"
    done
}

@test "t_port_sh_guard_parity" { # P2：15 个脚本防呆段逐字一致（含模板生成的 3 个产物）
    local f guard='# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi'
    for f in "$SCRIPTS"/*.sh; do
        assert_eq "$guard" "$(sed -n '2,5p' "$f")" "$(basename "$f"): guard block"
    done
}

@test "t_port_color_only_on_tty" { # P4：ANSI 颜色只在终端输出
    local f
    for f in "$SCRIPTS"/*.sh; do
        grep -qE '^[[:space:]]*(GREEN|RED|YELLOW|CYAN|NC)=.*\\033' "$f" || continue
        assert_eq 1 "$(grep -c 'if \[ -t 1 \]; then' "$f" || true)" "$(basename "$f"): color definitions are TTY-gated"
    done
}

@test "t_port_lc_all_on_sorted_pipes" { # P5：解析命令输出的 sort 管道一律加 LC_ALL=C
    local hits
    hits=$(_code_lines "$SCRIPTS"/*.sh | grep -E '\|[ ]*(LC_ALL=C[ ]+)?sort\b' | grep -v 'LC_ALL=C' || true)
    assert_eq "" "$hits" "sort pipelines without LC_ALL=C"
}

@test "t_port_deps_checked" {
    skip "P15 待处理：外部命令首次使用前 command -v（virt-install、systemctl、ip、curl、setsid、systemd-run…）"
}

@test "t_port_early_exit_pipes" { # P9：crictl ps -a 这类长输出不许 awk 提前 exit（上游 SIGPIPE 141）
    local hits
    hits=$(_code_lines "$SCRIPTS"/*.sh | grep -E 'crictl ps -a.*awk .*exit' || true)
    assert_eq "" "$hits" "crictl ps -a early-exit pipes"
}

@test "t_port_awk_dual_implementation" {
    skip "P6 / §4.9 I2：RHEL 家族目标是 gawk，全量只用 mawk 验过"
}
