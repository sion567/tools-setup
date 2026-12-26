#!/usr/bin/env bats
# setup-ip.sh 的单元测试：参数解析、输入校验、改网络的"确认或回滚"兜底。全部走桩，
# 不碰系统、不联网。运行: bash scripts/__tests__/run.sh setup-ip

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-ip.sh

# 兜底的文件都落在临时目录；桩进程靠环境变量找到它
NET_GUARD_DIR="$TMP_DIR/guard"
export NET_GUARD_DIR
BACKUP_DIR="$TMP_DIR/backup"
# 被测还原脚本生成时读取的默认网卡
# shellcheck disable=SC2034
IFACE=ens18

# need_root 看 id -u
stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF

# 假的 systemd: 定时器"挂着"用一个标记文件表示——systemd-run 打标记，
# stop *.timer 清标记，is-active 看标记
stub systemd-run <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/systemd-run.log"
[ -z "${SYSTEMD_RUN_FAIL:-}" ] || exit 1
case "$1" in
  # 变更本体: 真的把它跑起来（真 systemd-run 是异步的，这里同步跑完即可）
  *-apply) exec "${@: -2}" ;;
esac
touch "$NET_GUARD_DIR/armed"
exit 0
EOF
stub systemctl <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/systemctl.log"
case "$1" in
  is-active)
    if [ -f "$NET_GUARD_DIR/armed" ]; then echo active; else echo inactive; exit 3; fi ;;
  stop) case "${2:-}" in *.timer) rm -f "$NET_GUARD_DIR/armed" ;; esac ;;
esac
exit 0
EOF
# 没有 setsid 的开发环境: 让桩直接变成要跑的命令。
# 关掉 fd 3：Bats 用它收集 TAP 输出，脱离会话的后台回滚进程若继承该 fd，
# Bats 会一直等到后台 sleep 结束才结束本用例（30s 无谓等待）。
stub setsid <<'EOF'
#!/usr/bin/env bash
exec "$@" 3>&-
EOF

# 假的 nmcli: ens18 上有一条 DHCP 连接（NM_NO_CON=1 时没有连接）
stub nmcli <<'EOF'
#!/usr/bin/env bash
U=11111111-2222-3333-4444-555555555555
case "$*" in
  "-t -f GENERAL.CONNECTION device show ens18") echo "Wired connection 1:ens18" ;;
  "-g GENERAL.CON-UUID device show ens18")     echo "$U" ;;
  "-g ipv4.method con show uuid $U")           echo auto ;;
  "-g ipv4.addresses con show uuid $U")        echo "" ;;
  "-g ipv4.gateway con show uuid $U")          echo "" ;;
  "-g ipv4.dns con show uuid $U")              echo "223.5.5.5,114.114.114.114" ;;
  "-g connection.autoconnect con show uuid $U") echo yes ;;
  "-g ipv4.never-default con show uuid $U")    echo no ;;
  *) echo "nmcli stub: unexpected $*" >&2; exit 2 ;;
esac
EOF

# 把 $1 当还原脚本正文，经 stdin 交给后面的函数（run_fn 起的是子 shell，函数都在）
with_body() { # $1=正文 其余=函数名与参数
    local body=$1
    shift
    printf '%s\n' "$body" | "$@"
}

# ---------- 参数与校验 ----------

