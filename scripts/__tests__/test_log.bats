#!/usr/bin/env bats
# 日志底座（tools/script-src/log.sh）的单元测试。
# 底座被 15 个脚本共用，它自己必须先被测住：这里直接加载规范源；各脚本的内嵌副本由
# t_log_module_parity 逐字比对。文件末尾「接入后的验收」三条在脚本接入后才有意义。
#
# 跑法与别的套件不同：log_init 会 exec 重定向 stdout、挂 EXIT trap、依赖 set -e 中止脚本，
# 而 run_fn 的子 shell 里 errexit 是关着的，所以示例都放进一个「和真实脚本同构」的夹具
# （set -Eeuo pipefail + ERR trap + die 钩子），用子进程 bash 跑（run_demo）。
# 不碰系统：现场采集的命令清单在用例里被替换成桩。运行: bash scripts/__tests__/run.sh test_log

source "$BATS_TEST_DIRNAME/bats-helper.sh"
ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
LOG_SRC="$ROOT/tools/script-src/log.sh"
export LOG_SRC
# command -v 只看桩目录，不受宿主机装了什么影响
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

# 真正的 sleep（lib.sh 把 sleep 换成了 no-op 桩）：心跳 / 实时性用例要用
real_sleep() { (PATH=/usr/bin:/bin; export PATH; exec sleep "$@"); }
evt_of() { cat "$LOG_DIR"/demo/*.evt; }       # 事件文件全文
log_of() { cat "$LOG_DIR"/demo/*.log; }       # 抄送文件全文
run_demo() { run_fn bash "$TMP_DIR/demo.sh" "$@"; }   # 其余参数=示例函数名与参数
term() { printf '%s\n' "$OUT" | sed '/^\[info\] log: /d'; }   # 终端输出去掉最后一行日志路径

stub fake-diag <<'EOF'
#!/usr/bin/env bash
echo "diag output from $1"
EOF
stub fake-login <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

setup() {
    export LOG_DIR="$TMP_DIR/logs"
    export HEARTBEAT_INTERVAL=0   # 默认关心跳：sleep 是 no-op 桩，开了会空转
    # 夹具：与真实脚本同构——set -Eeuo pipefail、ERR trap、die 第一行交给 log_on_die
    cat > "$TMP_DIR/demo.sh" <<'DEMO'
#!/usr/bin/env bash
set -Eeuo pipefail
VERSION="t"
# shellcheck disable=SC1090
source "$LOG_SRC"
die() {
    echo "[ERROR] $*" >&2
    log_on_die "$@"      # 文件：谁在哪一行 die + 现场；终端文案不变
    exit 1
}
on_error() {
    local rc=$1 cmd=$2 line=$3
    log_fail_resolve "$cmd" "$line" "${FUNCNAME[1]:-main}"
    cmd="$LOG_FAIL_CMD"; line="$LOG_FAIL_LINE"
    log_on_error "$rc" "$cmd" "$line"
    echo "[ERROR] demo aborted (exit code $rc) at line $line: $cmd" >&2
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR
# 现场采集只跑桩命令（真实清单会读宿主机的网络 / 服务状态）
_log_diag_cmds() { printf '%s\n' 'fake-diag one' 'fake-diag two' 'missing-diag-cmd'; }
# shellcheck disable=SC1090
source "$DEMO_FUNCS"
"$@"
DEMO
    cat > "$DEMO_FUNCS" <<'DEMOS'
_demo_ok() {
    log_init demo
    echo "plain echo line"
    echo "[STATUS] changed"
}
_demo_contract() {
    log_init demo
    echo "---RESULT-BEGIN---"
    echo "[STATUS] failed" >&2
    echo "---END---"
}
_demo_swallow() {
    log_init demo
    log_swallow "rm stale lock" bash -c 'echo "rm: cannot remove: busy" >&2; exit 1'
    echo "after"
}
_demo_cmd_fail() {
    log_init demo
    echo "before"
    log_cmd "pull pause" bash -c 'echo "pulling"; echo "ctr: failed to resolve reference" >&2; exit 7'
    echo "unreachable"
}
_demo_wrapped_fail() {
    log_init demo
    _demo_inner_fail
}
_demo_inner_fail() {
    log_cmd "apt-get install foo" bash -c 'echo "E: Unable to locate package foo" >&2; exit 100'
}
_demo_stale_pending() { # log_cmd 的失败被调用方接住（|| rc=$?），之后别的函数在 return "$rc" 上失败
    log_init demo
    log_cmd "apt-get install foo" bash -c 'exit 100' || rc=$?
    _demo_tail_fail
    echo "unreachable"
}
_demo_tail_fail() {
    local rc=5
    return "$rc"
}
_demo_slow() {
    log_init demo
    log_cmd "apt update" true
}
_demo_try() {
    log_init demo
    log_try "addon kube-proxy" bash -c 'echo "addon failed" >&2; exit 2'
    echo "continued"
}
_demo_probe() {
    log_init demo
    if log_probe "has flannel" bash -c 'echo "not found" >&2; exit 1'; then echo "yes"; else echo "no"; fi
}
_demo_mask() {
    log_init demo
    log_info "via http://proxyuser:topsecret@10.0.0.1:8888"
    log_cmd "login" fake-login --password hunter2 --token abc.def
    log_swallow "read stdin secrets" bash -c 'echo "__SECRET__vmpass=VmPass456"'
    log_chg write /etc/x "ok"
}
_demo_chg_before_init() { log_chg write /etc/a "ok"; }
_demo_ledger() {
    log_init demo
    log_chg write /etc/netplan/99-static-ip.yaml "ok (backup: none)"
}
_demo_die() {
    log_init demo
    log_diag_register net
    log_at_exit _cleanup            # 脚本自己的退出清理改成登记，不再挂 EXIT trap
    die "etcd pod not found"
}
_cleanup() { echo cleaned > "$TMP_DIR/cleaned"; }
_demo_abort() {                    # 没走 die、被 set -e 中止：走 ERR trap
    log_init demo
    log_diag_register net
    false
    echo "unreachable"
}
_demo_pipe() {                     # 管道两端的子 shell 会继承 EXIT trap，不该有副作用
    log_init demo
    printf 'a\nb\n' | grep -q a
    ( echo "in subshell" )
    echo "pipe ok"
}
_demo_live() {                     # 先出一行，等测试放行后再出一行：证明 log_cmd 下输出是实时的
    log_init demo
    log_cmd "long step" bash -c 'echo "first"; while [ ! -e "$TMP_DIR/go" ]; do /bin/sleep 0.02; done; echo "second"'
}
_demo_heartbeat() {
    log_init demo
    # 阻塞等测试放行（$TMP_DIR/go）：LOG_HB_POLL=1 下心跳按间隔递增，
    # 断言「≥2 行且递增」与并行负载解耦（负载只影响行数增速，不影响递增语义）
    log_cmd "silent apt" bash -c 'while [ ! -e "$TMP_DIR/go" ]; do /bin/sleep 0.05; done'
}
_demo_try_heartbeat() {
    log_init demo
    log_try "silent firmware" bash -c 'while [ ! -e "$TMP_DIR/go" ]; do /bin/sleep 0.05; done'
}
_demo_trace() {
    TRACE=1
    log_init demo
    x=1
    echo "visible"
}
_demo_net() {
    log_init demo
    log_net "curl flannel" true
}
_demo_envproxy_only() {   # 只调 log_env_proxy：夹具自带 set -Eeuo pipefail，能抓「赋值失败中止」类回归
    log_init demo
    log_env_proxy probe
    echo "REACHED"
}
DEMOS
}
teardown() {
    rm -rf "$TMP_DIR"
}
DEMO_FUNCS="$TMP_DIR/demo-funcs.sh"
export DEMO_FUNCS

# ---------------------------------------------------------------- 底座行为
@test "t_log_transcript_captures_terminal_verbatim" {
    run_demo _demo_ok
    assert_eq 0 "$RC" "rc"
    assert_eq "plain echo line
[STATUS] changed" "$(term | sed -n '1,2p')" "terminal: own output unchanged"
    assert_eq 1 "$(printf '%s\n' "$OUT" | grep -c "^\[info\] log: $LOG_DIR/demo/")" "then exactly one log-path line"
    assert_eq "plain echo line" "$(log_of | sed -n '1p')" "transcript line 1 verbatim, no prefix"
    assert_eq "[STATUS] changed" "$(log_of | sed -n '2p')" "transcript line 2 verbatim, [STATUS] at line start"
    assert_eq 0 "$(log_of | grep -c '+\[')" "transcript carries no timestamps"
    assert_contains "# name: demo" "$(evt_of)" "event file has the header"
    assert_contains "exit  rc=0" "$(evt_of)" "event file ends with a conclusion line"
}

@test "t_log_contract_lines_untouched" {
    run_demo _demo_contract
    assert_eq 0 "$RC" "rc"
    assert_eq "---RESULT-BEGIN---
[STATUS] failed
---END---" "$(log_of | sed -n '1,3p')" "sentinels and [STATUS] pass through at line start, stderr merged in order"
    assert_eq "" "$ERR" "nothing left on stderr after log_init (merged into the transcript)"
}

@test "t_log_swallowed_error_is_in_log" {
    run_demo _demo_swallow
    assert_eq 0 "$RC" "swallowed failure does not abort"
    assert_eq "after" "$(term)" "terminal stays quiet"
    assert_contains "probe [rm stale lock] rc=1 :: bash -c" "$(evt_of)" "event file has the label and the command"
    assert_contains "| rm: cannot remove: busy" "$(evt_of)" "event file has the command output"
}

@test "t_log_cmd_failure_warns_and_propagates_rc" {
    run_demo _demo_cmd_fail
    assert_eq 7 "$RC" "set -e aborted the script with the failing command's status"
    assert_contains "pulling" "$OUT" "stdout of the command passed through"
    assert_contains "ctr: failed to resolve reference" "$OUT" "stderr of the command passed through"
    assert_contains "[warn] pull pause failed (exit=7," "$OUT" "terminal gets a one-line warning with the exit code"
    assert_eq 0 "$(printf '%s\n' "$OUT" | sed -n '/^unreachable/p' | wc -l)" "script did not continue past the failed log_cmd"
    assert_contains "run   [pull pause]" "$(evt_of)" "event file has the start line"
    assert_contains "done  [pull pause] rc=7" "$(evt_of)" "event file has the result line"
    assert_contains "abort rc=7 at line" "$(evt_of)" "ERR trap hook recorded the abort"
    assert_contains "exit  rc=7" "$(evt_of)" "conclusion line records the exit code"
}

@test "t_log_cmd_failure_reports_real_command_and_call_site" {
    run_demo _demo_wrapped_fail
    assert_eq 100 "$RC" "failing command status propagates"
    assert_contains "at line demo-funcs.sh:" "$OUT" "points at the real call site instead of the module line"
    assert_contains "(_demo_inner_fail)" "$OUT" "names the calling function"
    assert_contains "bash -c" "$OUT" "shows the real command text"
    assert_contains "Unable to locate package foo" "$OUT" "command output still visible"
    assert_not_contains 'return "$rc"' "$OUT" "does not report the module's return line"
    assert_contains "abort rc=100 at line demo-funcs.sh:" "$(evt_of)" "event log carries the real call site"
    assert_contains "(_demo_inner_fail)" "$(evt_of)" "event log names the calling function"
}

@test "t_log_fail_resolve_ignores_stale_log_cmd_failure" {
    # 被接住的 log_cmd 失败会留下 PENDING 标志；之后任何函数里字面为 return "$rc" 的失败，
    # 不能被换成那条旧命令（只换「确实发生在 log_cmd 里的 return」）
    run_demo _demo_stale_pending
    assert_eq 5 "$RC" "the later failure's status propagates"
    assert_contains "aborted (exit code 5)" "$OUT" "reports the real failure"
    assert_not_contains "bash -c exit 100" "$OUT" "the handled log_cmd failure's command is not reported as the abort cause"
    assert_contains ": return " "$OUT" "the abort names the command that actually failed"
}

@test "t_log_cmd_records_duration_and_warns_slow" {
    LOG_SLOW_SECS=0 run_demo _demo_slow
    assert_eq 0 "$RC" "rc"
    assert_contains "[warn] apt update slow: took 0s (threshold 0s)" "$OUT" "slow command is flagged on the terminal"
    assert_contains "done  [apt update] rc=0 0s" "$(evt_of)" "event line carries the duration"
}

@test "t_log_try_continues_but_warns" {
    run_demo _demo_try
    assert_eq 0 "$RC" "log_try never aborts"
    assert_contains "[warn] addon kube-proxy failed (exit=2," "$OUT" "terminal gets the warning"
    assert_contains "continued" "$OUT" "script continued"
    assert_contains "done  [addon kube-proxy] rc=2" "$(evt_of)" "event file records the failure"
}

# log_try 也包长命令（内核固件 664MB 下载实测被无输出看门狗杀过）：与 log_cmd 同心率
@test "t_log_try_heartbeat_when_silent" {
    stub sleep <<'EOF'
#!/usr/bin/env bash
exec /bin/sleep "$@"
EOF
    export HEARTBEAT_INTERVAL=2 LOG_HB_POLL=1
    ( bash "$TMP_DIR/demo.sh" _demo_try_heartbeat ) >"$TMP_DIR/hb-out" 2>&1 &
    local pid=$!
    real_sleep 6
    : > "$TMP_DIR/go"
    wait "$pid"
    local hb n1 n2
    hb="$(grep -oE 'still running: silent firmware \([0-9]+s without output\)' "$TMP_DIR/hb-out" || true)"
    assert_contains "still running: silent firmware (2s without output)" "$hb" "log_try gets heartbeats too"
    n1="$(printf '%s\n' "$hb" | sed -n '1s/.*(\([0-9]*\)s.*/\1/p')"
    n2="$(printf '%s\n' "$hb" | sed -n '2s/.*(\([0-9]*\)s.*/\1/p')"
    [ -n "$n1" ] && [ -n "$n2" ] && [ "$n2" -gt "$n1" ] || { echo "  FAIL [heartbeats must grow] got: $hb" >&2; return 1; }
}

