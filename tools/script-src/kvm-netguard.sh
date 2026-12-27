
# 变更台账一行：net_guard_apply 的独立子进程里没有日志模块，此时只打 [chg] 到 apply.log
chg_note() { # $1=动作 $2=对象 [结果]
    (( ${DRY_RUN:-0} )) && return 0
    if [ "$(declare -F log_chg)" = "log_chg" ]; then
        log_chg "$@"
    else
        local res="${3:-}"
        if [ -n "$res" ]; then echo "[chg] $1 $2 -> $res"; else echo "[chg] $1 $2"; fi
    fi
}

# 真跑：执行并记台账（dry-run 打印「将要做」，真跑打印「做了」）。
# 自包含：导出给 net_guard_apply 的独立子进程，那里没有日志模块
# （与 setup-ip.sh 的 run_chg 保持同一形态：DRY_RUN 放行 + 有 log_cmd 走 log_cmd）
run_chg() { # $1=对象说明；其余=命令
    local what="$1"; shift
    if (( ${DRY_RUN:-0} )); then
        echo "[dry-run] $*"
        return 0
    fi
    local rc=0
    if [ "$(declare -F log_cmd)" = "log_cmd" ]; then
        log_cmd "$what" "$@" || rc=$?
    else
        "$@" || rc=$?
    fi
    chg_note "$what" "-> rc=$rc"
    return "$rc"
}

# ---------- 改网络的"确认或回滚"兜底（dead man's switch） ----------
# bridge / unbridge 会把宿主机 IP 在网卡与网桥之间挪，当前 SSH 会话大概率断掉。
# 这一套兜底与网络后端无关:
#   1) 变更前 net_guard_arm: 把一份自包含的还原脚本写到 /run（tmpfs，重启即清），
#      登记 N 秒后执行它的 systemd 临时定时器——不依赖会话，SSH 断了照样跑
#   2) 变更全部落地后 net_guard_finish: 这之后才接受确认（做到一半时的"确认"
#      等于把半成品配置留下），然后原地等
#   3) 确认来自哪里都行: 交互终端按回车，或另一条 SSH 连接执行
#      `kvm-setup.sh net-confirm`（GUI 会话断了就走这条）
#   4) 到点没人确认 -> 还原脚本把变更前的配置原样写回并重载 -> 自动回滚
# 同一块代码在 setup-ip.sh 里也有一份（脚本按单文件分发，不引共享库），改动请两边同步。
# 以前 netplan 路径靠 netplan try: 它只在本会话活着时才等得到确认，而会话必断，
# 于是它收到挂断信号就自己回滚——且 nmcli 路径完全没有回滚。
NET_GUARD_UNIT="linux-setup-net-rollback"
NET_GUARD_DIR="/run/linux-setup-net-rollback"
# 兜底开关: 1=开 0=关 -1=未指定（交互终端默认开，见 net_guard_resolve_default）
NET_GUARD=-1
NET_GUARD_SECS=180
# 变更本体在子进程里跑（见 net_guard_apply）: 这些函数与变量要原样带过去
# （bridge/unbridge 的变更函数参数全部显式传入，所以只需要备份目录）
NET_GUARD_EXPORT_FNS="run_chg chg_note"
NET_GUARD_EXPORT_VARS="BACKUP_DIR"

# 兜底是否开着。只认 1: 未指定时 NET_GUARD 是 -1，(( NET_GUARD )) 会把它当成真
net_guard_on() { [ "$NET_GUARD" -eq 1 ]; }

# 按运行留档：apply.log / last.log 每次运行前先改名保存，避免上一次的现场被覆盖（§6-12）
net_guard_rotate_log() { # $1=基础名（apply.log / last.log）
    local old="$NET_GUARD_DIR/$1" base="${1%.log}" f n=0
    [ -s "$old" ] || return 0
    mv "$old" "$NET_GUARD_DIR/$base-$(date +%Y%m%d-%H%M%S)-$$-$RANDOM.log" || log_warn "cannot rotate $old"
    for f in "$NET_GUARD_DIR/$base"-[0-9]*-[0-9]*.log; do
        [ -e "$f" ] || continue
        n=$((n + 1))
        [ "$n" -le 10 ] || rm -f "$f"
    done
}