# 兜底相关的长选项: 可带秒数；秒数只认纯数字，不会把后面的 IP 吞掉
@test "t_parse_args_rollback_options" {
    NET_GUARD=-1 NET_GUARD_SECS=180 OPTIND=1
    parse_args --rollback -i ens33 192.168.1.100/24 192.168.1.1
    assert_eq 1 "$NET_GUARD" "--rollback: guard on"
    assert_eq 180 "$NET_GUARD_SECS" "--rollback without a number: default window"
    assert_eq ens33 "$IFACE_ARG" "-i survives the long-option peeling"
    assert_eq 192.168.1.100/24 "$STATIC_IP" "positional args survive"
    assert_eq 192.168.1.1 "$GATEWAY" "gateway survives"

    NET_GUARD=-1 NET_GUARD_SECS=180 OPTIND=1
    parse_args --rollback 300 192.168.1.100 192.168.1.1
    assert_eq 1 "$NET_GUARD" "--rollback 300: guard on"
    assert_eq 300 "$NET_GUARD_SECS" "--rollback 300: window taken"
    assert_eq 192.168.1.100 "$STATIC_IP" "--rollback 300: the IP after the seconds is not swallowed"

    NET_GUARD=1 OPTIND=1
    parse_args --no-rollback 192.168.1.100 192.168.1.1
    assert_eq 0 "$NET_GUARD" "--no-rollback: guard off"

    NET_GUARD=-1 OPTIND=1
    parse_args 192.168.1.100 192.168.1.1
    assert_eq -1 "$NET_GUARD" "no flag: left to the terminal check in main"
    NET_GUARD=-1

    # 遗留的 -d 不属于合法选项：必须明确报错，不能静默吞掉
    OPTIND=1
    run_fn parse_args -d 192.168.1.100 192.168.1.1
    assert_eq 1 "$RC" "undocumented -d: rejected"
    assert_contains "Unknown option: -d" "$ERR" "undocumented -d: says why"
}

@test "t_validate_inputs" {
# 被测 validate_inputs 读取的全局变量（含 set -u 兜底）
# shellcheck disable=SC2034
    STATIC_IP=192.168.1.100/24 GATEWAY=192.168.1.1 DNS_INPUT="" NET_GUARD=0 NET_GUARD_SECS=180
    run_fn validate_inputs
    assert_eq 0 "$RC" "address/prefix + gateway: valid"
    assert_eq "" "$OUT" "valid input prints nothing"

    STATIC_IP=192.168.1.100 GATEWAY=10.0.0.1
    run_fn validate_inputs
    assert_eq 1 "$RC" "gateway in another subnet: rejected"
    assert_contains "not in the same subnet" "$ERR" "says why"

    # 兜底窗口太短等于没有兜底（变更还没落地就回滚）
    STATIC_IP=192.168.1.100 GATEWAY=192.168.1.1 NET_GUARD=1 NET_GUARD_SECS=5
    run_fn validate_inputs
    assert_eq 1 "$RC" "--rollback 5: rejected"
    assert_contains "at least 10 seconds" "$ERR" "says what the minimum is"
    NET_GUARD=0
}

# ---------- 兜底: 登记 / 确认 / 回滚 ----------

# 登记回滚 = 写一份自包含的还原脚本 + 挂定时器；取消 = 停定时器
@test "t_net_guard_schedule_arms_and_cancel_stops" {
    local body='echo hello-from-restore'
    run_fn with_body "$body" net_guard_schedule 90
    assert_eq 0 "$RC" "exit code"
    assert_contains "rollback armed" "$OUT" "says that a rollback is armed"
    assert_contains "--unit=linux-setup-net-rollback" "$(cat "$TMP_DIR/systemd-run.log")" "transient timer unit"
    assert_contains "--on-active=90" "$(cat "$TMP_DIR/systemd-run.log")" "fires after the given seconds"
    assert_contains "bash $NET_GUARD_DIR/restore.sh" "$(cat "$TMP_DIR/systemd-run.log")" "runs the restore script"
    assert_eq systemd "$(cat "$NET_GUARD_DIR/mode")" "systemd available: timer mode"
    assert_eq scheduled "$(cat "$NET_GUARD_DIR/state")" "state until the change has fully landed"

    # 还原脚本自包含: 不引用本脚本的函数，跑完留 done 标记
    local restore
    restore=$(cat "$NET_GUARD_DIR/restore.sh")
    assert_contains "hello-from-restore" "$restore" "the caller's restore steps are in it"
    assert_contains "touch '$NET_GUARD_DIR/done'" "$restore" "marks itself done"
    assert_eq 0 "$(printf '%s\n' "$restore" | grep -c 'net_guard_\|net_rollback_cmd')" \
        "never calls back into this script's functions"

    run_fn net_guard_pending
    assert_eq 0 "$RC" "armed: pending"
    run_fn net_guard_cancel
    run_fn net_guard_pending
    assert_eq 1 "$RC" "cancelled: no longer pending"
    assert_contains "stop linux-setup-net-rollback.timer" "$(cat "$TMP_DIR/systemctl.log")" "cancel stops the timer"
}

