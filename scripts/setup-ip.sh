#!/usr/bin/env bash
# ============================================================
# setup-ip.sh —— 跨发行版静态 IP 配置工具
#
# 自动探测网络管理后端，按系统选择配置方式:
#   Ubuntu 18.04+          -> netplan
#   RHEL/Rocky/Alma/Fedora -> NetworkManager (nmcli)
#   openSUSE / Arch        -> NetworkManager (nmcli)
#   Debian 传统系统        -> ifupdown (/etc/network/interfaces)
#   兜底                   -> systemd-networkd
#
# 用法:
#   sudo bash setup-ip.sh [-i 网卡] <IP[/前缀]> <网关> [DNS(逗号或空格分隔)]
#   -i ens33  指定网卡（默认自动探测默认路由所在网卡）
#   -y        跳过交互确认（自动化场景用，注意风险）
#   -n        试运行：只打印将写入的配置，不实际修改
#
# 示例:
#   sudo bash setup-ip.sh 192.168.1.100/24 192.168.1.1 223.5.5.5,114.114.114.114
#   sudo bash setup-ip.sh -i ens33 192.168.1.100 192.168.1.1
#
# 注意:
#   * 第三个参数(DNS)不传时默认 223.5.5.5 + 114.114.114.114
#   * 静态 IP 要等网卡链路 up（插好网线）后才会出现在 ip addr 里；
#     没接线的网卡保持 DOWN（NO-CARRIER）状态，属正常现象
#   * 改网络带"确认或回滚"兜底，四种后端一视同仁（见下方 NET_GUARD 一段）:
#     变更前登记一个 N 秒后自动还原的定时器，确认了才取消。交互终端默认开启
#     （回车确认 / Ctrl+C 立即回滚），自动化场景要显式 --rollback [秒] 才开。
#     改的正是当前 SSH 会话所走网卡、IP 又变了的时候会话必断——这时靠 GUI 另开
#     一条连接执行 `setup-ip.sh net-confirm` 来确认；没人确认就自动回滚，
#     不用再去捞物理控制台
# ============================================================
set -Eeuo pipefail

VERSION="1.2"
# v1.2 改网络带"确认或回滚"兜底(net-confirm/net-rollback)，四种后端通用，
#     取代只对 netplan 有效、且一断线就自己回滚的 netplan try
# v1.1 跨发行版(netplan/nmcli/ifupdown/networkd)

# 调试模式: sudo DEBUG=1 bash setup-ip.sh ... 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

# ---------- 全局变量 ----------
IFACE_ARG=""
IFACE=""
PREFIX=24
ASSUME_YES=0
DRY_RUN=0
STATIC_IP=""
GATEWAY=""
DNS_INPUT=""
DNS_ARR=()
DNS_SPACE=""
DNS_YAML=""
BACKEND=""
CUR_IFACE=""
CUR_IP=""
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="/var/backups/ip-config/$TIMESTAMP"
# 改网络的"确认或回滚"兜底: 1=开 0=关 -1=未指定（交互终端默认开，见 main）
NET_GUARD=-1
NET_GUARD_SECS=180

# ---------- 基础函数 ----------
die() {
    echo "[ERROR] $*" >&2
    exit 1
}

