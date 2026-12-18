#!/usr/bin/env bash
# ============================================================
# kvm-setup.sh —— Ubuntu 宿主机的 KVM 装机与虚拟机管理工具
#
# 把一台新装好的 Ubuntu 机器变成 KVM 宿主机，并负责后续虚拟机的
# 日常管理。与本内网工具链配套使用:
#
#   kvm-setup.sh check                 # 硬件就绪检查（VT-x/AMD-V、嵌套虚拟化）
#   kvm-setup.sh oslist                # 列出本机能指定的系统代号（create 的 -o 值）
#   kvm-setup.sh osdb-update           # 更新 oslist 的数据源 osinfo-db（缺新 Fedora 条目时用）
#   kvm-setup.sh img-url [-o XX] [--cloud URL]   # 预览云镜像 URL（只探测不下载）
#   kvm-setup.sh install [--gui]       # 安装 qemu-kvm + libvirt（--gui 加图形界面）
#   kvm-setup.sh bridge -i ens18       # 桥接宿主机网卡 -> br0（VM 直接进内网）
#   kvm-setup.sh natrange 192.168.100.0/24   # 修改 default NAT 网段（勿与内网重叠）
#   kvm-setup.sh create -n vm1 --cloud # 创建 VM（cloud-init 自动注入账号密码）
#   kvm-setup.sh list | console NAME | start NAME | stop NAME [-f]
#   kvm-setup.sh destroy NAME [-y]     # ⚠️ 永久删除 VM + 磁盘，不是停机！
#   kvm-setup.sh autostart NAME on|off # 控制宿主机开机时是否自动启动该 VM
#   kvm-setup.sh unbridge [-b br0]     # 撤销桥接（网卡恢复直连 IP）
#   kvm-setup.sh uninstall [-y] [--purge-disks]   # 卸载 KVM 本体
#
# 新机器的典型流程:
#   1. setup-ip.sh     宿主机静态 IP
#   2. setup-proxy.sh  代理接入（本内网无直接出网能力）
#   3. kvm-setup.sh install
#   4. kvm-setup.sh bridge -i <网卡>     ← 可选: 不做则 VM 走 NAT，
#                                          只能从宿主机访问，进不了内网
#   5. kvm-setup.sh create -n vm1 --cloud
#   6. 进 VM 里再跑一遍 setup-ip.sh + setup-proxy.sh
#
# 注意:
#   * bridge 会把宿主机 IP 移到 br0 上，网络会瞬断；netplan 路径用
#     netplan try（60 秒不确认自动回滚），请备好物理控制台
#   * create --cloud 通过代理环境下载云镜像（先跑 setup-proxy.sh 并重新登录）
#   * stop 是优雅关机（保留 VM）；destroy 是永久删除 VM+磁盘，两者别混
#   * SSH 下跑 bridge/unbridge 的已知边界情况: 网络切换瞬间旧会话可能冻住，
#     残留的 netplan try 进程会持有 /run/netplan/netplan-try.ready 锁、
#     挡住后续 netplan apply。清理三步:
#       pkill -f "netplan try"
#       rm -f /run/netplan/netplan-try.ready
#       netplan apply
#     预防: 这类命令别带 | tee 管道；有条件就在物理控制台跑
#   * 本文件注释为中文说明；所有运行时输出保持英文，避免服务器终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.15"

# 调试模式: sudo DEBUG=1 bash kvm-setup.sh <action> ... 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

# ---------- 默认参数 ----------
# GUI 上传脚本的远端目录（与 setup-gui/src/scripts.rs 的 APP_DIR 保持一致）
APP_DIR=".config/linux-setup-gui"
DEFAULT_OS_VARIANT="ubuntu24.04"
# os-variant 不决定装什么系统（装什么由 --iso/--cloud 镜像决定），
# 只影响 libvirt 为客户机选择的优化虚拟硬件。传错/传旧问题不大；
# 不认识的值用 osinfo-query os 或 virt-install --osinfo list 查询
# 云镜像默认走国内源(直连可达、速度快)，并按 os-variant 自动选择（见下方 cloud_img_pair）。
# 国内源分工（2026-12 实测 200）: Ubuntu=清华 TUNA，CentOS/Debian=南大 NJU，
# Fedora=中科大 USTC（文件名带点版本号，动态解析目录取最新，见 resolve_fedora_cloud）
# （TUNA 没有镜像 centos-cloud/debian-cdimage，且 ubuntu-cloud-images 目录已改版为
#  <代号>/current/，旧 releases/ 路径已 404——别再写回 releases 结构）
# 未来版本的自适应: CentOS Stream N 与 Fedora NN 无需改代码；Ubuntu/Debian 的
# 国内源路径按"代号"组织、代号没法从版本号推出，新版本在 ubuntu_codename/
# debian_codename 里加一行即可直连国内源，不加则 Ubuntu 落官方直链、Debian 警告回落
# 检测不可达时自动回退官方源(需代理)。--cloud 手动指定 URL 则不做回退。
# 注意: 装什么系统由镜像决定，os-variant 只影响 libvirt 的虚拟硬件优化
IMG_BASE_TUNA="https://mirrors.tuna.tsinghua.edu.cn"
IMG_BASE_NJU="https://mirrors.nju.edu.cn"
# 默认镜像 = os-variant 缺省值(ubuntu24.04)用的那条；官方回退 = 同版本官方直链
DEFAULT_CLOUD_IMG="$IMG_BASE_TUNA/ubuntu-cloud-images/noble/current/noble-server-cloudimg-amd64.img"
CLOUD_IMG_OFFICIAL="https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-amd64.img"

# Fedora 云镜像没有 -latest 稳定文件名（文件名带点版本号，如
# Fedora-Cloud-Base-Generic-43-1.6.x86_64.qcow2，每次 compose 都会变），
# 只能从镜像目录列表动态解析最新文件。USTC 目录是纯 HTML 可 grep。
# EOL 的 Fedora 会被镜像源整目录清掉（2026-12 实测 42: USTC 404、官方
# releases/ 目录空、文件移到 archives.fedoraproject.org）——第三跳走官方归档。
# 注意: 本函数必须在"解析不到"时安静地返回空+0（输出空串由 caller 提示），
# 不能因 grep 无匹配/尾句测试失败触发 set -e/ERR trap 把整个脚本判死
# （v1.13 的教训：pipefail 让 87 行的 grep 直接 abort，优雅回退没机会跑）。
resolve_fedora_cloud() { # $1=osvar (fedoraNN*) -> "CN_URL OFFICIAL_URL" 或单 URL 或空（总是返回 0）
    local rel
    rel=$(printf '%s' "$1" | tr -d '-')
    rel=${rel#fedora}
    rel=${rel%%[!0-9]*}
    [ -n "$rel" ] || return 0
    local base url cn official
    # 三跳: USTC(国内直连) -> 官方 releases(需代理/重定向) -> 官方 archive(EOL 版本)
    base="https://mirrors.ustc.edu.cn/fedora/releases/$rel/Cloud/x86_64/images"
    # 国内镜像必须直连：代理常对 mirrors.* 返回 403；--noproxy '*' 只影响这条 curl
    url=$(curl -s --noproxy '*' --max-time 15 "$base/" 2>/dev/null \
        | grep -oE 'Fedora-Cloud-Base-Generic-[0-9.-]+\.x86_64\.qcow2' | sort -uV | tail -1 || true)
    if [ -n "$url" ]; then
        # 同时给官方候选：国内源真不可达时，create/img-url 有回退目标，不会卡在同一个 403 URL
        cn="$base/$url"
        official="https://download.fedoraproject.org/pub/fedora/linux/releases/$rel/Cloud/x86_64/images/$url"
        echo "$cn $official"
        return 0
    fi
    # 国内源没有（多半是 EOL 或未发布）→ 官方目录结构相同，重定向到官方镜像
    base="https://download.fedoraproject.org/pub/fedora/linux/releases/$rel/Cloud/x86_64/images"
    url=$(curl -sL --max-time 20 "$base/" 2>/dev/null \
        | grep -oE 'Fedora-Cloud-Base-Generic-[0-9.-]+\.x86_64\.qcow2' | sort -uV | tail -1 || true)
    if [ -z "$url" ]; then
        # EOL 版本官方 releases/ 只剩空壳 → 归档库（国内无 fedora-archive 镜像，直连官方）
        base="https://archives.fedoraproject.org/pub/archive/fedora/linux/releases/$rel/Cloud/x86_64/images"
        url=$(curl -s --max-time 20 "$base/" 2>/dev/null \
            | grep -oE 'Fedora-Cloud-Base-Generic-[0-9.-]+\.x86_64\.qcow2' | sort -uV | tail -1 || true)
    fi
    if [ -n "$url" ]; then
        echo "$base/$url"
    fi
    return 0
}

# ---------- 版本 -> 代号映射表 ----------
# TUNA 的 Ubuntu 云镜像按"代号"组织路径，代号没法从版本号推出，只能查表；
# Debian 官方路径同样按代号组织。
# 出新版本后在表里加一行即可继续直连国内源；不加也装得了:
#   Ubuntu: 自动落官方 releases/<版本>/ 直链(需代理)
#   Debian: 回落 Ubuntu 镜像并打警告(注意此时系统不对，建议手填 --cloud URL)
# CentOS Stream / Fedora 无需查表: 路径里有版本号或稳定名，自动适配未来版本
ubuntu_codename() { # $1=版本号(24.04 等)。只列国内源当前还在镜像的;
    # EOL 代号被镜像站清理后(如 plucky/oracular 已被 TUNA 删除)删掉即可，
    # 删了也装得了——探测 404 自动落官方 releases/<版本>/ 直链
    case $1 in
        20.04) echo focal ;;
        22.04) echo jammy ;;
        24.04) echo noble ;;
        25.10) echo questing ;;
        *)     return 1 ;;
    esac
}

