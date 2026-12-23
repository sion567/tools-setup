#!/usr/bin/env bash
# ============================================================
# setup-time.sh —— 跨发行版时间同步配置工具（chrony）
#
# 做三件事: 装 chrony（缺才装）、把 NTP 服务器与时区配好、等服务同步并当场验证。
# 与 setup-ip.sh 同一套家族判定: 只看机器上实际存在的包管理器，不查 os-release ID 表。
#
# 用法:
#   sudo bash setup-time.sh apply [-z 时区] [-S 服务器列表(逗号分隔)] [-y]
#   sudo bash setup-time.sh status          # 只读: 时区 / NTP / 同步状态 / 偏移
#
# 示例:
#   sudo bash setup-time.sh apply                            # 上海时区 + 默认 NTP
#   sudo bash setup-time.sh apply -S ntp1.lan,10.0.0.1      # 内网 NTP（离线机房常态）
#
# 注意:
#   * 装包需要出网（走机器已有的源与代理环境）；纯离线机器请手工装 chrony 后再跑
#   * 服务器列表为空时用默认值（ntp.aliyun.com + ntp.tencent.com）
#   * 时间跳变对 etcd/数据库是大事: chrony 平滑追时（默认 1 秒内偏差才步进），
#     偏差巨大（小时级）的机器首次同步需要几分钟，属正常
# ============================================================
set -Eeuo pipefail

VERSION="1.0"

if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

TIMESTAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="/var/backups/time-config/$TIMESTAMP"
DEFAULT_TZ="Asia/Shanghai"
DEFAULT_SERVERS="ntp.aliyun.com,ntp.tencent.com"
# 时区库目录（单元测试里指向临时目录）
ZONEINFO_DIR="${ZONEINFO_DIR:-/usr/share/zoneinfo}"

die() {
    echo "[ERROR] $*" >&2
    exit 1
}

on_error() {
    local rc=$1 cmd=$2 line=$3
    echo "" >&2
    echo "[ERROR] setup-time.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    echo "Debug: sudo DEBUG=1 bash $0 ...  (full trace)" >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() { [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"; }

usage() {
    echo "setup-time.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-time.sh apply [-z TZ] [-S SERVERS] [-y]
       sudo bash setup-time.sh status

apply    install chrony (if missing), configure NTP servers + timezone,
         enable the service and verify it actually syncs
status   read-only: timezone / NTP / sync state / offset

Options (apply):
  -z <TZ>        timezone, e.g. Asia/Shanghai (default) or UTC
  -S <servers>   comma-separated NTP servers. Default: ntp.aliyun.com,ntp.tencent.com
  -y             skip interactive confirmation
  -h             help

Family detection matches setup-ip.sh: whatever of apt-get / dnf / yum is
actually present decides the package commands (no os-release ID tables).
EOF
}

# ---------- 家族判定（与 kvm-setup.sh 的 detect_family 同思路） ----------
# deb | rhel；都不认识返回 1。zypper（openSUSE）明确拒绝并给指引
detect_family() {
    if command -v apt-get >/dev/null 2>&1; then
        echo deb; return 0
    fi
    if command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        echo rhel; return 0
    fi
    if command -v zypper >/dev/null 2>&1; then
        die "openSUSE is not supported yet. Install manually: zypper install chrony"
    fi
    return 1
}

# chrony 配置路径/服务名探测:
#   1. 环境变量显式覆盖（CHRONY_CONF / CHRONY_SVC）
#   2. 运行中的 chronyd 命令行带 -f <path> 时以它为准（自编译/非常规布局）
#   3. 家族默认: deb = /etc/chrony/chrony.conf + chrony，
#                rhel = /etc/chrony.conf + chronyd
#   4. 未知家族: 选实际存在的候选配置文件 / systemd 实际存在的 unit，
#                找不到则报错并提示设置环境变量，避免改错文件
chrony_conf() {
    if [ -n "${CHRONY_CONF:-}" ]; then
        printf '%s\n' "$CHRONY_CONF"
        return 0
    fi

    local conf="" family=""
    conf=$(chrony_proc_conf 2>/dev/null || true)
    if [ -n "$conf" ]; then
        printf '%s\n' "$conf"
        return 0
    fi

    family=$(detect_family 2>/dev/null || true)
    case "$family" in
        deb)  echo /etc/chrony/chrony.conf; return 0 ;;
        rhel) echo /etc/chrony.conf; return 0 ;;
    esac
    for conf in /etc/chrony/chrony.conf /etc/chrony.conf; do
        if [ -f "$conf" ]; then
            printf '%s\n' "$conf"
            return 0
        fi
    done
    die "cannot determine chrony config path on this system (set CHRONY_CONF=/path/to/chrony.conf)"
}