on_error() {
    local rc=$1 cmd=$2 line=$3
    echo "" >&2
    echo "[ERROR] setup-ip.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    if [ -d "$BACKUP_DIR" ]; then
        echo "Original network config backed up at: $BACKUP_DIR" >&2
        echo "To restore, e.g.: cp -a $BACKUP_DIR/netplan/. /etc/netplan/ then reboot" >&2
    fi
    echo "If SSH is lost, log in via physical/out-of-band console and check $BACKUP_DIR" >&2
    echo "Debug: sudo DEBUG=1 bash $0 ...  (full trace)" >&2
    # 兜底已登记而变更做到一半失败了: 立即回滚，不等定时器——半套网络配置比旧配置更糟
    if type net_guard_pending >/dev/null 2>&1 && net_guard_pending \
            && [ ! -f "$NET_GUARD_DIR/confirmed" ]; then
        echo "Rolling back the half-applied network change now..." >&2
        net_rollback_cmd >&2 || true
    fi
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

# 帮助信息：必须保持英文输出（部分服务器终端显示中文会乱码）
usage() {
    echo "setup-ip.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-ip.sh [-i iface] <IP[/prefix]> <gateway> [DNS]

Options:
  -i <iface>       Network interface (default: auto-detect via default route)
  -y               Skip interactive confirmation
  -n               Dry-run (print config only, change nothing)
  --rollback [SECS] Arm an automatic rollback: unless confirmed within SECS
                   (default 180) the previous config is restored. Interactive
                   terminals get this by default.
  --no-rollback     Apply directly, no safety net
  -h               Help

Confirm or roll back (from any other session, e.g. after the IP changed):
  sudo bash setup-ip.sh net-confirm     keep the new config (cancels the rollback)
  sudo bash setup-ip.sh net-rollback    restore the previous config right now

Examples:
  sudo bash setup-ip.sh 192.168.1.100/24 192.168.1.1 223.5.5.5,114.114.114.114
  sudo bash setup-ip.sh -i ens33 192.168.1.100 192.168.1.1

Notes:
  DNS defaults to 223.5.5.5 + 114.114.114.114 when omitted.
EOF
}

# 试运行时只打印命令；实际运行时执行
run() {
    if (( DRY_RUN )); then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

# 试运行时只打印内容；实际运行时写入文件（内容从 stdin 读入）
write_file() {
    local path=$1
    if (( DRY_RUN )); then
        echo "-------- [dry-run] would write $path --------"
        cat
        echo "----------------------------------------------"
    else
        mkdir -p "$(dirname "$path")"
        cat > "$path"
    fi
}

move_to_backup() {
    local f=$1
    if (( DRY_RUN )); then
        echo "[dry-run] would move $f -> $BACKUP_DIR/"
        return 0
    fi
    [ -e "$f" ] || return 0
    mv "$f" "$BACKUP_DIR/"
}

# ---------- 改网络的"确认或回滚"兜底（dead man's switch） ----------
# 任何可能把当前 SSH 会话切断的网络变更（改 IP、桥接、撤销桥接）都走这一套:
#   1) 变更前 net_guard_arm: 把一份自包含的还原脚本写到 /run（tmpfs，重启即清），
#      登记 N 秒后执行它的 systemd 临时定时器——不依赖会话，SSH 断了照样跑
#   2) 变更全部落地后 net_guard_applied: 这之后才接受确认（做到一半时的"确认"
#      等于把半成品配置留下），然后 net_guard_wait 原地等
#   3) 确认来自哪里都行: 交互终端按回车，或另一条 SSH 连接执行
#      `setup-ip.sh net-confirm`（GUI 改完 IP 会话断了就走这条）
#   4) 到点没人确认 -> 还原脚本把变更前的配置原样写回并重载 -> 自动回滚
# 与网络后端无关: 回滚怎么写由调用方给（stdin 传还原脚本正文），这里只管计时与确认。
# 同一块代码在 setup-ip.sh 与 kvm-setup.sh 里各有一份（脚本按单文件分发，不引共享库），
# 改动请两边同步。
NET_GUARD_UNIT="linux-setup-net-rollback"
NET_GUARD_DIR="/run/linux-setup-net-rollback"
# 变更本体在子进程里跑（见 net_guard_apply）: 这些函数与变量要原样带过去
NET_GUARD_EXPORT_FNS="run write_file move_to_backup"
NET_GUARD_EXPORT_VARS="IFACE STATIC_IP PREFIX GATEWAY DNS_ARR DNS_SPACE DNS_YAML BACKUP_DIR DRY_RUN"

# 登记一次延时回滚: $1=秒数，stdin=还原脚本正文（bash 片段；自包含，不能引用本脚本的
# 函数与变量）。还原脚本的输出追加到 $NET_GUARD_DIR/last.log，跑完留 done 标记。
# 返回 1 只有一种情况: 还原脚本没写成——此时调用方必须中止变更，不能裸奔
net_guard_schedule() {
    local secs=$1
    mkdir -p "$NET_GUARD_DIR" 2>/dev/null || true
    chmod 700 "$NET_GUARD_DIR" 2>/dev/null || true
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

# 可选参数仅用于失败提示里回显命令；主流程不传参
# shellcheck disable=SC2120
need_root() { [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"; }

# 变更已全部落地: 此后才接受确认
net_guard_applied() { echo applied > "$NET_GUARD_DIR/state" 2>/dev/null || true; }

# 兜底是否开着。只认 1: 未指定时 NET_GUARD 是 -1，(( NET_GUARD )) 会把它当成真
net_guard_on() { [ "$NET_GUARD" -eq 1 ]; }

# 把"变更本体"放进不受会话影响的子进程里执行（$1=函数名，其余参数原样传给它）。
# IP 一换 TCP 连接就废了，sshd 随后挂断终端，挂断信号会打断还在跑的变更命令和脚本本身:
# 变更做到一半被打断，或者做完了却来不及记下"已落地"——后者会让兜底把一次成功的变更
# 回滚掉（netplan try 的病根就在这）。所以变更本体由一个独立于会话的子进程跑:
# 成功它自己记下"已落地"，无论如何都留下退出码。父进程等它结束，原样返回它的退出码。
net_guard_apply() {
    local fn=$1; shift
    local f="$NET_GUARD_DIR/apply.sh" rc="$NET_GUARD_DIR/apply.rc" log="$NET_GUARD_DIR/apply.log" waited=0
    rm -f "$rc" "$log"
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

# 确认保留新配置: 取消回滚。给 GUI/另一条 SSH 会话用（`<脚本> net-confirm`）。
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

# 抄下一条 NetworkManager 连接在变更前的相关属性，回滚时原样写回（$1=uuid）。
# 按属性而不是按配置文件还原: NM 的配置可能存成 keyfile 也可能存成 ifcfg，
# 走 nmcli 两种都认。读得到 method 才算抄到了
nm_capture_props() {
    local u=$1
    NM_METHOD=$(nmcli -g ipv4.method          con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_ADDR=$(nmcli -g ipv4.addresses         con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_GW=$(nmcli -g ipv4.gateway             con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_DNS=$(nmcli -g ipv4.dns                con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_AUTO=$(nmcli -g connection.autoconnect con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_NODEF=$(nmcli -g ipv4.never-default    con show uuid "$u" 2>/dev/null | head -n1 || true)
    [ -n "$NM_METHOD" ]
}

# 把抄下的属性写回去并重新激活（给还原脚本用的片段，$1=uuid）
nm_restore_props() {
    cat <<EOF
nmcli connection modify uuid "$1" \\
    ipv4.method "$NM_METHOD" ipv4.addresses "$NM_ADDR" ipv4.gateway "$NM_GW" \\
    ipv4.dns "$NM_DNS" ipv4.never-default "${NM_NODEF:-no}" connection.autoconnect "${NM_AUTO:-yes}" \\
    || echo "WARN: could not restore the properties of connection $1"
nmcli connection up uuid "$1" ifname "$IFACE" || echo "WARN: could not re-activate connection $1"
EOF
}

# ---------- 参数与校验 ----------
parse_args() {
    local opt
    # 长选项 getopts 不认，先摘出来
    local args=()
    while [ $# -gt 0 ]; do
        case $1 in
            --rollback)
                NET_GUARD=1
                # 可带秒数: --rollback 300。后面跟的必须是纯数字才当秒数，免得误吞 IP
                if [[ "${2:-}" =~ ^[0-9]+$ ]]; then NET_GUARD_SECS=$2; shift; fi ;;
            --no-rollback) NET_GUARD=0 ;;
            *) args+=("$1") ;;
        esac
        shift
    done
    if [ ${#args[@]} -gt 0 ]; then set -- "${args[@]}"; else set --; fi
    while getopts ":i:ynhV" opt; do
        case $opt in
            i) IFACE_ARG=$OPTARG ;;
            y) ASSUME_YES=1 ;;
            n) DRY_RUN=1 ;;
            h) usage; exit 0 ;;
            V) echo "setup-ip.sh v$VERSION"; exit 0 ;;
            \?) echo "Unknown option: -$OPTARG" >&2; usage; exit 1 ;;
            :)  echo "Option -$OPTARG requires an argument" >&2; exit 1 ;;
        esac
    done
    shift $((OPTIND - 1))
    if (( $# < 2 )); then
        usage
        exit 1
    fi
    STATIC_IP=$1
    GATEWAY=$2
    DNS_INPUT=${3:-}
}

# 校验 IPv4 格式（10# 前缀防止 010 被当八进制）
is_ipv4() {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do
        (( 10#$o <= 255 )) || return 1
    done
}

ip2int() {
    local IFS=.
    set -- $1
    echo $(( (10#$1 << 24) | (10#$2 << 16) | (10#$3 << 8) | 10#$4 ))
}

mask_int() {
    echo $(( (0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF ))
}

validate_inputs() {
    # 支持 IP/前缀写法，如 192.168.1.100/24
    if [[ "$STATIC_IP" == */* ]]; then
        PREFIX=${STATIC_IP##*/}
        STATIC_IP=${STATIC_IP%%/*}
    fi
    is_ipv4 "$STATIC_IP" || die "Invalid IP: $STATIC_IP"
    is_ipv4 "$GATEWAY"   || die "Invalid gateway: $GATEWAY"
    if ! [[ "$PREFIX" =~ ^[0-9]{1,2}$ ]] || (( PREFIX < 1 || PREFIX > 32 )); then
        die "Invalid prefix: /$PREFIX (must be 1-32, e.g. /24)"
    fi

    # DNS：逗号或空格分隔；不传则用默认
    DNS_INPUT=${DNS_INPUT//,/ }
    if [ -n "$DNS_INPUT" ]; then
        read -r -a DNS_ARR <<< "$DNS_INPUT"
    else
        DNS_ARR=(223.5.5.5 114.114.114.114)
    fi
    local d
    for d in "${DNS_ARR[@]}"; do
        is_ipv4 "$d" || die "Invalid DNS: $d"
    done
    DNS_SPACE=${DNS_ARR[*]}
    DNS_YAML=$(printf '%s, ' "${DNS_ARR[@]}")
    DNS_YAML="[ ${DNS_YAML%, } ]"

    # 网关必须与 IP 同网段，否则静态路由不通（最常见的配置错误）
    local ip_int gw_int mask
    ip_int=$(ip2int "$STATIC_IP")
    gw_int=$(ip2int "$GATEWAY")
    mask=$(mask_int "$PREFIX")
    if (( (ip_int & mask) != (gw_int & mask) )); then
        die "Gateway $GATEWAY is not in the same subnet as $STATIC_IP/$PREFIX"
    fi

    if (( NET_GUARD == 1 )) && (( NET_GUARD_SECS < 10 )); then
        die "--rollback: give at least 10 seconds (got $NET_GUARD_SECS)"
    fi
}

# ---------- 探测 ----------
detect_iface() {
    if [ -n "$IFACE_ARG" ]; then
        IFACE=$IFACE_ARG
        ip link show "$IFACE" >/dev/null 2>&1 || die "Interface $IFACE does not exist (see: ip link)"
        return 0
    fi
    IFACE=$(ip -4 route show default 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
    if [ -z "$IFACE" ]; then
        # 没有默认路由时取第一个物理网卡（排除 lo 和 veth*@ 虚拟对）
        IFACE=$(ip -o link show 2>/dev/null \
            | awk -F': ' '{print $2}' | grep -Ev '(^lo$|@)' | head -n1 || true)
    fi
    [ -n "$IFACE" ] || die "Cannot auto-detect interface, use -i to specify one"
    ip link show "$IFACE" >/dev/null 2>&1 || die "Detected interface $IFACE is invalid, use -i"
}

detect_backend() {
    if command -v netplan >/dev/null 2>&1; then
        BACKEND=netplan
    elif command -v nmcli >/dev/null 2>&1 \
        && command -v systemctl >/dev/null 2>&1 \
        && systemctl is-active --quiet NetworkManager 2>/dev/null; then
        BACKEND=nmcli
    elif command -v ifup >/dev/null 2>&1 && ls /etc/network/interfaces* >/dev/null 2>&1; then
        BACKEND=ifupdown
    elif command -v networkctl >/dev/null 2>&1; then
        BACKEND=networkd
    else
        die "No known network manager found (netplan / NetworkManager / ifupdown / systemd-networkd)"
    fi
}

# 探测当前 SSH 会话走的网卡和源 IP，用于失联风险告警
detect_current_session() {
    local line
    if line=$(ip -4 route get 1.1.1.1 2>/dev/null); then
        CUR_IFACE=$(awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}' <<< "$line")
        CUR_IP=$(grep -oE 'src [0-9.]+' <<< "$line" | awk '{print $2}' || true)
    fi
}

# ---------- 备份 ----------
backup_configs() {
    if (( DRY_RUN )); then
        echo "[dry-run] would back up current network config -> $BACKUP_DIR"
        return 0
    fi
    mkdir -p "$BACKUP_DIR"
    local p
    for p in /etc/netplan /etc/NetworkManager/system-connections \
             /etc/network/interfaces /etc/network/interfaces.d \
             /etc/systemd/network /etc/cloud/cloud.cfg.d; do
        if [ -e "$p" ]; then
            cp -a "$p" "$BACKUP_DIR/" 2>/dev/null || true
        fi
    done
    echo "Backed up existing network config -> $BACKUP_DIR"
}

# ---------- 交互确认 ----------
confirm_or_die() {
    echo "============================================"
    echo " Interface : $IFACE"
    echo " Static IP : $STATIC_IP/$PREFIX"
    echo " Gateway   : $GATEWAY"
    echo " DNS       : $DNS_SPACE"
    echo " Backend   : $BACKEND"
    if (( DRY_RUN )); then
        echo " Mode      : dry-run (no changes will be made)"
    fi
    echo "============================================"

    # 改的正是当前 SSH 会话走的网卡时，提前把风险说清楚
    if [ -n "$CUR_IFACE" ] && [ "$CUR_IFACE" = "$IFACE" ] \
        && [ -n "$CUR_IP" ] && [ "$CUR_IP" != "$STATIC_IP" ]; then
        echo "WARNING: you are connected via $IFACE ($CUR_IP). Switching to $STATIC_IP will drop this session."
        if net_guard_on; then
            echo "         An automatic rollback is armed: confirm the new config within ${NET_GUARD_SECS}s"
            echo "         (ENTER here, or 'setup-ip.sh net-confirm' from a new session to $STATIC_IP),"
            echo "         otherwise the old config is restored."
        else
            echo "         No rollback is armed (--no-rollback): make sure you have physical/out-of-band console access."
        fi
    elif (( ASSUME_YES )) && net_guard_on; then
        echo "NOTE: an automatic rollback is armed - confirm within ${NET_GUARD_SECS}s or the old config is restored."
    fi

    if (( ASSUME_YES )); then
        return 0
    fi
    if ! [[ -t 0 ]]; then
        die "No interactive terminal detected; use -y to skip confirmation for automation"
    fi
    local reply
    read -r -p "Proceed? [y/N]: " reply
    case $reply in
        y|Y) return 0 ;;
        *)   die "Cancelled, nothing was changed" ;;
    esac
}

# ---------- 各后端实现 ----------
backend_netplan() {
    # 1. 禁用 cloud-init 对网络的接管，防止重启后配置被服务器镜像覆盖
    printf 'network: {config: disabled}\n' \
        | write_file /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg

    # 2. 移走全部旧配置。netplan 按文件名字典序合并、靠后的文件优先，
    #    残留文件会覆盖我们的配置（只删 50-cloud-init 是不够的）
    local f
    for f in /etc/netplan/*.yaml; do
        if [ -e "$f" ]; then
            move_to_backup "$f"
        fi
    done

    # 3. 写新配置。不写 renderer，让 netplan 按系统实际后端（networkd/NM）自动处理
    write_file /etc/netplan/99-static-ip.yaml <<EOF
network:
  version: 2
  ethernets:
    $IFACE:
      dhcp4: false
      dhcp6: false
      critical: true
      addresses:
        - $STATIC_IP/$PREFIX
      routes:
        - to: default
          via: $GATEWAY
      nameservers:
        addresses: $DNS_YAML
EOF
    if (( ! DRY_RUN )); then
        chmod 600 /etc/netplan/99-static-ip.yaml
        netplan generate   # 只做语法/合法性校验，不实际应用
        # 不再用 netplan try: 它只在本会话活着时才等得到确认，而改 IP 的场景会话必断，
        # 于是它收到挂断信号就自己回滚，新 IP 永远留不住。回滚统一由 NET_GUARD 兜底
        # （main 在调用本函数之前登记，会话断了照样生效）
        netplan apply
    fi
}

backend_nmcli() {
    local con
    con=$(nmcli -t -f GENERAL.CONNECTION device show "$IFACE" 2>/dev/null \
        | cut -d: -f2- | head -n1 || true)
    if [ -z "$con" ]; then
        run nmcli connection add type ethernet con-name "$IFACE" ifname "$IFACE" \
            ipv4.method manual ipv4.addresses "$STATIC_IP/$PREFIX" \
            ipv4.gateway "$GATEWAY" ipv4.dns "$DNS_SPACE" \
            connection.autoconnect yes
        con=$IFACE
    else
        run nmcli connection modify "$con" \
            ipv4.method manual ipv4.addresses "$STATIC_IP/$PREFIX" \
            ipv4.gateway "$GATEWAY" ipv4.dns "$DNS_SPACE" \
            ipv4.never-default no connection.autoconnect yes
    fi
    run nmcli connection up "$con" ifname "$IFACE"
}

backend_ifupdown() {
    local f=/etc/network/interfaces
    local tmp
    tmp=$(mktemp)
    if [ -f "$f" ]; then
        # 删掉该网卡的旧配置段（auto/allow-hotplug 行 + iface 缩进块）
        awk -v IF="$IFACE" '
            $1=="auto" || $1=="allow-hotplug" { if ($2==IF) next }
            $1=="iface" && $2==IF { skip=1; next }
            skip==1 && /^[ \t]/ { next }
            { skip=0; print }
        ' "$f" > "$tmp"
    fi
    {
        cat "$tmp"
        echo ""
        echo "auto $IFACE"
        echo "iface $IFACE inet static"
        echo "    address $STATIC_IP/$PREFIX"
        echo "    gateway $GATEWAY"
        echo "    dns-nameservers $DNS_SPACE"
    } | write_file "$f"
    rm -f "$tmp"
    # 注: dns-nameservers 需要 resolvconf 包才生效；没装的话请手动改 /etc/resolv.conf
    run ifdown "$IFACE" || true
    run ifup "$IFACE"
}

backend_networkd() {
    local d=/etc/systemd/network f
    run mkdir -p "$d"
    if (( ! DRY_RUN )); then
        # 移走已匹配该网卡的其他 .network，避免 Match 冲突
        for f in "$d"/*.network; do
            if [ -e "$f" ] && grep -q "Name=$IFACE" "$f" 2>/dev/null; then
                move_to_backup "$f"
            fi
        done
    fi
    write_file "$d/10-static-ip.network" <<EOF
[Match]
Name=$IFACE

[Network]
Address=$STATIC_IP/$PREFIX
Gateway=$GATEWAY
$(printf 'DNS=%s\n' "${DNS_ARR[@]}")
EOF
    if (( DRY_RUN )); then
        echo "[dry-run] systemctl enable --now systemd-networkd && systemctl restart systemd-networkd"
    else
        chmod 644 "$d/10-static-ip.network"
        systemctl enable --now systemd-networkd >/dev/null 2>&1 || true
        systemctl restart systemd-networkd
    fi
}

# ---------- 兜底的还原脚本: 按后端生成，自包含 ----------
# 输出一段 bash: 把变更前的网络配置原样写回并重载。在动任何东西之前调用
# （main 里紧跟 backup_configs），所以里面引用的都是变更前的状态
net_guard_body() {
    case "$BACKEND" in
        netplan)
            cat <<EOF
rm -f /etc/netplan/*.yaml
[ -d "$BACKUP_DIR/netplan" ] && cp -a "$BACKUP_DIR/netplan/." /etc/netplan/ \\
    || echo "WARN: no netplan backup in $BACKUP_DIR"
rm -f /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
[ -d "$BACKUP_DIR/cloud.cfg.d" ] && cp -a "$BACKUP_DIR/cloud.cfg.d/." /etc/cloud/cloud.cfg.d/ 2>/dev/null
netplan apply || echo "WARN: netplan apply failed during rollback"
EOF
            ;;
        nmcli)
            local con uuid
            con=$(nmcli -t -f GENERAL.CONNECTION device show "$IFACE" 2>/dev/null \
                | cut -d: -f2- | head -n1 || true)
            if [ -z "$con" ]; then
                # 变更前这块网卡上没有连接，脚本会新建一个以网卡名命名的: 回滚就是删掉它
                echo "nmcli connection delete \"$IFACE\" || echo \"WARN: could not delete the added connection $IFACE\""
                return 0
            fi
            uuid=$(nmcli -g GENERAL.CON-UUID device show "$IFACE" 2>/dev/null | head -n1 || true)
            [ -n "$uuid" ] || die "could not read the UUID of connection '$con' via nmcli - refusing to change it"
            nm_capture_props "$uuid" \
                || die "could not read the properties of connection '$con' via nmcli - refusing to change it"
            nm_restore_props "$uuid"
            ;;
        ifupdown)
            cat <<EOF
[ -f "$BACKUP_DIR/interfaces" ] && cp -a "$BACKUP_DIR/interfaces" /etc/network/interfaces \\
    || echo "WARN: no interfaces backup in $BACKUP_DIR"
if [ -d "$BACKUP_DIR/interfaces.d" ]; then cp -a "$BACKUP_DIR/interfaces.d/." /etc/network/interfaces.d/ 2>/dev/null; fi
systemctl restart "ifup@$IFACE.service" 2>/dev/null \\
    || { ifdown "$IFACE" 2>/dev/null; ifup "$IFACE" || echo "WARN: ifup $IFACE failed during rollback"; }
EOF
            ;;
        networkd)
            cat <<EOF
rm -f /etc/systemd/network/10-static-ip.network
[ -d "$BACKUP_DIR/network" ] && cp -a "$BACKUP_DIR/network/." /etc/systemd/network/ 2>/dev/null \\
    || echo "WARN: no networkd backup in $BACKUP_DIR"
systemctl restart systemd-networkd || echo "WARN: systemd-networkd restart failed during rollback"
EOF
            ;;
        *) die "no rollback procedure for backend '$BACKEND'" ;;
    esac
}

# ---------- 结果输出 ----------
show_result() {
    echo ""
    if (( DRY_RUN )); then
        echo "Dry-run finished. No changes were made."
        return 0
    fi
    echo "Done. Current status of $IFACE:"
    ip -br address show "$IFACE" || true
    local state
    state=$(ip -br link show "$IFACE" 2>/dev/null | awk '{print $2}')
    if [ "$state" = "DOWN" ]; then
        echo ""
        echo "NOTE: link of $IFACE is DOWN (cable unplugged or port disabled)."
        echo "      The static IP is already saved in config and will take"
        echo "      effect automatically once the link is up."
    fi
    echo ""
    echo "Verify DNS with: resolvectl status  or  cat /etc/resolv.conf"
}

# ---------- 主流程 ----------
main() {
    if [ "${1:-}" = net-confirm ] || [ "${1:-}" = net-rollback ]; then
        local sub=$1 rc=0
        shift
        if [ "$sub" = net-confirm ]; then
            net_confirm_cmd "$@" || rc=$?
        else
            net_rollback_cmd "$@" || rc=$?
        fi
        return "$rc"
    fi
    parse_args "$@"
    validate_inputs
    # 试运行什么都不改，自然也不需要兜底（--rollback 显式给了也关掉，否则会干等确认）
    if (( DRY_RUN )); then NET_GUARD=0; fi
    # 兜底默认值: 交互终端开着（有人在，确认得了），自动化与试运行关着
    if (( NET_GUARD < 0 )); then
        if [[ -t 0 ]] && (( ! DRY_RUN )); then NET_GUARD=1; else NET_GUARD=0; fi
    fi
    if (( EUID != 0 )); then
        die "Must run as root: sudo bash $0 ..."
    fi
    detect_iface
    detect_backend
    detect_current_session
    confirm_or_die
    backup_configs
    local confirmed=1 body
    if net_guard_on; then
        # 先备份、再登记回滚、最后才动网络——这个顺序不能乱。
        # 变更本体在独立于会话的子进程里跑: 会话断了它照常做完并记下"已落地"
        body=$(net_guard_body)
        printf '%s\n' "$body" | net_guard_arm "$STATIC_IP" "$IFACE"
        net_guard_apply "backend_$BACKEND"
        net_guard_wait "$NET_GUARD_SECS" || confirmed=0
    else
        case $BACKEND in
            netplan)  backend_netplan ;;
            nmcli)    backend_nmcli ;;
            ifupdown) backend_ifupdown ;;
            networkd) backend_networkd ;;
        esac
    fi
    show_result
    if [ "$confirmed" -eq 0 ]; then
        echo "[STATUS] failed"
        die "not confirmed within ${NET_GUARD_SECS}s: the previous network config was restored (log: $NET_GUARD_DIR/last.log)"
    fi
    echo "[STATUS] ok"
}

# 直接执行才跑 main；被 source（scripts/__tests__/ 的脚本测试）时只加载函数。
# 注意脚本顶部的 set -Eeuo pipefail 与 ERR trap 在 source 时同样生效，测试侧自行接手。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