debian_codename() { # $1=大版本号(12 等)。收录标准: 国内源(NJU)目录实测还在的;
    # 实测 NJU 已清理 stretch(9) 及更老，官方 cloud.debian.org 亦如此 -> 老版本走 ISO
    case $1 in
        10) echo buster ;;
        11) echo bullseye ;;
        12) echo bookworm ;;
        13) echo trixie ;;
        14) echo forky ;;
        *)  return 1 ;;
    esac
}

# 默认云镜像选择: 按 os-variant 自动适配，输出 "国内镜像 官方镜像" 两个 URL
cloud_img_pair() { # $1=osvar
    local rel codename v
    case "$1" in
        ubuntu*)
            v=${1#ubuntu}; v=${v#-}; v=${v%%-*}
            if codename=$(ubuntu_codename "$v"); then
                echo "$IMG_BASE_TUNA/ubuntu-cloud-images/$codename/current/$codename-server-cloudimg-amd64.img \
https://cloud-images.ubuntu.com/releases/$v/release/ubuntu-$v-server-cloudimg-amd64.img"
            else
                echo "WARNING: no TUNA codename mapped for '$1' (EOL or not-yet-mirrored)." >&2
                echo "         Trying official cloud-images.ubuntu.com (proxy needed; " >&2
                echo "         NOTE: official purges <=16.04 too). To use TUNA, add '$v' to ubuntu_codename()." >&2
                echo "https://cloud-images.ubuntu.com/releases/$v/release/ubuntu-$v-server-cloudimg-amd64.img \
https://cloud-images.ubuntu.com/releases/$v/release/ubuntu-$v-server-cloudimg-amd64.img"
            fi ;;
        centos*)
            rel=$(printf '%s' "$1" | tr -d '-')
            rel=${rel#centos}; rel=${rel#stream}; rel=${rel%%[!0-9]*}
            if [ "$rel" -ge 9 ] 2>/dev/null; then
                echo "$IMG_BASE_NJU/centos-cloud/centos/${rel}-stream/x86_64/images/CentOS-Stream-GenericCloud-${rel}-latest.x86_64.qcow2 \
https://cloud.centos.org/centos/${rel}-stream/x86_64/images/CentOS-Stream-GenericCloud-${rel}-latest.x86_64.qcow2"
            elif [ "$rel" -eq 7 ] || [ "$rel" -eq 6 ]; then
                # EOL 且国内镜像站已清理; 官方 cloud.centos.org 还留着 GenericCloud 但服务不稳定(502 频发)
                echo "WARNING: CentOS $rel is EOL: no China mirror carries it anymore." >&2
                echo "         Official still serves it (unreliably):" >&2
                echo "           https://cloud.centos.org/centos/$rel/x86_64/images/CentOS-$rel-x86_64-GenericCloud.qcow2" >&2
                echo "         Pass that URL via --cloud, or better pick a supported release." >&2
                echo ""
            else
                echo "WARNING: CentOS $rel has NO official cloud images at all (pre-cloud-init era)." >&2
                echo "         Even if you find one, password injection needs cloud-init in the guest." >&2
                echo "         Install via --iso instead (ISOs: vault.centos.org)." >&2
                echo ""
            fi ;;
        debian*)
            rel=$(printf '%s' "$1" | tr -d '-')
            rel=${rel#debian}; rel=${rel%%[!0-9]*}
            if codename=$(debian_codename "$rel"); then
                echo "$IMG_BASE_NJU/debian-cdimage/cloud/$codename/latest/debian-$rel-generic-amd64.qcow2 \
https://cloud.debian.org/images/cloud/$codename/latest/debian-$rel-generic-amd64.qcow2"
            else
                echo "WARNING: no codename mapped for '$1' (new Debian release?)." >&2
                echo "         Add '$rel' to debian_codename() in this script, or pass --cloud URL." >&2
                echo ""
            fi ;;
        fedora*)
            local fed
            fed=$(resolve_fedora_cloud "$1")
            if [ -n "$fed" ]; then
                echo "$fed"
            else
                echo "WARNING: cannot resolve a Fedora cloud image for '$1' (USTC + official + archive all failed;" >&2
                echo "         check network/proxy, or pick a supported release at https://alt.fedoraproject.org/cloud/," >&2
                echo "         or pass --cloud <URL> manually)" >&2
                echo ""
            fi ;;
        *)
            echo "WARNING: no default cloud image for os-variant '$1'." >&2
            echo "         The OS comes from the image, not os-variant!" >&2
            echo "         Pass --cloud <URL> for this distro (or use --iso)." >&2
            echo "" ;;
    esac
}

# 国内镜像必须直连：GUI 配的代理常对 mirrors.* 返回 403，但标签仍写 "CN mirror, direct"。
# $1=URL，其余参数原样传给 wget；官方源继续走环境代理。
wget_for_url() {
    local url=$1
    shift
    case "$url" in
        http://mirrors.*|https://mirrors.*) command wget --no-proxy "$@" "$url" ;;
        *)                                   command wget "$@" "$url" ;;
    esac
}

# 日志尽量少：wget 全程 --quiet，只在开始/结束各打一行；下载中不刷进度，
# 避免 GUI 日志缓冲被高频输出拖垮。
wget_quiet_progress() { # $1=URL $2=输出文件
    local url=$1 out=$2
    echo "[info] downloading cloud image..."
    wget_for_url "$url" --quiet --tries=2 --timeout=30 -O "$out" \
        || die "download failed: $url"
    echo "[ok] download complete: $(basename "$out")"
}

VM_DIR="/var/lib/libvirt/images"

# 按 os-variant 找已下载过的云镜像缓存：联网解析目录失败时直接用它，
# 不必因为镜像站目录临时不可达就否定本地已有镜像。只匹配同版本，避免旧版顶包。
cached_cloud_image_for() { # $1=osvar -> 缓存路径或空（总是返回 0）
    local osvar=$1 rel
    case "$osvar" in
        fedora*)
            rel=$(printf '%s' "$osvar" | tr -d '-')
            rel=${rel#fedora}
            rel=${rel%%[!0-9]*}
            [ -n "$rel" ] || return 0
            ls -1 "$VM_DIR"/.cache-Fedora-Cloud-Base-Generic-"${rel}"-*.qcow2 2>/dev/null \
                | sort -V | tail -1 || true
            ;;
    esac
    return 0
}

TS=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="/var/backups/kvm-config/$TS"

die() {
    echo "[ERROR] $*" >&2
    exit 1
}

on_error() {
    local rc=$1 cmd=$2 line=$3
    echo "" >&2
    echo "[ERROR] kvm-setup.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    [ -d "$BACKUP_DIR" ] && echo "Configs backed up at: $BACKUP_DIR" >&2
    echo "        debug: sudo DEBUG=1 bash $0 <action> ...   (full trace)" >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "'$1' not found - run: kvm-setup.sh install"
}

# IPv4 <-> 32 位整数互转（natrange 的网段计算用；bash 64 位整型足够）
ip2int() {
    local IFS=.
    set -- $1
    echo $(( ($1 << 24) | ($2 << 16) | ($3 << 8) | $4 ))
}
int2ip() {
    echo "$(( ($1 >> 24) & 255 )).$(( ($1 >> 16) & 255 )).$(( ($1 >> 8) & 255 )).$(( $1 & 255 ))"
}

# 帮助信息：保持英文输出（服务器终端中文乱码问题）
usage() {
    echo "kvm-setup.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash kvm-setup.sh <action> [options]

  check                hardware readiness (VT-x/AMD-V, nested virtualization)
  oslist               list OS variants (-o) supported by this host
  osdb-update [--from FILE] [--no-upstream]   refresh osinfo-db (oslist data)
                       distro repo first; local file next; upstream last.
                       --no-upstream keeps it fully offline (--from helps too)
  img-url [-o XX] [--cloud URL]   preview/verify the default cloud image URL
  install [--gui]      install qemu + libvirt stack (+virt-manager GUI)
  bridge -i <nic>      bridge host NIC -> br0 (VMs join the LAN)
  natrange <CIDR>      rewrite the default NAT network range, e.g. 192.168.100.0/24
                       options: [--dhcp-start IP] [--dhcp-end IP] [-y]
                       (must NOT overlap the host LAN - use bridge for that)
  unbridge [-b br0]    undo the bridge (NIC back to direct IP)
  create -n vm1 --cloud [URL] | --iso FILE
      options: [-m MB] [-c CPU] [-s GB] [-u user] [-p pass]
               [-o os-variant] [--bridge br0 | --nat] [--autostart]
  list                 list all VMs
  start <name>         power on a VM
  stop <name> [-f]     graceful shutdown (-f = force power off)
  console <name>       attach serial console (exit with Ctrl+])
  destroy <name> [-y]  PERMANENTLY delete VM + disk (not a stop!)
  snapshot <name> [tag]        create a snapshot (default tag: snap-<timestamp>)
  snapshot-list <name>         list snapshots of a VM
  snapshot-restore <name> <tag> [-y]   revert VM to a snapshot (changes since are LOST)
  snapshot-delete <name> <tag>         delete a snapshot
  clone <src> -n <new> [-y]    full disk clone of a shut-off VM (virt-clone)
  autostart <name> on|off   control auto-start at host boot
  uninstall [-y] [--purge-disks]   remove the KVM stack itself