# 登记一次延时回滚: $1=秒数，stdin=还原脚本正文（bash 片段；自包含，不能引用本脚本的
# 函数与变量）。还原脚本的输出追加到 $NET_GUARD_DIR/last.log，跑完留 done 标记。
# 返回 1 只有一种情况: 还原脚本没写成——此时调用方必须中止变更，不能裸奔
net_guard_schedule() {
    local secs=$1
    mkdir -p "$NET_GUARD_DIR" 2>/dev/null || true
    chmod 700 "$NET_GUARD_DIR" 2>/dev/null || true
    net_guard_rotate_log last.log
    rm -f "$NET_GUARD_DIR/confirmed" "$NET_GUARD_DIR/done" "$NET_GUARD_DIR/pid" \
        "$NET_GUARD_DIR/mode" "$NET_GUARD_DIR/last.log"
    {
        echo '#!/usr/bin/env bash'
        echo "# written by $(basename "$0") v$VERSION at $(date '+%F %T')"
        echo "# An unconfirmed network change is being reverted."
        echo "set -u"
        echo "exec >>'$NET_GUARD_DIR/last.log' 2>&1"
        echo "echo \"== \$(date '+%F %T') rolling back an unconfirmed network change\""
        cat
        echo "touch '$NET_GUARD_DIR/done'"
        echo "echo \"== rollback finished\""
    } > "$NET_GUARD_DIR/restore.sh" || return 1
    chmod 700 "$NET_GUARD_DIR/restore.sh" 2>/dev/null || true
    echo scheduled > "$NET_GUARD_DIR/state" || true
    # 上一次的单元若还挂着，先清掉，否则 systemd-run 会报 "unit already exists"
    systemctl stop "$NET_GUARD_UNIT.timer" "$NET_GUARD_UNIT.service" >/dev/null 2>&1 || true
    systemctl reset-failed "$NET_GUARD_UNIT.service" >/dev/null 2>&1 || true
    if systemd-run --unit="$NET_GUARD_UNIT" --on-active="$secs" \
            bash "$NET_GUARD_DIR/restore.sh" >/dev/null 2>&1; then
        echo systemd > "$NET_GUARD_DIR/mode"
    else
        # 没有 systemd（容器等）: 退到脱离会话的后台进程。不如定时器可靠（随系统关机消失），
        # 但对"SSH 会话断了没人确认"这个主要场景足够了
        setsid bash -c "sleep $secs; exec bash '$NET_GUARD_DIR/restore.sh'" \
            </dev/null >/dev/null 2>&1 &
        echo $! > "$NET_GUARD_DIR/pid"
        echo pid > "$NET_GUARD_DIR/mode"
        sleep 1
        net_guard_pending || return 1
    fi
    echo "[info] rollback armed: unless confirmed within ${secs}s the previous network config is restored"
}

# 是否还有待执行的回滚: 0=有 1=没有
net_guard_pending() {
    local mode=""
    [ -f "$NET_GUARD_DIR/mode" ] && mode=$(cat "$NET_GUARD_DIR/mode" 2>/dev/null)
    case "$mode" in
        systemd) [ "$(systemctl is-active "$NET_GUARD_UNIT.timer" 2>/dev/null || true)" = active ] ;;
        pid)
            [ -f "$NET_GUARD_DIR/pid" ] || return 1
            kill -0 "$(cat "$NET_GUARD_DIR/pid")" 2>/dev/null ;;
        *) return 1 ;;
    esac
}

# 取消待执行的回滚
net_guard_cancel() {
    local mode=""
    [ -f "$NET_GUARD_DIR/mode" ] && mode=$(cat "$NET_GUARD_DIR/mode" 2>/dev/null)
    case "$mode" in
        systemd) systemctl stop "$NET_GUARD_UNIT.timer" >/dev/null 2>&1 || true ;;
        pid) [ -f "$NET_GUARD_DIR/pid" ] && kill "$(cat "$NET_GUARD_DIR/pid")" 2>/dev/null || true ;;
    esac
    rm -f "$NET_GUARD_DIR/pid" "$NET_GUARD_DIR/mode"
    log_chg "cancel rollback" "$NET_GUARD_DIR" "mode=${mode:-none}"
}