# 没有 systemd（容器等）: 退到脱离会话的后台进程，照样能查询、能取消
@test "t_net_guard_schedule_falls_back_to_background_process" {
    export SYSTEMD_RUN_FAIL=1
    # 兜底后台进程（setsid bash -c "sleep $secs; restore.sh"）必须真实存活到取消：
    # 覆盖全局 no-op sleep 桩，按参数真睡（封顶 30s 防意外挂死）；net_guard_cancel
    # 会 kill 它，不会等满。注意布防函数自己还有个 sleep 1（等后台就绪），
    # 一律睡固定时长的桩会让它也白等
    stub sleep <<'EOF'
#!/usr/bin/env bash
d="${1:-0}"
case "$d" in *[!0-9]*) d=0 ;; esac
[ "$d" -gt 30 ] && d=30
# 必须用绝对路径：PATH 首位是桩目录，exec sleep 会解析回桩自己造成无限递归
exec /usr/bin/sleep "$d"
EOF
    run_fn with_body 'echo "echo restored"' net_guard_schedule 120
    assert_eq 0 "$RC" "exit code"
    assert_contains "previous network config is restored" "$OUT" "armed without systemd"
    assert_eq pid "$(cat "$NET_GUARD_DIR/pid" >/dev/null 2>&1 && cat "$NET_GUARD_DIR/mode")" "background-process mode"
    run_fn net_guard_pending
    assert_eq 0 "$RC" "armed: pending"
    run_fn net_guard_cancel
    run_fn net_guard_pending
    assert_eq 1 "$RC" "cancelled: the background process is gone"
    unset SYSTEMD_RUN_FAIL
    stub sleep <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
}

# 登记回滚时打一行标记给 GUI: 地址、网卡、秒数
@test "t_net_guard_arm_prints_marker" {
    run_fn with_body 'echo restore' net_guard_arm 192.168.1.100 ens18
    assert_contains "---NET-GUARD--- target=192.168.1.100 iface=ens18 seconds=180" "$OUT" \
        "marker carries the address to reconnect to, the NIC and the window"
    run_fn net_guard_cancel
}

# 确认与回滚的状态机: 变更没落地之前不接受确认；到点了只认"已回滚"
@test "t_net_confirm_and_rollback_states" {
    mkdir -p "$NET_GUARD_DIR"
    echo systemd > "$NET_GUARD_DIR/mode"

    # 兜底已登记、变更还在进行: 拒绝确认（这时候确认等于把半成品留下）
    echo scheduled > "$NET_GUARD_DIR/state"
    touch "$NET_GUARD_DIR/armed"
    rm -f "$NET_GUARD_DIR/confirmed" "$NET_GUARD_DIR/done"
    run_fn net_confirm_cmd
    assert_eq 3 "$RC" "not applied yet: exit code 3"
    assert_contains "guard=not-ready" "$OUT" "not applied yet: says so for machines"
    run_fn net_guard_pending
    assert_eq 0 "$RC" "refused confirm leaves the rollback armed"

    # 变更已落地: 确认 = 取消回滚 + 留痕
    echo applied > "$NET_GUARD_DIR/state"
    run_fn net_confirm_cmd
    assert_eq 0 "$RC" "applied: confirmed"
    assert_contains "guard=confirmed" "$OUT" "applied: says so for machines"
    assert_eq 0 "$( [ -f "$NET_GUARD_DIR/confirmed" ] && echo 0 || echo 1 )" \
        "confirmed marker written (the waiting script looks for it)"
    run_fn net_guard_pending
    assert_eq 1 "$RC" "confirmed: rollback cancelled"

    # 已经回滚了: 迟到的确认要明确失败，不能装作成功
    touch "$NET_GUARD_DIR/done"
    run_fn net_confirm_cmd
    assert_eq 1 "$RC" "already rolled back: exit code"
    assert_contains "guard=rolled-back" "$OUT" "already rolled back: says so for machines"

    # 这台机器上没有任何待执行的回滚
    rm -f "$NET_GUARD_DIR/done" "$NET_GUARD_DIR/state" "$NET_GUARD_DIR/armed" "$NET_GUARD_DIR/mode"
    run_fn net_confirm_cmd
    assert_eq 0 "$RC" "nothing pending: exit code"
    assert_contains "guard=none" "$OUT" "nothing pending: says so for machines"
}