@test "t_log_probe_returns_rc_and_stays_quiet" {
    run_demo _demo_probe
    assert_eq 0 "$RC" "rc"
    assert_eq "no" "$(term)" "terminal only shows the caller's own output"
    assert_contains "probe [has flannel] rc=1" "$(evt_of)" "event file records the probe"
    assert_contains "| not found" "$(evt_of)" "event file records the probe output"
}

@test "t_log_masks_credentials" {
    run_demo _demo_mask
    assert_contains "info] via http://proxyuser:***@10.0.0.1:8888" "$(evt_of)" "event file masks the URL password"
    assert_contains "run   [login] fake-login --password *** --token ***" "$(evt_of)" "password / token values masked in command lines"
    assert_contains "[redacted: contains __SECRET__]" "$(evt_of)" "lines carrying __SECRET__ are replaced"
    assert_eq 0 "$(evt_of | grep -c 'topsecret\|hunter2\|abc\.def\|VmPass456')" "raw secrets never reach the event file"
    assert_contains "topsecret" "$OUT" "log_info does not alter what the caller prints (masking is the file's job)"
    assert_eq "[chg] write /etc/x -> ok" "$(term | sed -n '2p')" "log_chg prints one terminal line"
    assert_eq 0 "$(grep -c 'topsecret\|VmPass456' "$LOG_DIR/changes.log")" "ledger is masked too"
}