chrony_svc() {
    if [ -n "${CHRONY_SVC:-}" ]; then
        printf '%s\n' "$CHRONY_SVC"
        return 0
    fi

    local family="" svc=""
    family=$(detect_family 2>/dev/null || true)
    case "$family" in
        deb)  echo chrony; return 0 ;;
        rhel) echo chronyd; return 0 ;;
    esac
    for svc in chronyd chrony; do
        if command -v systemctl >/dev/null 2>&1 && systemctl cat "$svc.service" >/dev/null 2>&1; then
            echo "$svc"
            return 0
        fi
    done
    die "cannot determine chrony service name on this system (set CHRONY_SVC=chronyd|chrony)"
}

# 从 chronyd 命令行（NUL 分隔的 cmdline 文件）中提取 -f 指定的配置文件
parse_chrony_conf_arg() { # $1=cmdline 文件路径
    local file=$1 tok prev="" path=""
    [ -r "$file" ] || return 1
    while IFS= read -r -d '' tok; do
        if [ "$prev" = "-f" ]; then path=$tok; break; fi
        case "$tok" in
            -f) prev="-f" ;;
            -f?*) path=${tok#-f}; break ;;
        esac
    done < "$file"
    [ -n "$path" ] || return 1
    printf '%s\n' "$path"
}

# 运行中 chronyd 的 -f 配置路径（没有运行中的 chronyd / 未带 -f 时返回 1）
chrony_proc_conf() {
    local pid=""
    if command -v pgrep >/dev/null 2>&1; then
        pid=$(pgrep -xo chronyd 2>/dev/null || true)
    elif command -v ps >/dev/null 2>&1; then
        pid=$(ps -eo pid=,comm= 2>/dev/null | awk '$2 == "chronyd" { p = $1 } END { print p }' || true)
    fi
    [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ] || return 1
    parse_chrony_conf_arg "/proc/$pid/cmdline"
}

chrony_installed() {
    command -v chronyc >/dev/null 2>&1
}

install_chrony() {
    local family pm pkgs
    family=$(detect_family) || die "cannot tell the package family of this host (no apt-get/dnf/yum in PATH) - install chrony manually, then re-run"
    case $family in
        deb)  pm=apt-get; pkgs=chrony ;;
        rhel) if command -v dnf >/dev/null 2>&1; then pm=dnf; else pm=yum; fi; pkgs=chrony ;;
    esac
    echo "Installing chrony via $pm ..."
    DEBIAN_FRONTEND=noninteractive $pm install -y $pkgs
}

# ---------- apply ----------

# 时区: 优先 timedatectl；没有 systemd 的机器退回 /etc/localtime 软链
set_timezone() {
    local tz=$1
    [ -e "$ZONEINFO_DIR/$tz" ] || die "unknown timezone: $tz (see: timedatectl list-timezones)"
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-timezone "$tz"
    else
        ln -snf "$ZONEINFO_DIR/$tz" /etc/localtime
    fi
    echo "[ok] timezone: $tz"
}

# 写 chrony 配置: 只保留与我们相关的核心指令，整份替换（原文件已备份）。
# makestep 1.0 3: 头 3 次更新里偏差超过 1 秒才步进——避免大偏差机器一步跳穿
write_chrony_conf() { # $1=输出路径 $2=逗号分隔的服务器列表
    local conf=$1 servers=$2 s
    mkdir -p "$(dirname "$conf")"
    {
        echo "# written by setup-time.sh v$VERSION at $(date '+%F %T')"
        echo "# previous config backed up at: $BACKUP_DIR"
        echo "driftfile /var/lib/chrony/drift"
        echo "makestep 1.0 3"
        echo "rtcsync"
        IFS=,
        for s in $servers; do
            echo "server $s iburst"
        done
        unset IFS
    } > "$conf"
    chmod 644 "$conf"
}

