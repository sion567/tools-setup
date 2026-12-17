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
#   * 改的正是当前 SSH 会话所走网卡时，netplan 后端用 netplan try
#     （60 秒内不确认自动回滚），其余后端请自备物理控制台
# ============================================================
set -Eeuo pipefail

VERSION="1.1"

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
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

# 帮助信息：必须保持英文输出（部分服务器终端显示中文会乱码）
usage() {
    echo "setup-ip.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-ip.sh [-i iface] <IP[/prefix]> <gateway> [DNS]

Options:
  -i <iface>  Network interface (default: auto-detect via default route)
  -y          Skip interactive confirmation
  -n          Dry-run (print config only, change nothing)
  -h          Help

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

# ---------- 参数与校验 ----------
parse_args() {
    local opt
    while getopts ":i:yndhV" opt; do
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
        if [ "$BACKEND" = "netplan" ]; then
            echo "         netplan try will be used: it auto-reverts in 60s unless confirmed."
        else
            echo "         Make sure you have physical/out-of-band console access (iDRAC/iLO/IPMI/VNC)!"
        fi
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
        if [[ -t 0 ]]; then
            echo ">>> Using netplan try: config auto-reverts in 60s unless confirmed (SSH-safe)"
            netplan try --timeout 60
        else
            netplan apply
        fi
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
    parse_args "$@"
    validate_inputs
    if (( EUID != 0 )); then
        die "Must run as root: sudo bash $0 ..."
    fi
    detect_iface
    detect_backend
    detect_current_session
    confirm_or_die
    backup_configs
    case $BACKEND in
        netplan)  backend_netplan ;;
        nmcli)    backend_nmcli ;;
        ifupdown) backend_ifupdown ;;
        networkd) backend_networkd ;;
    esac
    show_result
}

main "$@"