# 登记回滚并打一行标记给 GUI: 看到 ---NET-GUARD--- 就知道有一次待确认的网络变更，
# target = 变更之后用来连这台机器的地址（$1），iface = 被改的网卡（$2，仅显示）。
# stdin=还原脚本正文。兜底开着却登记不上时直接 die: 要了安全网就不能裸奔
net_guard_arm() { # $1=target 地址 $2=网卡
    local target=$1 iface=$2
    printf '%s\n' "$(cat)" | net_guard_schedule "$NET_GUARD_SECS" \
        || die "cannot arm the automatic rollback ($NET_GUARD_DIR not writable?) - nothing was changed"
    echo "---NET-GUARD--- target=$target iface=$iface seconds=$NET_GUARD_SECS"
}

# 变更已全部落地: 此后才接受确认
net_guard_applied() { echo applied > "$NET_GUARD_DIR/state" 2>/dev/null || true; log_chg "change applied" "$NET_GUARD_DIR/state"; }

# 把"变更本体"放进不受会话影响的子进程里执行（$1=函数名，其余参数原样传给它）。
# 桥接把 IP 从网卡挪到网桥的那一刻 SSH 会话就废了，sshd 随后挂断终端，挂断信号会打断
# 还在跑的变更命令和脚本本身: 变更做到一半被打断，或者做完了却来不及记下"已落地"——
# 后者会让兜底把一次成功的变更回滚掉（netplan try 的病根就在这）。所以变更本体由一个
# 独立于会话的子进程跑: 成功它自己记下"已落地"，无论如何都留下退出码。
# 父进程等它结束，原样返回它的退出码。
net_guard_apply() {
    local fn=$1; shift
    local f="$NET_GUARD_DIR/apply.sh" rc="$NET_GUARD_DIR/apply.rc" log="$NET_GUARD_DIR/apply.log" waited=0
    rm -f "$rc"
    net_guard_rotate_log apply.log
    {
        echo '#!/usr/bin/env bash'
        echo 'set -Eeuo pipefail'
        echo "trap 'x=\$?; [ \"\$x\" -eq 0 ] && echo applied > \"$NET_GUARD_DIR/state\"; echo \"\$x\" > \"$rc\"' EXIT"
        # 名单按词拆开
        # shellcheck disable=SC2086
        declare -f $NET_GUARD_EXPORT_FNS "$fn" 2>/dev/null
        declare -p $NET_GUARD_EXPORT_VARS 2>/dev/null
        printf '%q ' "$fn" "$@"
        echo
    } > "$f" || die "cannot write $f - nothing was changed"
    systemctl stop "$NET_GUARD_UNIT-apply.service" >/dev/null 2>&1 || true
    systemctl reset-failed "$NET_GUARD_UNIT-apply.service" >/dev/null 2>&1 || true
    # 优先 systemd 临时服务（完全独立于会话）；没有 systemd 时用脱离会话的后台进程
    if ! systemd-run --unit="$NET_GUARD_UNIT-apply" bash "$f" >"$log" 2>&1; then
        setsid bash "$f" </dev/null >>"$log" 2>&1 &
    fi
    while [ ! -s "$rc" ]; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt 900 ] || die "the network change did not finish within 15 minutes (log: $log)"
    done
    cat "$log" 2>/dev/null || true
    return "$(cat "$rc")"
}

# 确认保留新配置: 取消回滚。给 GUI/另一条 SSH 会话用（`kvm-setup.sh net-confirm`）。
# 第一行 guard=... 给机器读: confirmed / not-ready / rolled-back / none
net_confirm_cmd() {
    need_root
    local state=""
    [ -f "$NET_GUARD_DIR/state" ] && state=$(cat "$NET_GUARD_DIR/state" 2>/dev/null)
    if [ -f "$NET_GUARD_DIR/done" ]; then
        echo "guard=rolled-back"
        echo "[ERROR] too late: the change was already rolled back (log: $NET_GUARD_DIR/last.log)" >&2
        return 1
    fi
    if ! net_guard_pending; then
        echo "guard=none"
        echo "[ok] no rollback is pending on this host"
        return 0
    fi
    if [ "$state" != applied ]; then
        echo "guard=not-ready"
        echo "[info] the change is still being applied (state: ${state:-unknown}) - try again shortly"
        return 3
    fi
    net_guard_cancel
    touch "$NET_GUARD_DIR/confirmed"
    echo "guard=confirmed"
    echo "[ok] network change confirmed - rollback cancelled"
}