@test "t_log_chg_ledger_appends_across_runs" {
    run_demo _demo_chg_before_init                # 还没 log_init：不能报错，也不写台账
    assert_eq 0 "$RC" "rc (before log_init)"
    assert_eq "" "$(ls "$LOG_DIR/changes.log" 2>/dev/null)" "no ledger before log_init"
    run_demo _demo_ledger
    assert_eq 0 "$RC" "rc (run 1)"
    run_demo _demo_ledger
    assert_eq 0 "$RC" "rc (run 2)"
    assert_eq 2 "$(grep -c ' demo write /etc/netplan/99-static-ip.yaml -> ok (backup: none)$' "$LOG_DIR/changes.log")" "ledger has one line per run"
    assert_contains "chg   write /etc/netplan/99-static-ip.yaml -> ok (backup: none)" "$(evt_of)" "event file has the change"
}

@test "t_log_diag_on_die" {
    run_demo _demo_die
    assert_eq 1 "$RC" "die exits 1 as before"
    assert_contains "[ERROR] etcd pod not found" "$OUT" "die's own terminal text unchanged"
    assert_contains "die  etcd pod not found (at _demo_die-demo-funcs.sh:" "$(evt_of)" "event file records who called die and where"
    assert_contains "--- diag(net) begin ---" "$(evt_of)" "diag block starts"
    assert_contains "diag  rc=0 :: fake-diag one" "$(evt_of)" "diag runs the first command"
    assert_contains "| diag output from one" "$(evt_of)" "diag output is captured"
    assert_contains "diag  rc=127 :: missing-diag-cmd" "$(evt_of)" "a failing diag command is recorded, not fatal"
    assert_contains "--- diag(net) end ---" "$(evt_of)" "diag block ends"
    assert_eq "cleaned" "$(cat "$TMP_DIR/cleaned")" "functions registered with log_at_exit ran"
}