Typical flow: setup-ip.sh -> setup-proxy.sh -> install -> [bridge] -> create
  (bridge is OPTIONAL: skip it and VMs run behind NAT, host-only access)

  help create          detailed explanation of every "create" option

EOF
}

# create 子命令的详细参数说明（help create 查看；输出保持英文）
usage_create() {
    cat <<'EOF'
create: create a new VM

Required:
  -n <name>        VM name (unique on this host). It doubles as the VM
                   hostname, the disk file name
                   (/var/lib/libvirt/images/<name>.qcow2) and the name
                   used by start/stop/destroy/console. Example: -n vm1

Install source (pick exactly ONE):
  --cloud [URL]    cloud-image mode (recommended): downloads the image,
                   boots unattended and injects the login user + password
                   automatically - no interactive install.
                   Optional URL overrides the default Ubuntu 24.04 image,
                   e.g. a Debian cloud image URL.
  --iso <file>     classic install from an ISO file: requires finishing
                   the interactive install via "console <name>".

Optional:
  -m <MB>          memory in MB (default 2048)
  -c <N>           vCPU count (default 2)
  -s <GB>          disk size in GB (default 20)
  -u <user>        login user to create inside the VM
                   (default: the user who ran sudo, else "ubuntu")
  -p <pass>        login password (recommended: always set it explicitly
                   and record it; if omitted, a random 16-char password is
                   generated and printed once after creation)
  -o <variant>     os-variant: NOT which OS gets installed (the image
                   decides that); it only tunes virtual hardware for the
                   guest. Valid values: "oslist"; a near match is fine.
  --bridge <br>    attach to a bridge so the VM joins the LAN (default br0)
  --nat            use the NAT network (192.168.122.x, reachable from the
                   host only). If neither given: bridge if br0 exists,
                   otherwise NAT.
  --autostart      power on automatically when the host boots

Examples:
  sudo bash kvm-setup.sh create -n vm1 --cloud -p 'YourPass123'
  sudo bash kvm-setup.sh create -n db1 --cloud -m 4096 -s 50 --bridge br0 --autostart -p 'YourPass123'
  sudo bash kvm-setup.sh create -n deb1 --cloud \
      https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-amd64.qcow2 -o debian12
  sudo bash kvm-setup.sh create -n win1 --iso /path/win11.iso -m 4096 -c 4
EOF
}

# ---------- check：硬件就绪检查 ----------
do_check() {
    local ok=1 n virt
    echo "== 1. CPU virtualization extensions"
    n=$(grep -Ec 'vmx|svm' /proc/cpuinfo || true)
    if [ "$n" -gt 0 ]; then
        echo "   [ok] VT-x/AMD-V present"
    else
        echo "   [FAIL] no vmx/svm flags - enable virtualization in BIOS or use another machine"
        ok=0
    fi
    virt=$(systemd-detect-virt 2>/dev/null || true)
    # systemd-detect-virt 在物理机上会打印 "none" 并退出码 1；
    # 归一化处理，避免误入嵌套虚拟化分支
    if [ -z "$virt" ] || [ "$virt" = "none" ]; then virt="none"; fi
    if [ "$virt" != "none" ]; then
        echo "   [warn] this host is itself a VM ($virt): nested virtualization required"
        local p
        for p in /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested; do
            if [ -f "$p" ]; then
                echo "          $(basename "$(dirname "$p")") nested=$(cat "$p")"
            fi
        done
    fi

    echo "== 2. Distro & resources"
    if [ -r /etc/os-release ]; then
        . /etc/os-release
        echo "   $PRETTY_NAME"
        if [ "${ID:-}" != "ubuntu" ]; then
            echo "   [warn] written for Ubuntu; other distros need their own packages"
        fi
    fi
    # 中文 locale 下 free 的表头是"内存："，强制 C locale 保证 awk 能匹配
    echo "   mem : $(LC_ALL=C free -h | awk '/^Mem:/{print $2" total, "$7" available"}')"
    local disk_target="/var/lib/libvirt"
    [ -d "$disk_target" ] || disk_target="/"
    echo "   disk: $(df -h "$disk_target" | awk 'NR==2{print $4" free at "$6}')"

    echo "== 3. KVM stack"
    if lsmod 2>/dev/null | grep -q '^kvm'; then
        echo "   [ok] kvm module loaded"
    else
        echo "   [info] kvm module not loaded yet (normal before install)"
    fi
    command -v virsh >/dev/null 2>&1 && echo "   [ok] libvirt installed" || echo "   [info] libvirt not installed (run: kvm-setup.sh install)"

    echo ""
    if [ "$ok" -eq 1 ]; then
        echo "Hardware READY. Next: sudo bash $0 install"
    else
        echo "Hardware NOT ready - see [FAIL] above."
        return 1
    fi
}

# ---------- img-url：解析云镜像 URL 并当场探测（不下载、不建 VM） ----------
# GUI「预览云镜像 URL」按钮用；把"会不会 404"提前到创建之前回答:
#   * 默认路径: 按 os-variant 走 cloud_img_pair 解析 + 国内源探测(失败自动回退官方)
#   * --cloud 手填: 只探测这个 URL
#   * URL 不可达(404/网络不通)在这里就报错退出，而不是等到下载 350MB 时才炸
do_img_url() {
    local osvar="$DEFAULT_OS_VARIANT" user_url="" pair url official hdr size tag
    while [ $# -gt 0 ]; do
        case $1 in
            -o) osvar=$2; shift 2 ;;
            --cloud) if [ -n "${2:-}" ] && [[ "${2:-}" != -* ]]; then user_url=$2; shift 2; else shift 1; fi ;;
            *) die "img-url: unknown argument $1 (usage: img-url [-o OSVAR] [--cloud URL])" ;;
        esac
    done
    command -v wget >/dev/null 2>&1 || die "wget not found"
    # 防御: GUI 注入链路失效时模板占位符会原样残留，回落默认而不是把 "{osvar}" 当变体名
    case "$osvar" in '{osvar}'|'') osvar="$DEFAULT_OS_VARIANT" ;; esac

    if [ -n "$user_url" ]; then
        url=$user_url
    else
        pair=$(cloud_img_pair "$osvar")
        [ -n "$pair" ] || die "no default cloud image for os-variant '$osvar' (see WARNING above)"
        read -r url official <<< "$pair"
        if ! wget_for_url "$url" -q --spider --tries=1 --timeout=8; then
            if [ -n "$official" ]; then
                echo "WARNING: china mirror check failed, falling back to official (proxy needed)"
                url=$official
            else
                echo "WARNING: cloud-image check failed for $url"
            fi
        fi
    fi

    case "$url" in
        https://mirrors.*) tag="CN mirror, direct" ;;
        *)                 tag="OFFICIAL, proxy may be needed" ;;
    esac

    # HEAD 探测 + 顺便拿文件大小; 失败(404/断网)在这里就死，错误信息带 URL
    hdr=$(wget_for_url "$url" -q --spider --server-response --tries=1 --timeout=8 2>&1) \
        || die "image URL unreachable (404 or network): $url"
    size=$(printf '%s\n' "$hdr" | awk -F': ' 'tolower($1) ~ /content-length/ {v=$NF} END {printf "%.0f", v+0}')
    echo "[info] cloud image ($tag): $url"
    if [ -n "$size" ] && [ "$size" -gt 0 ] 2>/dev/null; then
        echo "[ok] reachable, size $(awk -v b="$size" 'BEGIN{printf "%.0f MB", b/1048576}')"
    else
        echo "[ok] reachable (size unknown)"
    fi
    echo "[STATUS] ok"
}

# ---------- oslist：列出本机可用的 os-variant（create 的 -o 值） ----------
# 来源是宿主机的 osinfo-db；列不出来的系统照样能装，用最接近的代号即可
do_oslist() {
    need_cmd virt-install
    echo "== OS variants (-o) known to this host, common families =="
    echo "   (full power: any OS can be installed; the id only tunes virtual hardware)"
    echo ""

    if command -v osinfo-query >/dev/null 2>&1; then
        # osinfo-tools 提供: 带名称和版本号的详细信息
        osinfo-query os --fields short-id,name,version 2>/dev/null \
            | grep -iE 'ubuntu|debian|rocky|almalinux|centos|fedora|opensuse|suse|win|freebsd' \
            || echo "   (none matched; update the data: sudo apt install osinfo-db)"
        echo ""
        echo "Full list: osinfo-query os"
    else
        # 只装了 virt-install 时的兜底: --osinfo list(4.x) / --os-variant list(2.x)
        local out
        out=$(virt-install --osinfo list 2>/dev/null) || true
        if [ -z "$out" ]; then
            out=$(virt-install --os-variant list 2>/dev/null) || true
        fi
        if [ -z "$out" ]; then
            echo "   (virt-install could not list variants; try: sudo apt install osinfo-tools)"
        else
            echo "$out" | grep -iE 'ubuntu|debian|rocky|almalinux|centos|fedora|opensuse|suse|win|freebsd' \
                || echo "   (none matched in: $out)"
        fi
        echo ""
        echo "Richer list: sudo apt install osinfo-tools && osinfo-query os"
    fi

    echo ""
    echo "Example: sudo bash $0 create -n vm1 --cloud -o ubuntu24.04 -p 'YourPass123'"
}