# 等同步到位: chronyc tracking 出现 Leap status Normal 且有 stratum 即视为同步。
# 大偏差机器要追几分钟，这里最多等 wait_secs 秒，等不到不算失败（服务在跑就行），
# 最后一行 WARN 说清楚
wait_sync() { # $1=最多等几秒
    local wait_secs=$1 i=0 leap stratum
    while [ "$i" -lt "$wait_secs" ]; do
        leap=$(chronyc tracking 2>/dev/null | awk -F': *' '/^Leap/{print $2}')
        stratum=$(chronyc tracking 2>/dev/null | awk -F': *' '/^Stratum/{print $2}')
        if [ "$leap" = "Normal" ] && [ -n "$stratum" ] && [ "$stratum" -gt 0 ] 2>/dev/null; then
            echo "[ok] synchronized (stratum $stratum)"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "[warn] not synchronized yet (stratum ${stratum:-?}, leap ${leap:-?})"
    echo "       the service is running and will catch up; large offsets take minutes:"
    echo "       check with: setup-time.sh status"
    return 0
}

do_apply() {
    need_root "$@"
    local tz="$DEFAULT_TZ" servers="$DEFAULT_SERVERS" assume=0 opt
    while getopts ":z:S:yh" opt; do
        case $opt in
            z) tz=$OPTARG ;;
            S) servers=$OPTARG ;;
            y) assume=1 ;;
            h) usage; exit 0 ;;
            \?) die "unknown option: -$OPTARG" ;;
        esac
    done
    local conf svc current
    conf=$(chrony_conf)
    svc=$(chrony_svc)

    echo "============================================"
    echo " Timezone  : $tz"
    echo " NTP       : ${servers//,/ }"
    echo " Config    : $conf"
    echo "============================================"
    if chrony_installed; then
        current=$(timedatectl show -p Timezone -p NTPSynchronized -value 2>/dev/null | tr '\n' ' ' || true)
        echo "Current    : ${current:-unknown}"
    else
        echo "Current    : chrony not installed"
    fi
    if [ "$assume" -ne 1 ]; then
        if [[ -t 0 ]]; then
            local reply
            read -r -p "Proceed? [y/N]: " reply
            case $reply in y|Y) ;; *) die "Cancelled" ;; esac
        else
            die "Non-interactive: pass -y"
        fi
    fi

    mkdir -p "$BACKUP_DIR"
    if [ -f "$conf" ]; then
        cp -a "$conf" "$BACKUP_DIR/"
        echo "Backed up existing chrony config -> $BACKUP_DIR"
    fi

    # 缺才装；已装时不动包（离线机器升级是另一回事）
    if ! chrony_installed; then
        install_chrony
    else
        echo "[info] chrony already installed"
    fi

    set_timezone "$tz"
    write_chrony_conf "$conf" "$servers"
    # enable --now 对已 active 的服务不会重启，新写的 chrony.conf 不会生效；
    # 必须显式 restart，确保重跑本步骤也能加载新配置。
    systemctl enable "$svc" >/dev/null 2>&1 || true
    systemctl restart "$svc"
    echo "[ok] service: $svc enabled and restarted"
    wait_sync 15

    echo ""
    echo "Verify: setup-time.sh status"
    echo "[STATUS] ok"
}

# ---------- status（只读，无 root 也能跑） ----------
do_status() {
    local tz ntp synced
    if command -v timedatectl >/dev/null 2>&1; then
        tz=$(timedatectl show -p Timezone -value 2>/dev/null || true)
        ntp=$(timedatectl show -p NTP -value 2>/dev/null || true)
        synced=$(timedatectl show -p NTPSynchronized -value 2>/dev/null || true)
    else
        tz=$(readlink /etc/localtime 2>/dev/null | sed 's|^.*zoneinfo/||')
        ntp="?"
        synced="?"
    fi
    echo "timezone : ${tz:-unknown}"
    echo "ntp      : ${ntp:-unknown}"
    echo "synced   : ${synced:-unknown}"
    if command -v chronyc >/dev/null 2>&1; then
        chronyc tracking 2>/dev/null | grep -E '^(Stratum|System time|Last offset|Leap)' || true
        echo "sources  :"
        chronyc sources 2>/dev/null | head -6 || true
    else
        echo "chronyc  : not installed"
    fi
}

main() {
    case "${1:-help}" in
        apply)  shift; do_apply "$@" ;;
        status) do_status ;;
        version|-V|--version) echo "setup-time.sh v$VERSION" ;;
        help|-h|--help) usage ;;
        *)      usage; die "unknown action: $1" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