@test "t_log_diag_on_error_trap" {
    run_demo _demo_abort
    assert_eq 1 "$RC" "set -e abort exits 1"
    assert_eq "" "$(printf '%s\n' "$OUT" | sed -n '/^unreachable/p')" "script did not continue"
    assert_contains "[ERROR] demo aborted (exit code 1) at line" "$OUT" "on_error's own terminal text unchanged"
    assert_contains "abort rc=1 at line" "$(evt_of)" "log_on_error recorded the abort"
    assert_contains "--- diag(net) begin ---" "$(evt_of)" "diag collected on ERR trap too"
}

@test "t_log_pipeline_subshells_have_no_side_effects" {
    run_demo _demo_pipe
    assert_eq 0 "$RC" "rc"
    assert_eq "in subshell
pipe ok" "$(term)" "no stray output from subshells inheriting the EXIT trap"
    assert_eq 1 "$(log_of | grep -c '^\[info\] log: ')" "the log-path line is printed exactly once"
    assert_eq 1 "$(evt_of | grep -c '^.*\[+[0-9]*s\] exit  rc=')" "exactly one conclusion line"
}

@test "t_log_live_output_under_log_cmd" {
    local f="" i
    ( bash "$TMP_DIR/demo.sh" _demo_live ) 3>&- &
    for i in $(seq 1 100); do
        f="$(ls "$LOG_DIR"/demo/*.log 2>/dev/null | sed -n '1p')"
        if [ -n "$f" ] && grep -q '^first$' "$f" 2>/dev/null; then break; fi
        real_sleep 0.05
    done
    assert_contains "first" "$(cat "$f" 2>/dev/null)" "first line arrived while the command was still blocked"
    : > "$TMP_DIR/go"
    wait
    assert_contains "second" "$(cat "$f")" "second line arrived after the command finished"
}