# ---------- osdb-update：更新宿主机的 osinfo-db（oslist 的数据源） ----------
# 背景: osinfo-db 是发行版打包的数据快照，Ubuntu/RHEL 稳定版仓库常年停在旧版本
# （缺新 Fedora 条目，oslist 下拉就没有）。上游发布站 2026 年从 pagure 迁到
# GitLab（osinfo-db-latest.xz 旧短链已 404，别写回）。
# 策略按"不经外网优先"排序:
#   1) 发行版包升级（走国内镜像源；Fedora 宿主机通常一步到位）
#   2) 升级后已含目标 fedora 条目 → 完成，全程不碰 GitLab
#   3) 本地 release 包：--from FILE，或 GUI 文件传输放到 <家目录>/APP_DIR 下
#   4) 最后才从上游 GitLab 下载（--no-upstream 可禁用，纯离线）
# OSDB_MIN_FEDORA 跟随脚本 VERSION 维护：db v20260812 收录到 fedora44。
OSDB_MIN_FEDORA=44
OSDB_RELEASE="v20260812"

# osinfo-db 里最新的 fedoraNN 条目号（无 fedora 条目或 osinfo-query 缺失时输出空）
osdb_fedora_max() {
    local ids
    if command -v osinfo-query >/dev/null 2>&1; then
        ids=$(osinfo-query os --fields short-id 2>/dev/null || true)
    else
        # 与 oslist 同口径：只装 virt-install 时也能判断 osinfo-db 新旧，
        # 避免把"查不到"误当成"数据库太旧"而白走一趟上游下载。
        ids=$(virt-install --osinfo list 2>/dev/null || true)
        if [ -z "$ids" ]; then
            ids=$(virt-install --os-variant list 2>/dev/null || true)
        fi
    fi
    printf '%s\n' "$ids" \
        | grep -oE 'fedora[0-9]+' | grep -oE '[0-9]+' | sort -n | tail -1 || true
}

do_osdb_update() {
    need_root "$@"
    local from="" no_upstream=0
    while [ $# -gt 0 ]; do
        case $1 in
            --from)       [ -n "${2:-}" ] || die "osdb-update: --from needs a file path"; from=$2; shift 2 ;;
            --no-upstream) no_upstream=1; shift ;;
            *) die "osdb-update: unknown argument $1 (usage: osdb-update [--from FILE] [--no-upstream])" ;;
        esac
    done

    # 导入工具缺失时先补装（走发行版源，不经 GitLab；oslist 依赖的 osinfo-query 顺带确认）
    if ! command -v osinfo-db-import >/dev/null 2>&1; then
        echo "[info] osinfo-db-import not found, installing from distro repo..."
        if command -v dnf >/dev/null 2>&1; then
            dnf install -y osinfo-db-tools || die "dnf install osinfo-db-tools failed"
        elif command -v yum >/dev/null 2>&1; then
            yum install -y osinfo-db-tools || die "yum install osinfo-db-tools failed"
        elif command -v apt-get >/dev/null 2>&1; then
            apt-get update -qq || true
            apt-get install -y osinfo-db-tools || die "apt-get install osinfo-db-tools failed"
            command -v osinfo-db-import >/dev/null 2>&1 \
                || die "osinfo-db-import still missing after installing osinfo-db-tools"
        else
            die "no dnf/yum/apt-get; install osinfo-db-tools manually first"
        fi
    fi
    if command -v osinfo-query >/dev/null 2>&1; then
        :
    else
        echo "[info] osinfo-query missing - using virt-install list for freshness check (full list: install osinfo-tools)"
    fi

    local cur target=$OSDB_MIN_FEDORA
    cur=$(osdb_fedora_max)
    echo "[info] current newest fedora entry: ${cur:-none} (target >= $target)"

    # 第 1 跳：发行版包升级（可能不够新，失败不致命）
    echo "[info] [1/3] upgrading osinfo-db from distro repo..."
    if command -v dnf >/dev/null 2>&1; then
        dnf upgrade -y osinfo-db >/dev/null 2>&1 || echo "[info] dnf upgrade osinfo-db: skipped (not in repo or already newest)"
    elif command -v yum >/dev/null 2>&1; then
        yum upgrade -y osinfo-db >/dev/null 2>&1 || echo "[info] yum upgrade osinfo-db: skipped (not in repo or already newest)"
    elif command -v apt-get >/dev/null 2>&1; then
        apt-get update -qq || true
        apt-get install --only-upgrade -y osinfo-db >/dev/null 2>&1 || echo "[info] apt osinfo-db: skipped (already newest in repo)"
    else
        echo "[warn] no dnf/yum/apt-get, skip distro repo step"
    fi
    cur=$(osdb_fedora_max)
    echo "[info] after distro upgrade: ${cur:-none}"
    if [ "${cur:-0}" -ge "$target" ] 2>/dev/null; then
        echo "[ok] osinfo-db is fresh enough - no upstream fetch needed"
        echo "     re-run 'kvm-setup.sh oslist' (GUI: 列出可用 os-variant) to refresh"
        return 0
    fi

    # 第 2 跳：本地 release 包（--from 指定，或 GUI 文件传输放到脚本上传目录）
    if [ -z "$from" ]; then
        local uh
        # || true：getent 缺失/查不到时 pipefail 会让整条管道非零，set -e 会静默退出
        uh=$(getent passwd "${SUDO_USER:-$(id -un)}" 2>/dev/null | cut -d: -f6 || true)
        uh=${uh:-$HOME}
        from=$(ls -1 "$uh/$APP_DIR"/osinfo-db-*.tar.xz 2>/dev/null | sort -V | tail -1 || true)
        [ -n "$from" ] && echo "[info] found local osinfo-db package: $from"
    fi
    if [ -n "$from" ]; then
        echo "[info] [2/3] importing local package: $from"
        osinfo-db-import --system "$from" || die "import failed: $from (corrupt download? re-transfer it)"
        cur=$(osdb_fedora_max)
        echo "[info] after local import: ${cur:-none}"
        if [ "${cur:-0}" -ge "$target" ] 2>/dev/null; then
            echo "[ok] osinfo-db updated from local package"
            echo "     re-run 'kvm-setup.sh oslist' (GUI: 列出可用 os-variant) to refresh"
            return 0
        fi
    fi

    # 第 3 跳：上游 GitLab（国内网络可能不稳；--no-upstream 纯离线时跳过）
    if [ "$no_upstream" = "1" ]; then
        die "osinfo-db still below target ($cur < $target) and upstream fetch disabled (--no-upstream). Provide a package: osdb-update --from <file>"
    fi
    local ver="${OSDB_RELEASE#v}"
    local url="https://gitlab.com/api/v4/projects/libosinfo%2Fosinfo-db/packages/generic/release-assets/${OSDB_RELEASE}/osinfo-db-${ver}%2Etar%2Exz"
    echo "[info] [3/3] fetching upstream db from GitLab ($OSDB_RELEASE)..."
    local tmp="/tmp/osinfo-db-${ver}.tar.xz.$$"
    curl -sL --max-time 300 -o "$tmp" "$url" && [ -s "$tmp" ] \
        || { rm -f "$tmp"; die "download failed: $url (network? use --from with a manually transferred file, or --no-upstream to stop here)"; }
    echo "[info] importing $tmp"
    osinfo-db-import --system "$tmp" || { rm -f "$tmp"; die "import failed (downloaded file invalid?)"; }
    rm -f "$tmp"
    cur=$(osdb_fedora_max)
    echo "[info] after upstream import: ${cur:-none}"
    if [ "${cur:-0}" -ge "$target" ] 2>/dev/null; then
        echo "[ok] osinfo-db updated from upstream ($OSDB_RELEASE)"
        echo "     re-run 'kvm-setup.sh oslist' (GUI: 列出可用 os-variant) to refresh"
    else
        die "osinfo-db still below target ($cur < $target); newest upstream may not contain it yet - edit OSDB_RELEASE in this script"
    fi
}

# ---------- install：安装 KVM 工具链 ----------
do_install() {
    need_root "$@"
    local gui=0
    while [ $# -gt 0 ]; do
        case $1 in
            --gui) gui=1 ;;
            *) die "install: unknown option $1 (supported: --gui)" ;;
        esac
        shift
    done

    . /etc/os-release
    [ "${ID:-}" = "ubuntu" ] || die "Ubuntu hosts only (detected ${ID:-unknown})"

    # 用 qemu-system-x86 而不是 qemu-kvm：新版 Ubuntu(26.04+) 上
    # "qemu-kvm" 变成了虚拟包，必须显式选实现；
    # qemu-system-x86 在所有版本上都是具体存在的包
    local pkgs="qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst qemu-utils"
    if [ "$gui" -eq 1 ]; then
        pkgs="$pkgs virt-manager"
    fi
    echo "Installing: $pkgs"
    apt-get install -y $pkgs

    systemctl enable --now libvirtd
    virsh net-autostart default >/dev/null 2>&1 || true
    virsh net-start default >/dev/null 2>&1 || true

    # 把运行 sudo 的普通用户加进 libvirt/kvm 组（重新登录生效）
    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER:-}" != "root" ]; then
        usermod -aG libvirt "${SUDO_USER}" 2>/dev/null || true
        usermod -aG kvm "${SUDO_USER}" 2>/dev/null || true
        echo "Added ${SUDO_USER} to libvirt/kvm groups - re-login to take effect"
    fi

    echo ""
    echo "Done. Next steps:"
    echo "  sudo bash $0 bridge -i <nic>      # VMs join the LAN (recommended)"
    echo "  sudo bash $0 create -n vm1 --cloud"
}