# 立即回滚: 现在就执行还原脚本，不等定时器
@test "t_net_rollback_runs_restore_now" {
    run_fn with_body 'echo hello-from-restore' net_guard_schedule 600
    assert_eq 0 "$RC" "armed"
    echo applied > "$NET_GUARD_DIR/state"
    run_fn net_rollback_cmd
    assert_eq 0 "$RC" "exit code"
    assert_contains "guard=rolled-back" "$OUT" "result for machines"
    assert_contains "hello-from-restore" "$OUT" "the restore steps actually ran"
    assert_eq 0 "$( [ -f "$NET_GUARD_DIR/done" ] && echo 0 || echo 1 )" "done marker written"
    run_fn net_guard_pending
    assert_eq 1 "$RC" "rollback executed: nothing left pending"
}

# 兜底开关只认 1: 未指定时 NET_GUARD 是 -1，(( NET_GUARD )) 会把它当成真
@test "t_net_guard_on_only_when_explicitly_enabled" {
    NET_GUARD=-1
    run_fn net_guard_on
    assert_eq 1 "$RC" "unspecified (-1): off"
    NET_GUARD=0
    run_fn net_guard_on
    assert_eq 1 "$RC" "disabled (0): off"
    NET_GUARD=1
    run_fn net_guard_on
    assert_eq 0 "$RC" "enabled (1): on"
    NET_GUARD=-1
}

# 变更本体在独立于会话的子进程里跑: 成功时它自己记下"已落地"并留下退出码，
# 父进程原样拿到退出码与输出；失败时不记"已落地"
@test "t_net_guard_apply_runs_detached_and_records_state" {
    mkdir -p "$NET_GUARD_DIR"
    demo_change() { echo "changing $1"; echo "$2" > "$TMP_DIR/applied-by-child"; }
    echo scheduled > "$NET_GUARD_DIR/state"
    run_fn net_guard_apply demo_change arg1 value1
    assert_eq 0 "$RC" "the change's exit code is passed through"
    assert_contains "changing arg1" "$OUT" "the waiting parent shows the change's output"
    assert_eq value1 "$(cat "$TMP_DIR/applied-by-child")" "the change really ran"
    assert_eq applied "$(cat "$NET_GUARD_DIR/state")" "a successful change records 'applied' itself"
    local gen
    gen=$(cat "$NET_GUARD_DIR/apply.sh")
    assert_contains "demo_change" "$gen" "the change function is carried into the child"
    assert_contains "IFACE=" "$gen" "the script's variables are carried into the child"

    demo_change() { echo "about to fail"; return 7; }
    echo scheduled > "$NET_GUARD_DIR/state"
    run_fn net_guard_apply demo_change
    assert_eq 7 "$RC" "a failing change's exit code is passed through"
    assert_contains "about to fail" "$OUT" "its output is still shown"
    assert_eq scheduled "$(cat "$NET_GUARD_DIR/state")" "a failed change is never recorded as applied"
}