@test "t_log_cmd_heartbeat_when_silent" {
    stub sleep <<'EOF'
#!/usr/bin/env bash
exec /bin/sleep "$@"
EOF
    export HEARTBEAT_INTERVAL=2 LOG_HB_POLL=1
    # 后台跑阻塞型 demo，8 秒后放行（LOG_HB_POLL 只收整数，1s 一醒）：
    # idle 会到 6~8，产出 ≥3 行心跳且递增——并行负载 2 倍慢也不至于少于 2 行
    ( bash "$TMP_DIR/demo.sh" _demo_heartbeat ) >"$TMP_DIR/hb-out" 2>&1 &
    local pid=$!
    real_sleep 8
    : > "$TMP_DIR/go"
    wait "$pid"
    # 心跳显示「距上次输出的累计静默秒数」：多行心跳秒数严格递增（此前每行都重置成
    # 间隔值，看不出静默了多久）
    local hb n1 n2
    hb="$(grep -oE 'still running: silent apt \([0-9]+s without output\)' "$TMP_DIR/hb-out" || true)"
    assert_contains "still running: silent apt (" "$hb" "a silent command gets heartbeat lines"
    local lines
    lines="$(printf '%s\n' "$hb" | grep -c .)"
    [ "$lines" -ge 2 ] || { echo "  FAIL [need >=2 heartbeats] got $lines: $hb" >&2; return 1; }
    n1="$(printf '%s\n' "$hb" | sed -n '1s/.*(\([0-9]*\)s.*/\1/p')"
    n2="$(printf '%s\n' "$hb" | sed -n '2s/.*(\([0-9]*\)s.*/\1/p')"
    [ -n "$n1" ] && [ -n "$n2" ] && [ "$n2" -gt "$n1" ] || { echo "  FAIL [heartbeats must grow] got: $hb" >&2; return 1; }
}