# ---------- bridge：桥接 ----------
# 把宿主机 IP 从 <网卡> 移到网桥 <br> 上，VM 通过网桥进入内网
do_bridge() {
    need_root "$@"
    local iface="" br="br0"
    while [ $# -gt 0 ]; do
        case $1 in
            -i) iface=$2; shift 2 ;;
            -b) br=$2; shift 2 ;;
            *) die "bridge: unknown option $1 (usage: bridge -i <nic> [-b br0])" ;;
        esac
    done
    [ -n "$iface" ] || die "bridge: missing -i <nic> (see: ip -br link)"
    ip link show "$iface" >/dev/null 2>&1 || die "interface $iface does not exist"
    if ip link show "$br" >/dev/null 2>&1; then
        die "bridge $br already exists (nothing to do? check: ip -br link show $br)"
    fi

    mkdir -p "$BACKUP_DIR"

    # 路径选择: 只要 netplan 里有定义这块网卡的 yaml 就优先走 netplan
    # （Ubuntu 服务器标配）；只有 NM 在管且 netplan 没提这块网卡时才走 nmcli
    local use_netplan=0 f
    if command -v netplan >/dev/null 2>&1; then
        for f in /etc/netplan/*.yaml; do
            if [ -e "$f" ] && grep -qE "^[[:space:]]*$iface:" "$f" 2>/dev/null; then
                use_netplan=1
                break
            fi
        done
    fi
    if [ "$use_netplan" -eq 1 ]; then
        _bridge_netplan "$iface" "$br"
    elif command -v nmcli >/dev/null 2>&1 && systemctl is-active --quiet NetworkManager 2>/dev/null; then
        _bridge_nmcli "$iface" "$br"
    else
        die "No supported network backend found (NetworkManager or netplan)"
    fi

    echo ""
    echo "Bridge ready. Create LAN VMs with: sudo bash $0 create -n vm1 --cloud"
}

_bridge_nmcli() {
    local iface=$1 br=$2 old addr gw dns
    # 各管线兜底 || true: nmcli 异常退出时不能静默中止，必须给出明确 die 提示
    old=$(nmcli -t -f NAME,DEVICE con show --active 2>/dev/null \
        | awk -F: -v d="$iface" '$2==d{print $1; exit}' || true)
    [ -n "$old" ] || die "no active NetworkManager connection on $iface (check: nmcli con show)"
    addr=$(nmcli -g ipv4.addresses con show "$old" 2>/dev/null | head -n1 || true)
    gw=$(nmcli -g ipv4.gateway con show "$old" 2>/dev/null | head -n1 || true)
    dns=$(nmcli -g ipv4.dns con show "$old" 2>/dev/null | head -n1 || true)
    [ -n "$addr" ] || die "could not read IP address of $iface via nmcli"

    echo "WARNING: moving $iface ($addr) onto bridge $br - brief network drop possible."
    echo "         Make sure you have console access if you are connected via SSH."
    local reply
    [[ -t 0 ]] || die "Non-interactive; pass -y? (not supported for bridge, use a console)"
    read -r -p "Proceed? [y/N]: " reply
    case $reply in y|Y) ;; *) die "Cancelled" ;; esac

    # 新建网桥连接并把原网卡 IP/网关/DNS 平移上去，原网卡降级为网桥端口
    nmcli con add type bridge con-name "$br" ifname "$br" \
        ipv4.method manual ipv4.addresses "$addr" ipv4.gateway "$gw" \
        ipv4.dns "$dns" connection.autoconnect yes
    nmcli con add type bridge-slave con-name "$br-port-$iface" ifname "$iface" master "$br"
    nmcli con down "$old" || true
    nmcli con mod "$old" connection.autoconnect no
    nmcli con up "$br"
    echo "[ok] bridge $br owns $addr (gw $gw); $iface is now a bridge port"
    echo "     backup: $BACKUP_DIR"
    cp -a /etc/NetworkManager/system-connections "$BACKUP_DIR/" 2>/dev/null || true
}

_bridge_netplan() {
    local iface=$1 br=$2 src="" f addr gw dns_list reply
    # 确认该网卡在 netplan 里有定义（只要求存在，不再挑剔缩进/格式）
    for f in /etc/netplan/*.yaml; do
        if [ -e "$f" ] && grep -qE "^[[:space:]]*$iface:" "$f" 2>/dev/null; then
            src=$f
            break
        fi
    done
    [ -n "$src" ] || die "no netplan file defines $iface (see: ls /etc/netplan/)"

    # IP/网关从系统实时状态读取（兼容 DHCP 和任意 yaml 写法），
    # 不解析 yaml 内容——之前的做法在 DHCP 配置下 grep 扑空会静默中止
    addr=$(ip -4 addr show "$iface" 2>/dev/null | awk '/inet /{print $2; exit}' || true)
    [ -n "$addr" ] || die "no IPv4 address on $iface (link down? check: ip -br addr)"
    gw=$(ip route show default 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if($i=="via") print $(i+1); exit}' || true)
    [ -n "$gw" ] || die "no default gateway found (check: ip route show default)"

    # DNS：优先 resolvectl 实时读取；读不到再退回解析 yaml
    if command -v resolvectl >/dev/null 2>&1; then
        dns_list=$(resolvectl dns "$iface" 2>/dev/null | head -n1 \
            | cut -d: -f2- | tr -s ' ' | sed 's/^ //; s/ /, /g' || true)
    fi
    if [ -z "${dns_list//[[:space:]]/}" ]; then
        dns_list=$(awk '/nameservers:/{f=1;next} f && /addresses:/{sub(/^.*addresses:[[:space:]]*\[? ?/,""); sub(/\]?[[:space:]]*$/,""); print; exit}' "$src" || true)
    fi
    if [ -z "${dns_list//[[:space:]]/}" ]; then
        dns_list="223.5.5.5, 114.114.114.114"
    fi
    echo "Current $iface state: addr=$addr gw=$gw dns=[$dns_list]"

    echo "WARNING: moving $iface ($addr) onto bridge $br - network will blip."
    echo "         netplan try will be used: auto-reverts in 60s unless confirmed."
    if [[ -t 0 ]]; then
        read -r -p "Proceed? [y/N]: " reply
        case $reply in y|Y) ;; *) die "Cancelled" ;; esac
    fi

    # 旧 netplan 文件全部移入备份，网桥配置文件成为唯一来源
    for f in /etc/netplan/*.yaml; do
        if [ -e "$f" ]; then mv "$f" "$BACKUP_DIR/"; fi
    done
    cat > /etc/netplan/99-kvm-bridge.yaml <<EOF
network:
  version: 2
  ethernets:
    $iface:
      dhcp4: false
      dhcp6: false
  bridges:
    $br:
      interfaces: [ $iface ]
      dhcp4: false
      dhcp6: false
      critical: true
      addresses:
        - $addr
      routes:
        - to: default
          via: $gw
      nameservers:
        addresses: [ $dns_list ]
EOF
    chmod 600 /etc/netplan/99-kvm-bridge.yaml
    echo "Backed up old netplan files -> $BACKUP_DIR"

    netplan generate   # 只做语法校验
    if [[ -t 0 ]]; then
        netplan try --timeout 60
    else
        netplan apply
    fi

    # 校验真实状态再报成功：try 超时回滚时 br0 不会存在，
    # 此时配置文件也被回滚，必须重跑而不是假装成功
    # （不能引用未定义变量：本脚本 set -u，未定义变量会触发 ERR trap 误报失败）
    if ! ip link show "$br" >/dev/null 2>&1; then
        die "netplan try reverted (no confirmation in time): bridge $br is NOT active."
    fi
    echo "[ok] bridge $br owns $addr (gw $gw); $iface is now a bridge port"
}

# ---------- unbridge：撤销桥接 ----------
do_unbridge() {
    need_root "$@"
    local br="br0"
    while [ $# -gt 0 ]; do
        case $1 in
            -b) br=$2; shift 2 ;;
            *) die "unbridge: unknown option $1 (usage: unbridge [-b br0])" ;;
        esac
    done
    mkdir -p "$BACKUP_DIR"

    local vms
    vms=$(virsh list --all --name 2>/dev/null | grep -c . || true)
    if [ "$vms" -gt 0 ]; then
        echo "WARNING: $vms VM(s) exist; they will lose network until their NIC is reconfigured"
    fi

    # NetworkManager 路径
    if command -v nmcli >/dev/null 2>&1 && nmcli con show "$br" >/dev/null 2>&1; then
        local iface="" port_con="" old_con="" u iname
        port_con=$(nmcli -t -f NAME,TYPE con show 2>/dev/null | awk -F: '$2=="bridge-slave"{print $1; exit}')
        if [ -n "$port_con" ]; then
            iface=$(nmcli -g connection.interface-name con show "$port_con" 2>/dev/null || true)
        fi
        [ -n "$iface" ] || die "cannot find the NIC enslaved to $br"
        # 找回 do_bridge 时被禁用的原以太网连接（按 interface-name 匹配）
        while read -r u; do
            [ -z "$u" ] && continue
            iname=$(nmcli -g connection.interface-name con show "$u" 2>/dev/null || true)
            if [ "$iname" = "$iface" ]; then old_con=$u; break; fi
        done < <(nmcli -t -f UUID,TYPE con show 2>/dev/null | awk -F: '$2=="802-3-ethernet"{print $1}')
        [ -n "$old_con" ] || die "no ethernet connection for $iface found - configure it manually"

        echo "Moving IP back from $br onto $iface - brief network drop possible."
        nmcli con del "$br"
        nmcli con del "$port_con"
        nmcli con mod "$old_con" connection.autoconnect yes
        nmcli con up "$old_con" ifname "$iface" || true
        echo "[ok] bridge removed, $iface back online"

    # netplan 路径：从 99-kvm-bridge.yaml 反解析出 IP，还原成静态配置
    elif [ -f /etc/netplan/99-kvm-bridge.yaml ]; then
        local src=/etc/netplan/99-kvm-bridge.yaml iface addr gw dns_list
        iface=$(awk '/interfaces:/{gsub(/[][]/,""); sub(/^.*interfaces:[[:space:]]*/,""); print $1; exit}' "$src")
        addr=$(grep -E '^[[:space:]]*-[[:space:]]*[0-9]+\.[0-9]' "$src" | head -n1 | awk '{print $2}')
        gw=$(awk '/^[[:space:]]*via:/{print $2; exit}' "$src")
        dns_list=$(awk '/nameservers:/{f=1;next} f && /addresses:/{sub(/^.*addresses:[[:space:]]*\[? ?/,""); sub(/\]?[[:space:]]*$/,""); print; exit}' "$src")
        [ -n "$iface" ] && [ -n "$addr" ] || die "cannot parse $src; restore manually from $BACKUP_DIR"

        echo "Moving IP $addr back from $br onto $iface (netplan try will guard it)."
        mv "$src" "$BACKUP_DIR/"
        cat > /etc/netplan/99-static-ip.yaml <<EOF