# 等待确认（非交互）: 别处确认了 → 0；已回滚或没有待执行的回滚 → 1。两条都不该等满窗口
@test "t_net_guard_wait_reflects_confirmation" {
    mkdir -p "$NET_GUARD_DIR"
    touch "$NET_GUARD_DIR/confirmed"
    run_fn net_guard_wait 600 </dev/null
    assert_eq 0 "$RC" "confirmed elsewhere: success, without waiting"
    assert_contains "[ok] confirmed" "$OUT" "says so"

    rm -f "$NET_GUARD_DIR/confirmed"
    touch "$NET_GUARD_DIR/done"
    run_fn net_guard_wait 600 </dev/null
    assert_eq 1 "$RC" "rolled back: failure, without waiting"

    rm -f "$NET_GUARD_DIR/done"
    run_fn net_guard_wait 600 </dev/null
    assert_eq 1 "$RC" "nothing pending: failure, without waiting"
}

# ---------- 各后端的还原脚本 ----------

# netplan / ifupdown / networkd: 把备份的配置文件写回去再重载
@test "t_net_guard_body_file_backends" {
    BACKEND=netplan
    run_fn net_guard_body
    assert_contains "rm -f /etc/netplan/*.yaml" "$OUT" "netplan: drops what the change wrote"
    assert_contains "cp -a \"$BACKUP_DIR/netplan/.\" /etc/netplan/" "$OUT" "netplan: restores the backup"
    assert_contains "netplan apply" "$OUT" "netplan: reloads"

    BACKEND=ifupdown
    run_fn net_guard_body
    assert_contains "cp -a \"$BACKUP_DIR/interfaces\" /etc/network/interfaces" "$OUT" "ifupdown: restores interfaces"
    assert_contains 'ifup "ens18" ||' "$OUT" "ifupdown: brings the NIC back up"

    BACKEND=networkd
    run_fn net_guard_body
    assert_contains "rm -f /etc/systemd/network/10-static-ip.network" "$OUT" "networkd: drops the new file"
    assert_contains "cp -a \"$BACKUP_DIR/network/.\" /etc/systemd/network/" "$OUT" "networkd: restores the backup"
    assert_contains "systemctl restart systemd-networkd" "$OUT" "networkd: reloads"

    # 还原脚本里不能留下没展开的本脚本变量（它在另一个进程里跑，没有这些变量）
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c 'BACKUP_DIR')" "backup path is baked in, not referenced"
}

# NetworkManager: 按属性还原（keyfile / ifcfg 两种存法都认），不依赖配置文件
@test "t_net_guard_body_nmcli_restores_properties" {
    local U=11111111-2222-3333-4444-555555555555
# 被测 net_guard_body 读取的后端选择变量
# shellcheck disable=SC2034
    BACKEND=nmcli
    run_fn net_guard_body
    assert_eq 0 "$RC" "exit code"
    assert_contains "nmcli connection modify uuid \"$U\"" "$OUT" "modifies the very connection that was active"
    assert_contains "ipv4.method \"auto\" ipv4.addresses \"\"" "$OUT" "puts back the pre-change method and addresses"
    assert_contains "ipv4.dns \"223.5.5.5,114.114.114.114\"" "$OUT" "puts back the pre-change DNS"
    assert_contains "connection.autoconnect \"yes\"" "$OUT" "puts back the pre-change autoconnect"
    assert_contains "nmcli connection up uuid \"$U\" ifname \"ens18\"" "$OUT" "re-activates it"
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c '/etc/NetworkManager')" \
        "does not touch NM's config files (they may be keyfile or ifcfg)"
    assert_eq "" "$ERR" "no warnings"

    # 变更前这块网卡上没有连接: 脚本会新建一个以网卡名命名的，回滚就是删掉它
    export NM_NO_CON=1
    stub nmcli <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "-t -f GENERAL.CONNECTION device show ens18") [ -z "${NM_NO_CON:-}" ] && echo "Wired connection 1:ens18" ;;
  *) exit 2 ;;
esac
EOF
    run_fn net_guard_body
    assert_eq 0 "$RC" "no active connection: exit code"
    assert_eq "nmcli connection delete \"ens18\" || echo \"WARN: could not delete the added connection ens18\"" \
        "$OUT" "no active connection: rollback deletes the added one"
    unset NM_NO_CON
}