@test "t_log_trace_goes_to_event_file_only" {
    run_demo _demo_trace
    assert_contains "visible" "$(term)" "TRACE=1 keeps the terminal clean"
    assert_eq "" "$(printf '%s\n' "$OUT" | sed -n '/^+/p')" "no xtrace line reaches the terminal"
    assert_contains "demo-funcs.sh:" "$(evt_of | sed -n '/^+\[[0-9]*s\] /p')" "TRACE=1 writes xtrace lines (with relative seconds, file:line:function) into the event file"
}

@test "t_log_disabled_without_log_dir" {
    LOG_DIR="" run_demo _demo_ok
    assert_eq 0 "$RC" "rc (LOG_DIR empty)"
    assert_eq "plain echo line
[STATUS] changed" "$(term)" "no extra terminal output when logging is off"
    : > "$TMP_DIR/afile"
    LOG_DIR="$TMP_DIR/afile/logs" run_demo _demo_ok     # 目录建不出来：静默降级
    assert_eq 0 "$RC" "rc (LOG_DIR not creatable)"
    assert_eq "plain echo line
[STATUS] changed" "$(term)" "unwritable LOG_DIR: script runs on, nothing added to the terminal"
}

@test "t_log_events_only_mode" {
    LOG_TEE=0 run_demo _demo_ok
    assert_eq 0 "$RC" "rc"
    assert_eq "plain echo line
[STATUS] changed" "$(term)" "LOG_TEE=0 adds no terminal line"
    assert_eq 0 "$(ls "$LOG_DIR"/demo/*.log 2>/dev/null | wc -l)" "no transcript file"
    assert_eq 1 "$(ls "$LOG_DIR"/demo/*.evt | wc -l)" "event file still written"
}

@test "t_log_rotation_keeps_newest_runs" {
    local d="$LOG_DIR/demo" i
    mkdir -p "$d"
    for i in 20000101-000000-1 20000102-000000-2 20000103-000000-3; do : > "$d/$i.log"; : > "$d/$i.evt"; done
    LOG_KEEP=3 run_demo _demo_ok
    assert_eq 0 "$RC" "rc (run 1)"
    assert_eq 3 "$(ls "$d"/*.evt | wc -l)" "run 1: LOG_KEEP=3 rotates the 3 fake runs + current down to 3"
    assert_eq "" "$(ls "$d"/20000101-* 2>/dev/null)" "run 1: oldest fake run removed"
    LOG_KEEP=3 run_demo _demo_ok
    assert_eq 0 "$RC" "rc (run 2)"
    assert_eq 3 "$(ls "$d"/*.evt | wc -l)" "run 2: still 3"
    assert_eq "" "$(ls "$d"/20000102-* 2>/dev/null)" "run 2: next oldest removed"
    assert_eq 1 "$(ls "$d"/20000103-000000-3.evt | wc -l)" "newer fake runs survive"
}

@test "t_log_env_proxy_records_session_and_file" {
    export ENV_PROXY_FILE="$TMP_DIR/env"
    printf '%s\n' 'http_proxy="http://fileuser:filepass@10.0.0.9:3128"' 'no_proxy="localhost,10.0.0.0/8"' > "$ENV_PROXY_FILE"
    export http_proxy=http://sessproxy:8080 no_proxy=localhost,127.0.0.1
    run_demo _demo_net
    assert_eq 0 "$RC" "rc"
    assert_contains "proxy [curl flannel] session: http_proxy=http://sessproxy:8080 https_proxy= no_proxy=localhost,127.0.0.1 |" "$(evt_of)" "session proxy recorded"
    assert_contains "file($ENV_PROXY_FILE): http_proxy=\"http://fileuser:***@10.0.0.9:3128\" no_proxy=\"localhost,10.0.0.0/8\"" "$(evt_of)" "env-file proxy recorded, password masked"
    assert_contains "run   [curl flannel] true" "$(evt_of)" "log_net still runs the command through log_cmd"
}