network:
  version: 2
  ethernets:
    $iface:
      dhcp4: false
      dhcp6: false
      critical: true
      addresses:
        - $addr
      routes:
        - to: default
          via: $gw
      nameservers:
        addresses: [ $dns_list ]
EOF
        chmod 600 /etc/netplan/99-static-ip.yaml
        netplan generate
        if [[ -t 0 ]]; then
            netplan try --timeout 60
        else
            netplan apply
        fi
        echo "[ok] bridge removed, $iface owns $addr again"
    else
        die "no bridge found (nmcli connection '$br' or /etc/netplan/99-kvm-bridge.yaml)"
    fi
}

# ---------- natrange：重写 default NAT 网段 ----------
# virsh net-edit 是交互式编辑器，脚本/GUI 用不了；这里 dumpxml + sed 改写
# IPv4 <ip> 行和 dhcp <range> 行后 define 回去。NAT 网段绝不允许和宿主机
# 所在内网重叠（路由表出现两条同网段路由 + 网关地址撞车，故障极难排查），
# 重叠直接拒绝——想让 VM 进内网应该走 bridge，而不是把 NAT 改成内网段。
do_natrange() {
    need_root "$@"
    need_cmd virsh
    local cidr="" dstart="" dend="" assume=0
    while [ $# -gt 0 ]; do
        case $1 in
            -y) assume=1 ;;
            --dhcp-start) dstart=$2; shift 2 ;;
            --dhcp-end) dend=$2; shift 2 ;;
            *) if [ -z "$cidr" ]; then cidr=$1; else die "natrange: unexpected extra arg $1"; fi ;;
        esac
        shift
    done
    [ -n "$cidr" ] || die "natrange: missing CIDR (example: natrange 192.168.100.0/24)"
    virsh net-info default >/dev/null 2>&1 \
        || die "NAT network 'default' not defined (KVM installed? run: kvm-setup.sh install)"

    # ---- CIDR -> 网段/网关/DHCP 范围（网关=网段+1，DHCP=网段+2 ~ 广播-1）----
    # 输入的主机位被掩掉：192.168.100.55/24 等价于 192.168.100.0/24
    local ip_part="${cidr%%/*}" prefix="${cidr#*/}" o
    [[ "$cidr" == */* ]] || die "natrange: '$cidr' is not CIDR (expect a.b.c.d/24)"
    [[ "$ip_part" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "natrange: bad IP '$ip_part'"
    for o in ${ip_part//./ }; do
        [ "$o" -ge 0 ] 2>/dev/null && [ "$o" -le 255 ] 2>/dev/null \
            || die "natrange: bad octet '$o' in '$ip_part'"
    done
    [[ "$prefix" =~ ^[0-9]+$ ]] && [ "$prefix" -ge 8 ] && [ "$prefix" -le 30 ] \
        || die "natrange: bad prefix '$prefix' (expect 8-30, e.g. /24)"

    local addr net mask bcast gw
    addr=$(ip2int "$ip_part")
    mask=$(( 0xFFFFFFFF << (32 - prefix) & 0xFFFFFFFF ))
    net=$(( addr & mask ))
    bcast=$(( net + (1 << (32 - prefix)) - 1 ))
    gw=$(int2ip $(( net + 1 )))
    dstart=${dstart:-$(int2ip $(( net + 2 )))}
    dend=${dend:-$(int2ip $(( bcast - 1 )))}
    local dv
    for dv in "$dstart" "$dend"; do
        [[ "$dv" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "natrange: bad DHCP IP '$dv'"
        [ "$(ip2int "$dv")" -ge $(( net + 2 )) ] && [ "$(ip2int "$dv")" -le $(( bcast - 1 )) ] \
            || die "natrange: $dv outside the new network ($(int2ip $((net+2)))..$(int2ip $((bcast-1))))"
    done
    [ "$(ip2int "$dstart")" -le "$(ip2int "$dend")" ] || die "natrange: dhcp-start > dhcp-end"

    # ---- 与宿主机内网重叠检查（当前 NAT 网桥 virbr* 本身会被替换掉，排除）----
    local dst rip rpre rnet rbcast
    while read -r dst; do
        [ -n "$dst" ] || continue
        rip="${dst%%/*}"; rpre="${dst#*/}"
        [[ "$rip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || continue
        rnet=$(( $(ip2int "$rip") & (0xFFFFFFFF << (32 - rpre) & 0xFFFFFFFF) ))
        rbcast=$(( rnet + (1 << (32 - rpre)) - 1 ))
        if [ "$net" -le "$rbcast" ] && [ "$rnet" -le "$bcast" ]; then
            die "natrange: $cidr overlaps host subnet $dst - NAT must NOT share the LAN range.
     (routing conflict + gateway collision; VMs that belong in the LAN need bridge: kvm-setup.sh bridge -i <nic>)"
        fi
    done < <(ip -4 route show | grep -vE 'virbr' | awk '{print $1}')

    local running
    running=$(virsh list --state-running --name 2>/dev/null | grep -c . || true)
    if [ "$running" -gt 0 ]; then
        echo "WARNING: $running running VM(s); NAT VMs lose network until restarted."
    fi

    if [ "$assume" -ne 1 ]; then
        if [[ -t 0 ]]; then
            local reply
            echo "Rewrite NAT network 'default': gw=$gw dhcp=$dstart..$dend (network restart)."
            read -r -p "Proceed? [y/N]: " reply
            case $reply in y|Y) ;; *) die "Cancelled" ;; esac
        else
            die "Non-interactive: pass -y to confirm"
        fi
    fi

    # ---- 改写 XML：只动 IPv4 <ip> 行和 <range> 行，其余（uuid/bridge/autostart）原样保留 ----
    mkdir -p "$BACKUP_DIR"
    virsh net-dumpxml default > "$BACKUP_DIR/default-net-before.xml"
    echo "Backed up current definition -> $BACKUP_DIR/default-net-before.xml"
    local tmp
    tmp=$(mktemp)
    # family='ipv6' 的 <ip> 行地址不含点分四段，天然不被匹配，双栈网络只改 IPv4 侧
    virsh net-dumpxml default \
        | sed -E "s#<ip address='([0-9]{1,3}\.){3}[0-9]{1,3}'[^>]*>#<ip address='$gw' netmask='$(int2ip "$mask")'>#" \
        | sed -E "s#<range start='[^']+' end='[^']+' ?/>#<range start='$dstart' end='$dend'/>#" > "$tmp"
    grep -q "address='$gw'" "$tmp" \
        || die "no <ip> line rewritten (unexpected xml layout) - edit manually: virsh net-edit default"
    grep -q "start='$dstart'" "$tmp" \
        || die "no dhcp <range> line rewritten (no dhcp section?) - edit manually: virsh net-edit default"

    # ---- 应用：destroy -> define -> start（define 更新同名持久定义，autostart 链接保留）----
    virsh net-destroy default >/dev/null 2>&1 || true
    if ! virsh net-define "$tmp"; then
        rm -f "$tmp"
        die "net-define failed (old xml kept at $BACKUP_DIR/default-net-before.xml)"
    fi
    rm -f "$tmp"
    virsh net-start default >/dev/null || die "net-start failed - check: virsh net-dumpxml default"
    virsh net-autostart default >/dev/null 2>&1 || true
    echo "[ok] NAT network rewritten: gw=$gw dhcp=$dstart..$dend"
    echo "     running NAT VMs need a reboot (or re-DHCP) to pick up new addresses"
    echo "     verify: virsh net-dumpxml default"
}