# ---------- 主流程的顺序 ----------

# 兜底不能弄反顺序: 先备份、再登记回滚、最后才动网络；变更失败时立即回滚
@test "t_main_backs_up_before_arming_and_arms_before_changing" {
    local body after_backup
    body=$(declare -f main)
    after_backup=${body#*backup_configs}
    assert_contains "net_guard_arm" "$after_backup" "arming happens after the backup"
    assert_contains "net_guard_wait" "${after_backup#*net_guard_arm}" "the wait happens after arming"
    assert_eq 0 "$(printf '%s\n' "${body%backup_configs*}" | grep -c 'net_guard_arm')" \
        "arming never happens before the backup"
    assert_contains "backend_netplan" "${after_backup#*net_guard_arm}" "the change happens after arming"
    # ERR 处理里带着回滚: 变更做到一半失败，不等定时器
    assert_contains "net_rollback_cmd" "$(declare -f on_error)" "a half-applied change is rolled back at once"
}

# netplan 后端不再用 netplan try（改 IP 时会话一断它就自己回滚，新 IP 留不住）
@test "t_backend_netplan_applies_directly" {
    local body
    body=$(declare -f backend_netplan)
    assert_contains "netplan apply" "$body" "netplan: applies"
    assert_eq 0 "$(printf '%s\n' "$body" | grep -c 'netplan try')" "netplan: no more netplan try"
}

# 真跑日志不能比 dry-run 少：三个后端的变更动作都进台账，dry-run 不记 [chg]
@test "t_backend_real_run_logs_changes_dry_run_does_not" {
    local fn
    mkdir -p "$BACKUP_DIR" "$TMP_DIR/netplan" "$TMP_DIR/systemd-network"
    # 变量由被测后端函数读取
    # shellcheck disable=SC2034
    STATIC_IP=192.168.1.100 PREFIX=24 GATEWAY=192.168.1.1
    # shellcheck disable=SC2034
    DNS_SPACE="223.5.5.5 114.114.114.114"
    # shellcheck disable=SC2034
    DNS_YAML="[ 223.5.5.5, 114.114.114.114 ]"
    # 导出原语换成写临时目录，避免碰真实配置；台账仍由各调用点的 chg_note 打出
    write_file() { cat > "$TMP_DIR/$(basename "$1")"; }
    move_to_backup() { :; }
    stub nmcli <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *"GENERAL.CONNECTION device show"*) echo "Wired connection 1" ;;
esac
EOF
    stub ifdown <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub ifup <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub netplan <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub chmod <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    for fn in backend_nmcli backend_netplan backend_ifupdown; do
        DRY_RUN=1
        run_fn "$fn"
        assert_eq 0 "$RC" "$fn dry-run rc"
        assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c '^\[chg\]')" "$fn dry-run has no [chg] line"

        # shellcheck disable=SC2034
        DRY_RUN=0
        run_fn "$fn"
        assert_eq 0 "$RC" "$fn real run rc"
        assert_contains "[chg]" "$OUT" "$fn real run records changes"
    done
}

# net-guard 的 apply.log 按运行留档，不再每次覆盖（§6-12）
@test "t_log_apply_log_not_overwritten" {
    mkdir -p "$NET_GUARD_DIR"
    demo_change() { echo "first-run-output"; }
    run_fn net_guard_apply demo_change
    assert_eq 0 "$RC" "first apply rc"
    demo_change() { echo "second-run-output"; }
    run_fn net_guard_apply demo_change
    assert_eq 0 "$RC" "second apply rc"
    local rotated
    rotated=$(cat "$NET_GUARD_DIR"/apply-[0-9]*-[0-9]*-[0-9]*.log 2>/dev/null || true)
    assert_contains "first-run-output" "$rotated" "the previous run's apply.log is kept"
    assert_contains "second-run-output" "$(cat "$NET_GUARD_DIR/apply.log")" "latest apply.log is current"
}