@test "t_log_env_proxy_empty_env_file_survives_errexit" {
    # 回归：环境文件里一行代理都没有（没跑过代理接入的直连机器）时，grep 无匹配返回 1，
    # set -e + pipefail 会把整条赋值判失败、直接中止脚本。run_fn 的子 shell 不开 -e 抓不到，
    # 所以走 demo 夹具（自带 set -Eeuo pipefail 的真实 bash）实跑。
    export ENV_PROXY_FILE="$TMP_DIR/env_empty"
    : > "$ENV_PROXY_FILE"
    run_demo _demo_envproxy_only
    assert_eq 0 "$RC" "rc (empty env file must not abort the script)"
    assert_contains "REACHED" "$OUT" "script keeps running after log_env_proxy"
    assert_contains "proxy [probe] session:" "$(evt_of)" "event line written even with nothing to record"
    assert_contains "| file($ENV_PROXY_FILE):" "$(evt_of)" "empty file section still recorded"
}

# ---------------------------------------------------------------- 接入后的验收
@test "t_log_module_parity" {
    local s n out
    for s in "$SCRIPTS_DIR"/*.sh; do
        s="${s##*/}"
        n="$(grep -c '^# >>> LOG-MODULE-BEGIN' "$SCRIPTS_DIR/$s" || true)"
        assert_eq 1 "$n" "$s has the LOG-MODULE block"
        out="$TMP_DIR/log-$s"
        awk '/^# >>> LOG-MODULE-BEGIN/ { on = 1; next } /^# <<< LOG-MODULE-END/ { on = 0 } on' \
            "$SCRIPTS_DIR/$s" > "$out"
        if ! cmp -s "$LOG_SRC" "$out"; then
            echo "  FAIL [$BATS_TEST_DESCRIPTION] $s does not embed the canonical log module byte-for-byte" >&2
            return 1
        fi
    done
}

@test "t_log_every_script_calls_log_init_in_main" {
    local s n
    for s in "$SCRIPTS_DIR"/*.sh; do
        n="$(awk '/^main\(\) \{/ { on = 1; next } on && /^}/ { exit } on && /^[[:space:]]+log_init / { c++ } END { print c + 0 }' "$s")"
        assert_eq 1 "$n" "${s##*/}: main() calls log_init exactly once"
    done
}

@test "t_log_no_exit_trap_outside_module" {
    # log_init 靠 EXIT trap 收尾（结论行、退出事件、清理钩子）。脚本在 log_init 之后再挂 EXIT trap 会把它盖掉：
    # 清理一律用 log_at_exit 登记（export-images / gen-images 原来各有一个）。模块块里的 trap 不算。
    local s hits
    for s in "$SCRIPTS_DIR"/*.sh; do
        hits="$(awk '/^# >>> LOG-MODULE-BEGIN/ { skip = 1 }
                     !skip && /^[[:space:]]*trap / && /EXIT/ { print FILENAME ":" NR ": " $0 }
                     /^# <<< LOG-MODULE-END/ { skip = 0 }' "$s")"
        assert_eq "" "$hits" "${s##*/}: no EXIT trap outside the log module (use log_at_exit)"
    done
}

@test "t_log_gap_ratchet" {
    assert_rc0 "no log-gap metric is worse than scripts/__tests__/log-gaps.baseline" \
        bash "$ROOT/tools/log-gaps.sh" --check
}

@test "t_log_gap_ratchet_bites" {
    local repo="$TMP_DIR/repo" rc=0 out
    mkdir -p "$repo"
    cp -R "$ROOT/scripts" "$ROOT/tools" "$repo/"
    # 在副本里多塞一处「吞掉全部输出」，棘轮必须报出来（只动临时副本）
    printf '%s\n' 'make_gap_worse() {' '    true >/dev/null 2>&1' '}' >> "$repo/scripts/setup-time.sh"
    out="$(bash "$repo/tools/log-gaps.sh" --check 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] --check must fail when a metric gets worse (out: $out)" >&2
        return 1
    fi
    assert_contains "[FAIL] setup-time" "$out" "the regression is reported for the right script"
}