# ---------- uninstall：卸载 KVM 本体 ----------
do_uninstall() {
    need_root "$@"
    local assume=0 purge_disks=0
    while [ $# -gt 0 ]; do
        case $1 in
            -y) assume=1 ;;
            --purge-disks) purge_disks=1 ;;
            *) die "uninstall: unknown option $1 (usage: uninstall [-y] [--purge-disks])" ;;
        esac
        shift
    done

    echo "About to REMOVE the KVM stack: qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst qemu-utils"
    local vms
    vms=$(virsh list --all --name 2>/dev/null | grep -c . || true)
    if [ "$vms" -gt 0 ]; then
        echo "WARNING: $vms VM(s) still defined; their configs are removed with libvirt."
        virsh list --all
    fi
    echo "VM disk images in $VM_DIR are KEPT unless --purge-disks is given."
    if [ "$assume" -ne 1 ]; then
        if [[ -t 0 ]]; then
            local reply
            read -r -p "Type 'yes' to confirm: " reply
            [ "$reply" = "yes" ] || die "Cancelled"
        else
            die "Non-interactive: pass -y to confirm"
        fi
    fi

    systemctl stop libvirtd 2>/dev/null || true
    apt-get purge -y qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst qemu-utils
    apt-get autoremove -y

    if [ "$purge_disks" -eq 1 ]; then
        echo "Deleting ALL VM disk images under $VM_DIR ..."
        rm -f "$VM_DIR"/*.qcow2 "$VM_DIR"/*.img 2>/dev/null || true
        echo "[ok] disk images deleted"
    fi
    echo "[ok] KVM stack removed (reboot recommended to unload kvm modules)"
}

# ---------- create：创建虚拟机 ----------
# kvm-setup.sh create -n vm1 [--cloud [URL] | --iso FILE] [-m MB] [-c CPU] [-s GB]
#                       [--bridge br0 | --nat] [-u 用户] [-p 密码] [-o os-variant]
do_create() {
    need_root "$@"
    need_cmd virt-install
    local name="" mem=2048 vcpu=2 disk=20 iso="" cloud="" cloud_url="" cloud_user=0
    local cloud_official="" cloud_from_cache=0
    local netmode="" br="br0" vmuser="${SUDO_USER:-ubuntu}" vmpass="" osvar="$DEFAULT_OS_VARIANT" autostart=0

    while [ $# -gt 0 ]; do
        case $1 in
            -n) name=$2; shift 2 ;;
            -m) mem=$2; shift 2 ;;
            -c) vcpu=$2; shift 2 ;;
            -s) disk=$2; shift 2 ;;
            -u) vmuser=$2; shift 2 ;;
            -p) vmpass=$2; shift 2 ;;
            -o) osvar=$2; shift 2 ;;
            --iso) iso=$2; shift 2 ;;
            # --cloud 后跟可选的镜像 URL; 若下一个 token 是任何 - 开头的选项
            # （包括 -o 这类短选项），则视为没有 URL，不能误吞
            --cloud) cloud=1; if [ "${2:-}" != "" ] && [[ "${2:-}" != -* ]]; then cloud_url=$2; cloud_user=1; shift 2; else shift 1; fi ;;
            --bridge) netmode=bridge; br=${2:-br0}; if [ "${2:-}" != "" ] && [[ "${2:-}" != --* ]] && [[ "${2:-}" != -* ]]; then shift 2; else shift 1; fi ;;
            --nat) netmode=nat; shift ;;
            --autostart) autostart=1; shift ;;
            *) die "create: unknown option $1 (see help)" ;;
        esac
    done
    [ -n "$name" ] || die "create: missing -n <name>"
    if [ "$netmode" = "" ]; then
        # 未指定网络时: 有 br0 就桥接，没有就 NAT
        if ip link show "$br" >/dev/null 2>&1; then netmode=bridge; else netmode=nat; fi
    fi
    if [ -n "$iso" ] && [ "$cloud" = "1" ]; then
        die "create: --iso and --cloud are mutually exclusive"
    fi
    if [ -z "$iso" ] && [ "$cloud" != "1" ]; then
        die "create: need --cloud (recommended) or --iso <file>"
    fi

    mkdir -p "$VM_DIR"
    local diskimg="$VM_DIR/$name.qcow2"
    [ -e "$diskimg" ] && die "disk already exists: $diskimg (destroy the old VM first or pick another name)"

    local netopt
    if [ "$netmode" = "bridge" ]; then
        ip link show "$br" >/dev/null 2>&1 || die "bridge $br does not exist (run: kvm-setup.sh bridge -i <nic>)"
        netopt="--network bridge=$br"
    else
        virsh net-info default >/dev/null 2>&1 || virsh net-start default >/dev/null 2>&1 || true
        netopt="--network network=default"
        echo "[info] NAT mode: VM uses 192.168.122.x, reachable from the host but not the LAN"
    fi

    # 默认镜像: 先查本地缓存，再按 os-variant 联网解析；用户手填 URL 不做回退。
    # 镜像站目录临时不可达不该否定上次已经下好的镜像，尤其 Fedora 每次要动态解析文件名。
    if [ "$cloud" = "1" ]; then
        if [ "$cloud_user" -eq 0 ]; then
            local pair cached
            cached=$(cached_cloud_image_for "$osvar")
            if [ -n "$cached" ] && [ -s "$cached" ]; then
                cloud_url=$cached
                cloud_from_cache=1
            else
                pair=$(cloud_img_pair "$osvar")
                [ -n "$pair" ] || die "no default cloud image for os-variant '$osvar' -- pass --cloud <URL> (or --iso), see WARNING above"
                read -r cloud_url cloud_official <<< "$pair"
                if ! wget_for_url "$cloud_url" -q --spider --tries=1 --timeout=8; then
                    if [ -n "$cloud_official" ]; then
                        echo "WARNING: china mirror check failed, falling back to official (proxy needed)"
                        cloud_url="$cloud_official"
                    else
                        echo "WARNING: cloud-image check failed for $cloud_url"
                    fi
                fi
            fi
        fi
        if [ "$cloud_from_cache" = 1 ]; then
            echo "[info] cloud image (local cache): $cloud_url"
        else
            case "$cloud_url" in
                https://mirrors.*) echo "[info] cloud image (CN mirror, direct): $cloud_url" ;;
                *)                 echo "[info] cloud image (OFFICIAL, proxy may be needed): $cloud_url" ;;
            esac
        fi
    fi

    if [ -n "$iso" ]; then
        [ -f "$iso" ] || die "ISO not found: $iso"
        echo "Creating $name (mem=${mem}MB cpu=$vcpu disk=${disk}G $netmode) from ISO"
        virt-install --name "$name" --memory "$mem" --vcpus "$vcpu" \
            --disk path="$diskimg",size="$disk",format=qcow2 \
            --cdrom "$iso" \
            $netopt \
            --os-variant "$osvar" \
            --noautoconsole
        echo "[ok] VM created. Finish the interactive OS install with:"
        echo "     sudo bash $0 console $name     (exit console with Ctrl+])"
    else
        # 云镜像路径: 下载(带本地缓存) -> 复制为磁盘 -> qemu-img 扩容 -> cloud-init 注入账号
        if [ "$vmpass" = "" ]; then
            # 末尾 || true: tr 从 /dev/urandom 无限读，head 取够 16 位后关闭管道，
            # tr 收到 SIGPIPE(退出码 141) 属预期行为，但 pipefail 会把它当失败
            vmpass=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c16 || true)
        fi
        # 本地缓存: 同一镜像只下载一次，后续 create 直接复用;
        # 想强制刷新就删掉缓存文件再跑
        local cache="" ud
        if [ "$cloud_from_cache" = 1 ]; then
            cache=$cloud_url
        else
            cache="$VM_DIR/.cache-$(basename "$cloud_url")"
        fi
        if [ -s "$cache" ]; then
            echo "Using cached cloud image: $cache ($(du -h "$cache" | awk '{print $1}'))"
            echo "  (to force re-download: rm $cache)"
        else
            echo "Downloading cloud image (uses proxy env if configured):"
            echo "  $cloud_url"
            echo "  target: $cache  (~350 MB, may take minutes on a slow link)"
            # 全程静默下载，只在开始/结束各打一行日志，避免高频输出拖慢 GUI。
            # 先下到 .part 临时名，成功后才改名——防止半截文件被缓存误用。
            wget_quiet_progress "$cloud_url" "$cache.part"
            mv "$cache.part" "$cache"
        fi
        cp "$cache" "$diskimg"
        qemu-img resize "$diskimg" "${disk}G"

        ud=$(mktemp)
        cat > "$ud" <<EOF
#cloud-config
hostname: $name
ssh_pwauth: true
users:
  - name: $vmuser
    plain_text_passwd: "$vmpass"
    lock_passwd: false
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    groups: [adm, sudo]
EOF
        echo "Creating $name (mem=${mem}MB cpu=$vcpu disk=${disk}G $netmode, user=$vmuser)"
        virt-install --name "$name" --memory "$mem" --vcpus "$vcpu" \
            --disk path="$diskimg",format=qcow2 \
            --import --cloud-init user-data="$ud" \
            $netopt \
            --os-variant "$osvar" \
            --noautoconsole
        rm -f "$ud"

        echo ""
        echo "[ok] VM $name created and booting (cloud-init takes 1-2 min)"
        echo "     login user : $vmuser"
        echo "     login pass : $vmpass"
        echo "     find its IP: sudo virsh domifaddr $name   (then: ssh $vmuser@<ip>)"
        echo "     inside it, run the toolkit again: setup-ip.sh + setup-proxy.sh"
    fi

    if [ "$autostart" -eq 1 ]; then
        virsh autostart "$name"
    fi
}

# ---------- 日常管理 ----------
do_list() {
    need_root "$@"
    virsh list --all
}

do_start() {
    need_root "$@"
    local name="${1:-}"
    [ -n "$name" ] || die "usage: start <name>"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"
    virsh start "$name"
    echo "[ok] $name started (find its IP: virsh domifaddr $name)"
}

# stop：默认优雅关机（发 ACPI 并等待）；-f 强制断电（等于拔电源线）。
# 注意区分：这里的 destroy 子命令是"永久删除"，不是停机！
do_stop() {
    need_root "$@"
    local name="" force=0 state i
    while [ $# -gt 0 ]; do
        case $1 in
            -f|--force) force=1 ;;
            *) if [ -z "$name" ]; then name=$1; else die "usage: stop <name> [-f]"; fi ;;
        esac
        shift
    done
    [ -n "$name" ] || die "usage: stop <name> [-f]"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"

    if [ "$force" -eq 1 ]; then
        # virsh 的 "destroy" 在这里是强制断电的意思，不是删除！
        virsh destroy "$name"
        echo "[ok] $name force powered off"
        return 0
    fi

    echo "Sending ACPI shutdown to $name ..."
    virsh shutdown "$name"
    i=0
    while [ "$i" -lt 30 ]; do
        state=$(virsh domstate "$name" 2>/dev/null || echo "shut off")
        if [ "$state" = "shut off" ]; then
            echo "[ok] $name shut down cleanly"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "[warn] $name still running after 30s (guest may have ACPI disabled)"
    echo "       check:  virsh domstate $name"
    echo "       force:  sudo bash $0 stop $name -f   (= pulling the power cord)"
}

do_console() {
    need_root "$@"
    local name="${1:-}"
    [ -n "$name" ] || die "usage: console <name>   (leave with Ctrl+])"
    virsh console "$name"
}

do_autostart() {
    need_root "$@"
    local name="${1:-}" state="${2:-}"
    case "$state" in
        on)  virsh autostart "$name" ;;
        off) virsh autostart --disable "$name" ;;
        *)   die "usage: autostart <name> on|off" ;;
    esac
}

# destroy：永久删除 VM 定义 + 磁盘镜像（不可恢复，需手敲 VM 名确认）
do_destroy() {
    need_root "$@"
    local name="${1:-}" force=0
    shift || true
    while [ $# -gt 0 ]; do
        case $1 in
            -y) force=1 ;;
            *) die "usage: destroy <name> [-y]" ;;
        esac
        shift
    done
    [ -n "$name" ] || die "usage: destroy <name> [-y]"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"

    if [ "$force" -ne 1 ]; then
        local reply
        echo "This will destroy '$name' AND delete its disk image (irreversible)."
        if [[ -t 0 ]]; then
            read -r -p "Type the VM name to confirm: " reply
            [ "$reply" = "$name" ] || die "Cancelled"
        else
            die "Refusing to destroy in non-interactive mode without -y"
        fi
    fi
    virsh destroy "$name" 2>/dev/null || true
    virsh undefine "$name" --remove-all-storage
    echo "[ok] $name destroyed, disk removed"
}

# ---------- snapshot：内部快照（qcow2；运行中的 VM 也可以打，含内存状态） ----------
do_snapshot() {
    need_root "$@"
    need_cmd virsh
    local name="${1:-}" tag="${2:-}"
    [ -n "$name" ] || die "usage: snapshot <name> [tag]"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"
    [ -z "$tag" ] && tag="snap-$(date +%Y%m%d-%H%M%S)"
    virsh snapshot-create-as "$name" "$tag" "created by kvm-setup.sh v$VERSION"
    echo "[ok] snapshot '$tag' created for $name"
    echo "     list:    sudo bash $0 snapshot-list $name"
    echo "     restore: sudo bash $0 snapshot-restore $name $tag"
}

do_snapshot_list() {
    need_root "$@"
    local name="${1:-}"
    [ -n "$name" ] || die "usage: snapshot-list <name>"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"
    virsh snapshot-list "$name"
}

# 恢复快照：回滚到快照时刻，之后的变更全部丢失。
# GUI 走 -y（对话框已确认过）；交互终端默认再问一次
do_snapshot_restore() {
    need_root "$@"
    local name="${1:-}" tag="${2:-}" assume=0
    shift 2 >/dev/null 2>&1 || true
    while [ $# -gt 0 ]; do
        case $1 in
            -y) assume=1 ;;
            *) die "usage: snapshot-restore <name> <tag> [-y]" ;;
        esac
        shift
    done
    [ -n "$name" ] && [ -n "$tag" ] || die "usage: snapshot-restore <name> <tag> [-y]"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"
    virsh snapshot-list "$name" --name 2>/dev/null | grep -qx "$tag" \
        || die "snapshot '$tag' not found on $name (list: snapshot-list $name)"
    if [ "$assume" -ne 1 ]; then
        if [[ -t 0 ]]; then
            local reply
            echo "WARNING: reverting '$name' to '$tag' - changes made since are LOST."
            read -r -p "Proceed? [y/N]: " reply
            case $reply in y|Y) ;; *) die "Cancelled" ;; esac
        else
            die "Non-interactive: pass -y to confirm"
        fi
    fi
    virsh snapshot-revert "$name" "$tag"
    echo "[ok] $name reverted to '$tag'"
}

do_snapshot_delete() {
    need_root "$@"
    local name="${1:-}" tag="${2:-}"
    [ -n "$name" ] && [ -n "$tag" ] || die "usage: snapshot-delete <name> <tag>"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"
    virsh snapshot-delete "$name" "$tag"
    echo "[ok] snapshot '$tag' deleted from $name"
}

# ---------- clone：全量克隆（virt-clone；源 VM 必须关机） ----------
do_clone() {
    need_root "$@"
    need_cmd virt-clone
    local src="" new="" force=0
    while [ $# -gt 0 ]; do
        case $1 in
            -n) new=$2; shift 2 ;;
            -y) force=1 ;;
            *) if [ -z "$src" ]; then src=$1; else die "usage: clone <src> -n <new> [-y]"; fi ;;
        esac
        shift
    done
    [ -n "$src" ] && [ -n "$new" ] || die "usage: clone <src> -n <new> [-y]"
    [ "$src" != "$new" ] || die "clone: target name must differ from source"
    virsh dominfo "$src" >/dev/null 2>&1 || die "source VM not found: $src"
    virsh dominfo "$new" >/dev/null 2>&1 && die "target VM already exists: $new"
    [ -e "$VM_DIR/$new.qcow2" ] && die "disk already exists: $VM_DIR/$new.qcow2"

    # 克隆要求源关机：运行中复制磁盘会得到不一致的镜像，这里直接拒绝
    local src_state
    src_state=$(virsh domstate "$src" 2>/dev/null || echo unknown)
    if [ "$src_state" != "shut off" ]; then
        die "'$src' is $src_state - clone requires a shut off VM (stop it first: sudo bash $0 stop $src)"
    fi

    if [ "$force" -ne 1 ]; then
        if [[ -t 0 ]]; then
            local reply
            echo "Cloning '$src' -> '$new' (full disk copy, ~$(du -h "$VM_DIR/$src.qcow2" 2>/dev/null | awk '{print $1}' || echo '?'))."
            read -r -p "Proceed? [y/N]: " reply
            case $reply in y|Y) ;; *) die "Cancelled" ;; esac
        else
            die "Non-interactive: pass -y to confirm"
        fi
    fi
    virt-clone --original "$src" --name "$new" --auto-clone
    echo "[ok] clone '$new' created (shut off)"
    echo "     start: sudo bash $0 start $new"
    # 已知边界：machine-id 与源机相同，同 NAT 段可能拿到相同 IP
    cat <<'EOF'
NOTE: the clone shares /etc/machine-id with the source (virt-clone does not
change it). If both boot on the same NAT network, DHCP may hand out the same
IP. Fix once inside the clone:
  sudo truncate -s 0 /etc/machine-id && sudo reboot
EOF
}

# ---------- 主流程 ----------
main() {
    local action="${1:-help}"
    shift || true
    case "$action" in
        check)    do_check "$@" ;;
        oslist|variants) do_oslist ;;
        osdb-update) do_osdb_update "$@" ;;
        img-url)  do_img_url "$@" ;;
        install)  do_install "$@" ;;
        bridge)   do_bridge "$@" ;;
        natrange) do_natrange "$@" ;;
        create)   do_create "$@" ;;
        unbridge) do_unbridge "$@" ;;
        uninstall) do_uninstall "$@" ;;
        list)     do_list "$@" ;;
        console)  do_console "$@" ;;
        start)    do_start "$@" ;;
        stop)     do_stop "$@" ;;
        autostart) do_autostart "$@" ;;
        destroy)  do_destroy "$@" ;;
        snapshot) do_snapshot "$@" ;;
        snapshot-list) do_snapshot_list "$@" ;;
        snapshot-restore) do_snapshot_restore "$@" ;;
        snapshot-delete) do_snapshot_delete "$@" ;;
        clone)    do_clone "$@" ;;
        version|-V|--version) echo "kvm-setup.sh v$VERSION" ;;
        help|-h|--help)
            case "${1:-}" in
                create) usage_create ;;
                *)      usage ;;
            esac ;;
        *)        usage; die "unknown action: $action" ;;
    esac
}

main "$@"