# 立即回滚，不等定时器: 变更明确失败了、而会话还在的时候用
net_rollback_cmd() {
    need_root
    if [ -f "$NET_GUARD_DIR/done" ]; then
        echo "guard=rolled-back"
        return 0
    fi
    if [ ! -f "$NET_GUARD_DIR/restore.sh" ]; then
        echo "guard=none"
        echo "[warn] no rollback is armed on this host"
        return 0
    fi
    net_guard_cancel
    echo "[info] rolling back the unconfirmed network change now"
    bash "$NET_GUARD_DIR/restore.sh" || true
    echo "guard=rolled-back"
    cat "$NET_GUARD_DIR/last.log" 2>/dev/null || true
}

# Ctrl+C = 立即回滚（兜底等待期间的 INT 处理）
_net_guard_int() {
    trap - INT
    echo "" >&2
    echo "Rolling back now..." >&2
    net_rollback_cmd >&2 || true
    exit 130
}

# 变更落地后原地等待确认。交互终端: 回车确认，Ctrl+C 立即回滚；也可以来自
# 另一条连接的 net-confirm。返回 0=已确认，1=已回滚或到点没人确认
net_guard_wait() { # $1=最多等几秒
    local secs=$1 waited=0 key
    trap '_net_guard_int' INT
    if [[ -t 0 ]]; then
        echo ">>> Press ENTER to keep the new config (Ctrl+C rolls back now)."
    fi
    while [ "$waited" -lt "$secs" ]; do
        [ -f "$NET_GUARD_DIR/confirmed" ] && { trap - INT; echo "[ok] confirmed"; return 0; }
        if [ -f "$NET_GUARD_DIR/done" ] || ! net_guard_pending; then
            trap - INT
            return 1
        fi
        if [[ -t 0 ]]; then
            if IFS= read -r -t 1 -n 1 key 2>/dev/null; then
                # 只认回车；其他按键忽略（key 非空即忽略）
                if [ -z "$key" ]; then
                    net_guard_cancel
                    touch "$NET_GUARD_DIR/confirmed"
                    trap - INT
                    echo "[ok] confirmed"
                    return 0
                fi
            fi
        else
            sleep 1
        fi
        waited=$((waited + 1))
        if [ $((waited % 15)) -eq 0 ] && [ "$waited" -lt "$secs" ]; then
            echo "[info] waiting for confirmation: $((secs - waited))s left before automatic rollback"
        fi
    done
    trap - INT
    return 1
}

# 没显式指定 --rollback/--no-rollback 时: 交互终端开着（有人在，确认得了），非交互关着
net_guard_resolve_default() {
    if [ "$NET_GUARD" -lt 0 ]; then
        if [[ -t 0 ]]; then NET_GUARD=1; else NET_GUARD=0; fi
    fi
    if [ "$NET_GUARD" -eq 1 ] && [ "$NET_GUARD_SECS" -lt 10 ]; then
        die "--rollback: give at least 10 seconds (got $NET_GUARD_SECS)"
    fi
}

# 变更全部落地后的收尾: 此后才接受确认，然后原地等确认；回滚了就以失败退出。
# $1=这次变更的名字（错误信息用）
net_guard_finish() {
    net_guard_applied
    if net_guard_wait "$NET_GUARD_SECS"; then
        echo "[ok] network change confirmed - rollback cancelled"
        return 0
    fi
    echo "[STATUS] failed"
    die "not confirmed within ${NET_GUARD_SECS}s: '$1' was rolled back to the previous config (log: $NET_GUARD_DIR/last.log)"
}
