
# ---------- check：硬件就绪检查 ----------
do_check() {
    local ok=1 n virt family
    echo "== 1. CPU virtualization extensions"
    case "$(host_arch)" in
        x86_64)
            n=$(grep -Ec 'vmx|svm' /proc/cpuinfo || true)
            if [ "$n" -gt 0 ]; then
                echo "   [ok] VT-x/AMD-V present"
            else
                echo "   [FAIL] no vmx/svm flags - enable virtualization in BIOS or use another machine"
                ok=0
            fi ;;
        *)
            # ARM 等架构的 cpuinfo 没有 vmx/svm 这类标志位，虚拟化能力只能看内核是否暴露了 /dev/kvm
            if [ -e /dev/kvm ]; then
                echo "   [ok] /dev/kvm present ($(host_arch))"
            else
                echo "   [FAIL] /dev/kvm missing on $(host_arch): no KVM (virtualization disabled in firmware/kernel?)"
                ok=0
            fi ;;
    esac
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
    echo "   $(distro_label) · $(host_arch)"
    if family=$(detect_family); then
        echo "   [ok] package family: $family"
    else
        echo "   [warn] no apt-get/dnf/yum/zypper found - 'install' will not work here (install qemu-kvm + libvirt manually)"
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
    if command -v virsh >/dev/null 2>&1; then
        echo "   [ok] libvirt installed (service: $(libvirt_state))"
    else
        echo "   [info] libvirt not installed (run: kvm-setup.sh install)"
    fi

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
        # 手填 URL 也先选路线：国内源在纯代理内网要经代理才下得动
        probe_url_route "$url" || die "image URL unreachable (404 or network): $url"
    else
        pair=$(cloud_img_pair "$osvar")
        [ -n "$pair" ] || die "no default cloud image for os-variant '$osvar' (see WARNING above)"
        read -r url official <<< "$pair"
        if ! probe_url_route "$url"; then
            if [ -n "$official" ]; then
                echo "WARNING: china mirror check failed (direct and via proxy), falling back to official (proxy needed)"
                url=$official
                URL_FETCH_ROUTE="env"
            else
                echo "WARNING: cloud-image check failed for $url"
            fi
        fi
    fi

    case "$url" in
        http://mirrors.*|https://mirrors.*)
            case "${URL_FETCH_ROUTE:-}" in
                proxy) tag="CN mirror, via proxy" ;;
                *)     tag="CN mirror, direct" ;;
            esac ;;
        *) tag="OFFICIAL, proxy may be needed" ;;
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

    local family pkgs pm
    family=$(require_family install)
    pkgs=$(kvm_pkgs "$family" "$gui")
    pm=$(pkg_manager "$family")
    echo "Installing on $(distro_label) ($family): $pkgs"
    "$pm" install -y $pkgs

    enable_libvirt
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
# 把宿主机 IP 从 <网卡> 移到网桥 <br> 上，VM 通过网桥进入内网。
# --rollback [秒] / --no-rollback: 改网络的"确认或回滚"兜底（见文件前部 NET_GUARD 一段）；
# 交互终端默认开启
do_bridge() {
    need_root "$@"
    local iface="" br="br0"
    while [ $# -gt 0 ]; do
        # 跨片段变量：kvm-netguard.sh 读取 NET_GUARD
        # shellcheck disable=SC2034
        case $1 in
            -i) iface=$2; shift 2 ;;
            -b) br=$2; shift 2 ;;
            --rollback)
                NET_GUARD=1
                # 可带秒数: --rollback 300。后面跟的必须是纯数字才当秒数
                if [[ "${2:-}" =~ ^[0-9]+$ ]]; then NET_GUARD_SECS=$2; shift 2; else shift; fi ;;
            --no-rollback) NET_GUARD=0; shift ;;
            *) die "bridge: unknown option $1 (usage: bridge -i <nic> [-b br0] [--rollback [SECS]|--no-rollback])" ;;
        esac
    done
    net_guard_resolve_default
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
        die "no supported network backend for $iface: this script bridges via netplan (Ubuntu) or
NetworkManager (RHEL/Fedora/Rocky/Alma…), but neither manages $iface here.
If the host uses ifupdown (Debian server default) or wicked (openSUSE Leap 15), install and
enable NetworkManager first, or create the bridge by hand: ip link add br0 type bridge"
    fi

    echo ""
    echo "Bridge ready. Create LAN VMs with: sudo bash $0 create -n vm1 --cloud"
}

_bridge_nmcli() {
    local iface=$1 br=$2 old addr gw dns method
    # 各管线兜底 || true: nmcli 异常退出时不能静默中止，必须给出明确 die 提示
    old=$(nmcli -t -f NAME,DEVICE con show --active 2>/dev/null \
        | awk -F: -v d="$iface" '$2==d{print $1; exit}' || true)
    [ -n "$old" ] || die "no active NetworkManager connection on $iface (check: nmcli con show)"
    addr=$(nmcli -g ipv4.addresses con show "$old" 2>/dev/null | head -n1 || true)
    gw=$(nmcli -g ipv4.gateway con show "$old" 2>/dev/null | head -n1 || true)
    dns=$(nmcli -g ipv4.dns con show "$old" 2>/dev/null | head -n1 || true)
    method=$(nmcli -g ipv4.method con show "$old" 2>/dev/null | head -n1 || true)
    if [ -z "$addr" ]; then
        case "$method" in
            auto|dhcp)
                # Fedora/Rocky/Alma 装完默认就是 DHCP 连接，没有可平移的静态地址。
                # 让网桥沿用 DHCP（网桥默认沿用端口网卡的 MAC，通常拿回同一个 IP）；
                # 想要固定 IP 应先跑 setup-ip.sh 再来桥接
                echo "WARNING: $iface uses DHCP (ipv4.method=auto). The bridge will keep using DHCP;"
                echo "         the host IP may change after the switch. For a fixed IP run setup-ip.sh first."
                addr="dhcp" ;;
            *) die "could not read IP address of $iface via nmcli (ipv4.method='$method')" ;;
        esac
    fi

    echo "WARNING: moving $iface ($addr) onto bridge $br - brief network drop possible."
    if net_guard_on; then
        echo "         A rollback is armed: confirm within ${NET_GUARD_SECS}s or the old config is restored."
    else
        echo "         Make sure you have console access if you are connected via SSH."
    fi
    local reply
    [[ -t 0 ]] || die "Non-interactive; pass -y? (not supported for bridge, use a console)"
    read -r -p "Proceed? [y/N]: " reply
    case $reply in y|Y) ;; *) die "Cancelled" ;; esac

    # 备份在变更之前做（v1.17 以前是改完才拷，备份到的是新配置，想回滚时根本用不上）
    cp -a /etc/NetworkManager/system-connections "$BACKUP_DIR/" 2>/dev/null || true
    echo "     backup: $BACKUP_DIR"

    if net_guard_on; then
        # 还原 = 逆向上面的每一步。按连接操作而不碰配置文件: NM 的配置可能是 keyfile 也可能是 ifcfg
        local old_uuid target
        old_uuid=$(nmcli -g connection.uuid con show "$old" 2>/dev/null | head -n1 || true)
        [ -n "$old_uuid" ] || die "could not read the UUID of connection '$old' via nmcli - refusing to bridge without a rollback"
        target=$(ip -4 addr show "$iface" 2>/dev/null | awk '/inet /{print $2; exit}' || true)
        _bridge_nmcli_restore_body "$iface" "$br" "$old_uuid" | net_guard_arm "${target%%/*}" "$iface"
        net_guard_apply _bridge_nmcli_apply "$iface" "$br" "$old" "$addr" "$gw" "$dns"
        net_guard_finish "bridge $br"
    else
        _bridge_nmcli_apply "$iface" "$br" "$old" "$addr" "$gw" "$dns"
    fi

    if [ "$addr" = "dhcp" ]; then
        echo "[ok] bridge $br is up (DHCP); $iface is now a bridge port"
    else
        echo "[ok] bridge $br owns $addr (gw $gw); $iface is now a bridge port"
    fi
}

# nmcli 桥接的还原脚本: 逆向 _bridge_nmcli_apply 的每一步。
# $1=iface $2=br $3=原连接的 uuid
_bridge_nmcli_restore_body() {
    cat <<EOF
nmcli connection down "$2" 2>/dev/null
nmcli connection delete "$2" 2>/dev/null || echo "WARN: could not delete bridge connection $2"
nmcli connection delete "$2-port-$1" 2>/dev/null || echo "WARN: could not delete port connection $2-port-$1"
nmcli connection modify uuid "$3" connection.autoconnect yes || echo "WARN: could not restore autoconnect of the original connection"
nmcli connection up uuid "$3" ifname "$1" || echo "WARN: could not re-activate the original connection"
EOF
}

# nmcli 桥接的变更本体。参数全部显式传入: 它在独立于会话的子进程里跑（net_guard_apply），
# 拿不到调用方的局部变量
_bridge_nmcli_apply() { # $1=iface $2=br $3=原连接名 $4=addr|dhcp $5=gw $6=dns
    local iface=$1 br=$2 old=$3 addr=$4 gw=$5 dns=$6
    # 新建网桥连接并把原网卡 IP/网关/DNS 平移上去，原网卡降级为网桥端口
    if [ "$addr" = "dhcp" ]; then
        run_chg "nmcli add bridge $br" nmcli con add type bridge con-name "$br" ifname "$br" \
            ipv4.method auto ipv4.dns "$dns" connection.autoconnect yes
    else
        run_chg "nmcli add bridge $br" nmcli con add type bridge con-name "$br" ifname "$br" \
            ipv4.method manual ipv4.addresses "$addr" ipv4.gateway "$gw" \
            ipv4.dns "$dns" connection.autoconnect yes
    fi
    run_chg "nmcli add bridge-slave $br-port-$iface" nmcli con add type bridge-slave \
        con-name "$br-port-$iface" ifname "$iface" master "$br"
    run_chg "nmcli down $old" nmcli con down "$old" || true
    run_chg "nmcli autoconnect no $old" nmcli con mod "$old" connection.autoconnect no
    run_chg "nmcli up $br" nmcli con up "$br"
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
    if net_guard_on; then
        echo "         A rollback is armed: confirm within ${NET_GUARD_SECS}s or the old config is restored."
    else
        echo "         No rollback is armed (--no-rollback): make sure you have console access."
    fi
    if [[ -t 0 ]]; then
        read -r -p "Proceed? [y/N]: " reply
        case $reply in y|Y) ;; *) die "Cancelled" ;; esac
    fi

    if net_guard_on; then
        _bridge_netplan_restore_body | net_guard_arm "${addr%%/*}" "$iface"
        net_guard_apply _bridge_netplan_apply "$iface" "$br" "$addr" "$gw" "$dns_list"
        net_guard_finish "bridge $br"
    else
        _bridge_netplan_apply "$iface" "$br" "$addr" "$gw" "$dns_list"
    fi

    # 校验真实状态再报成功: apply 没把网桥拉起来时（配置被拒、网卡名不对）配置文件还在，
    # 必须报错重跑而不是假装成功
    # （不能引用未定义变量：本脚本 set -u，未定义变量会触发 ERR trap 误报失败）
    if ! ip link show "$br" >/dev/null 2>&1; then
        die "bridge $br is NOT active - the netplan config did not bring it up (check: netplan generate; ip -br link)"
    fi
    echo "[ok] bridge $br owns $addr (gw $gw); $iface is now a bridge port"
}

# netplan 桥接的还原脚本: 把 mv 进备份目录的原 netplan 文件放回去再 apply
_bridge_netplan_restore_body() {
    cat <<EOF
rm -f /etc/netplan/*.yaml
cp -a "$BACKUP_DIR"/*.yaml /etc/netplan/ 2>/dev/null || echo "WARN: no netplan backup in $BACKUP_DIR"
netplan apply || echo "WARN: netplan apply failed during rollback"
EOF
}

# netplan 桥接的变更本体。参数全部显式传入: 它在独立于会话的子进程里跑（net_guard_apply），
# 拿不到调用方的局部变量
_bridge_netplan_apply() { # $1=iface $2=br $3=addr $4=gw $5=dns
    local iface=$1 br=$2 addr=$3 gw=$4 dns_list=$5 f
    # 旧 netplan 文件全部移入备份，网桥配置文件成为唯一来源
    for f in /etc/netplan/*.yaml; do
        if [ -e "$f" ]; then
            mv "$f" "$BACKUP_DIR/"
            chg_note move "$f" "backup: $BACKUP_DIR/"
        fi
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
    chg_note write /etc/netplan/99-kvm-bridge.yaml "backup: $BACKUP_DIR"
    echo "Backed up old netplan files -> $BACKUP_DIR"

    run_chg "netplan generate" netplan generate   # 只做语法校验
    # 不再用 netplan try（见文件前部 NET_GUARD 一段的说明）: 回滚统一由兜底负责
    run_chg "netplan apply" netplan apply
}

# ---------- unbridge：撤销桥接 ----------
# --rollback [秒] / --no-rollback: 改网络的"确认或回滚"兜底；交互终端默认开启
do_unbridge() {
    need_root "$@"
    local br="br0"
    while [ $# -gt 0 ]; do
        # 跨片段变量：kvm-netguard.sh 读取 NET_GUARD
        # shellcheck disable=SC2034
        case $1 in
            -b) br=$2; shift 2 ;;
            --rollback)
                NET_GUARD=1
                # 可带秒数: --rollback 300。后面跟的必须是纯数字才当秒数
                if [[ "${2:-}" =~ ^[0-9]+$ ]]; then NET_GUARD_SECS=$2; shift 2; else shift; fi ;;
            --no-rollback) NET_GUARD=0; shift ;;
            *) die "unbridge: unknown option $1 (usage: unbridge [-b br0] [--rollback [SECS]|--no-rollback])" ;;
        esac
    done
    net_guard_resolve_default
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
        if net_guard_on; then
            echo "         A rollback is armed: confirm within ${NET_GUARD_SECS}s or the old config is restored."
            # 还原: 把马上要删掉的网桥与端口连接按原样建回来、原连接退回网桥端口。
            # 所以先把网桥的 IPv4 设置读出来（静态与 DHCP 两种建法都要能还原）
            local br_uuid old_uuid br_method br_addr br_gw br_dns target ipv4opt
            br_uuid=$(nmcli -g connection.uuid con show "$br" 2>/dev/null | head -n1 || true)
            old_uuid=$(nmcli -g connection.uuid con show "$old_con" 2>/dev/null | head -n1 || true)
            [ -n "$br_uuid" ] && [ -n "$old_uuid" ] \
                || die "could not read the connection UUIDs via nmcli - refusing to unbridge without a rollback"
            br_method=$(nmcli -g ipv4.method    con show "$br" 2>/dev/null | head -n1 || true)
            br_addr=$(nmcli -g ipv4.addresses   con show "$br" 2>/dev/null | head -n1 || true)
            br_gw=$(nmcli -g ipv4.gateway       con show "$br" 2>/dev/null | head -n1 || true)
            br_dns=$(nmcli -g ipv4.dns          con show "$br" 2>/dev/null | head -n1 || true)
            if [ "$br_method" = auto ]; then
                ipv4opt="ipv4.method auto ipv4.dns \"$br_dns\""
            else
                ipv4opt="ipv4.method manual ipv4.addresses \"$br_addr\" ipv4.gateway \"$br_gw\" ipv4.dns \"$br_dns\""
            fi
            target=$(ip -4 addr show "$br" 2>/dev/null | awk '/inet /{print $2; exit}' || true)
            _unbridge_nmcli_restore_body "$br" "$port_con" "$iface" "$old_uuid" "$ipv4opt" \
                | net_guard_arm "${target%%/*}" "$iface"
            net_guard_apply _unbridge_nmcli_apply "$br" "$port_con" "$old_con" "$iface"
            net_guard_finish "unbridge $br"
        else
            _unbridge_nmcli_apply "$br" "$port_con" "$old_con" "$iface"
        fi
        echo "[ok] bridge removed, $iface back online"

    # netplan 路径：从 99-kvm-bridge.yaml 反解析出 IP，还原成静态配置
    elif [ -f /etc/netplan/99-kvm-bridge.yaml ]; then
        local src=/etc/netplan/99-kvm-bridge.yaml iface addr gw dns_list
        iface=$(awk '/interfaces:/{gsub(/[][]/,""); sub(/^.*interfaces:[[:space:]]*/,""); print $1; exit}' "$src")
        addr=$(grep -E '^[[:space:]]*-[[:space:]]*[0-9]+\.[0-9]' "$src" | head -n1 | awk '{print $2}')
        gw=$(awk '/^[[:space:]]*via:/{print $2; exit}' "$src")
        dns_list=$(awk '/nameservers:/{f=1;next} f && /addresses:/{sub(/^.*addresses:[[:space:]]*\[? ?/,""); sub(/\]?[[:space:]]*$/,""); print; exit}' "$src")
        [ -n "$iface" ] && [ -n "$addr" ] || die "cannot parse $src; restore manually from $BACKUP_DIR"

        echo "Moving IP $addr back from $br onto $iface."
        if net_guard_on; then
            echo "         A rollback is armed: confirm within ${NET_GUARD_SECS}s or the old config is restored."
            _unbridge_netplan_restore_body | net_guard_arm "${addr%%/*}" "$iface"
            net_guard_apply _unbridge_netplan_apply "$src" "$iface" "$addr" "$gw" "$dns_list"
            net_guard_finish "unbridge $br"
        else
            _unbridge_netplan_apply "$src" "$iface" "$addr" "$gw" "$dns_list"
        fi
        echo "[ok] bridge removed, $iface owns $addr again"
    else
        die "no bridge found (nmcli connection '$br' or /etc/netplan/99-kvm-bridge.yaml)"
    fi
}

# nmcli 撤销桥接的变更本体（参数显式传入，见 _bridge_nmcli_apply 的说明）
_unbridge_nmcli_apply() { # $1=br $2=port_con $3=old_con $4=iface
    local br=$1 port_con=$2 old_con=$3 iface=$4
    run_chg "nmcli del bridge $br" nmcli con del "$br"
    run_chg "nmcli del port $port_con" nmcli con del "$port_con"
    run_chg "nmcli autoconnect yes $old_con" nmcli con mod "$old_con" connection.autoconnect yes
    run_chg "nmcli up $old_con" nmcli con up "$old_con" ifname "$iface" || true
}

# nmcli 撤销桥接的还原脚本: 把被删掉的网桥与端口连接按原样建回来、原连接退回网桥端口。
# $1=br $2=port_con $3=iface $4=原连接 uuid $5=网桥的 ipv4 选项（调用方按静态/DHCP 拼好）
_unbridge_nmcli_restore_body() {
    cat <<EOF
nmcli connection add type bridge con-name "$1" ifname "$1" \\
    $5 connection.autoconnect yes || echo "WARN: could not re-create bridge connection $1"
nmcli connection add type bridge-slave con-name "$2" ifname "$3" master "$1" \\
    || echo "WARN: could not re-create port connection $2"
nmcli connection modify uuid "$4" connection.autoconnect no
nmcli connection up "$1" || echo "WARN: could not bring bridge $1 back up"
EOF
}

# netplan 撤销桥接的还原脚本: 放回桥接配置、删掉这次写的静态配置
_unbridge_netplan_restore_body() {
    cat <<EOF
rm -f /etc/netplan/99-static-ip.yaml
cp -a "$BACKUP_DIR/99-kvm-bridge.yaml" /etc/netplan/ 2>/dev/null || echo "WARN: no bridge config in $BACKUP_DIR"
netplan apply || echo "WARN: netplan apply failed during rollback"
EOF
}

# netplan 撤销桥接的变更本体（参数显式传入，见 _bridge_nmcli_apply 的说明）
_unbridge_netplan_apply() { # $1=src $2=iface $3=addr $4=gw $5=dns
    local src=$1 iface=$2 addr=$3 gw=$4 dns_list=$5
    mv "$src" "$BACKUP_DIR/"
    chg_note move "$src" "backup: $BACKUP_DIR/"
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
    chg_note write /etc/netplan/99-static-ip.yaml
    run_chg "netplan generate" netplan generate
    # 不再用 netplan try（见文件前部 NET_GUARD 一段的说明）: 回滚统一由兜底负责
    run_chg "netplan apply" netplan apply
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
            --dhcp-start) dstart=$2; shift ;;
            --dhcp-end) dend=$2; shift ;;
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
    local assume=0 purge_disks=0 family pkgs pm
    while [ $# -gt 0 ]; do
        case $1 in
            -y) assume=1 ;;
            --purge-disks) purge_disks=1 ;;
            *) die "uninstall: unknown option $1 (usage: uninstall [-y] [--purge-disks])" ;;
        esac
        shift
    done

    # 包清单与 install 共用（kvm_pkgs），按宿主机的包管理家族卸载
    family=$(require_family uninstall)
    pkgs=$(kvm_pkgs "$family" 0)
    pm=$(pkg_manager "$family")
    echo "About to REMOVE the KVM stack: $pkgs"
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
    case "$family" in
        deb)  "$pm" purge -y $pkgs; "$pm" autoremove -y ;;
        rhel) "$pm" remove -y $pkgs ;;
    esac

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
    local pass_stdin=0

    while [ $# -gt 0 ]; do
        case $1 in
            -n) name=$2; shift 2 ;;
            -m) mem=$2; shift 2 ;;
            -c) vcpu=$2; shift 2 ;;
            -s) disk=$2; shift 2 ;;
            -u) vmuser=$2; shift 2 ;;
            -p) vmpass=$2; shift 2 ;;
            --pass-stdin) pass_stdin=1; shift ;;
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
    # --pass-stdin: 密码从 stdin 来（见 secret_from_stdin），不出现在命令行上
    if [ "$pass_stdin" = 1 ]; then
        vmpass=$(secret_from_stdin vmpass) \
            || die "create: --pass-stdin given, but no '${STDIN_SECRET_PREFIX}vmpass=' line arrived on stdin"
    fi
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
                if ! probe_url_route "$cloud_url"; then
                    if [ -n "$cloud_official" ]; then
                        echo "WARNING: china mirror check failed (direct and via proxy), falling back to official (proxy needed)"
                        cloud_url="$cloud_official"
                        URL_FETCH_ROUTE="env"
                    else
                        echo "WARNING: cloud-image check failed for $cloud_url"
                    fi
                fi
            fi
        else
            # 手填 URL 也先定路线（国内源在纯代理内网需走代理）；探测失败不提前死，
            # 留给下载阶段报错，保持手填 URL 的原有语义
            URL_FETCH_ROUTE=""
            probe_url_route "$cloud_url" || URL_FETCH_ROUTE=""
        fi
        if [ "$cloud_from_cache" = 1 ]; then
            echo "[info] cloud image (local cache): $cloud_url"
        else
            case "$cloud_url" in
                http://mirrors.*|https://mirrors.*)
                    case "${URL_FETCH_ROUTE:-}" in
                        proxy) echo "[info] cloud image (CN mirror, via proxy): $cloud_url" ;;
                        *)     echo "[info] cloud image (CN mirror, direct): $cloud_url" ;;
                    esac ;;
                *) echo "[info] cloud image (OFFICIAL, proxy may be needed): $cloud_url" ;;
            esac
        fi
    fi

    # 稳定版发行版的 osinfo-db 偏旧（RHEL/Rocky 8/9 的库里没有 ubuntu24.04），virt-install
    # 4.x 遇到不认识的 os-variant 直接报错。os-variant 只调优虚拟硬件、不决定装什么系统，
    # 所以回落 generic 比整次创建失败强；查不到清单时不动（rc=2）
    local osvar_rc=0
    osvar_known "$osvar" || osvar_rc=$?
    if [ "$osvar_rc" -eq 1 ]; then
        echo "WARNING: os-variant '$osvar' is unknown to this host's osinfo-db (it is probably old)."
        echo "         Falling back to 'generic' (it only tunes virtual hardware; the OS comes from the image)."
        echo "         To teach this host the real value: kvm-setup.sh osdb-update"
        osvar="generic"
    fi
    # ARM 没有 BIOS，guest 只能 UEFI 启动（固件包由 install 装好: qemu-efi-aarch64 / AAVMF）
    local bootopt=""
    if [ "$(host_arch)" = "aarch64" ]; then
        bootopt="--boot uefi"
    fi

    if [ -n "$iso" ]; then
        [ -f "$iso" ] || die "ISO not found: $iso"
        echo "Creating $name (mem=${mem}MB cpu=$vcpu disk=${disk}G $netmode) from ISO"
        virt-install --name "$name" --memory "$mem" --vcpus "$vcpu" \
            --disk path="$diskimg",size="$disk",format=qcow2 \
            --cdrom "$iso" \
            $netopt $bootopt \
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
            echo "  target: $cache  (~580 MB, may take minutes on a slow link)"
            # 全程静默下载，只在开始/结束各打一行日志，避免高频输出拖慢 GUI。
            # 先下到 .part 临时名，成功后才改名——防止半截文件被缓存误用。
            wget_quiet_progress "$cloud_url" "$cache.part"
            mv "$cache.part" "$cache"
        fi
        # 有就顺带下校验文件（CHECKSUM / CHECKSUM.asc），列表时用来做完整性校验；
        # 缓存命中且此前没下过时也补下，缺失不影响创建
        if [ "$cloud_from_cache" != 1 ]; then
            fetch_image_checksum_sidecars "$cloud_url" "$cache"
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
            $netopt $bootopt \
            --os-variant "$osvar" \
            --noautoconsole
        rm -f "$ud"

        echo ""
        echo "[ok] VM $name created and booting (cloud-init takes 1-2 min)"
        echo "     login user : $vmuser"
        # 密码只走结果块（GUI 解析后不落日志）；输出是终端时再打一行给人看。
        # 管道/重定向时（含 GUI）日志里不会出现明文密码
        emit_result "vm_name=$name" "vm_user=$vmuser" "vm_pass=$vmpass"
        if [[ -t 1 ]]; then
            echo "     login pass : $vmpass"
        fi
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

# reboot：宿主机侧通过 libvirt 向运行中的 VM 发 ACPI 重启请求（与 stop 同口径，
# 不依赖 guest 的 SSH 凭据与网络；guest 没开 ACPI 时可能不响应，需手工强制断电重启）
do_reboot() {
    need_root "$@"
    local name="${1:-}"
    [ -n "$name" ] || die "usage: reboot <name>"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"
    local state
    state=$(virsh domstate "$name" 2>/dev/null || true)
    [ "$state" = "running" ] || die "VM $name is not running (state: ${state:-unknown}); start it first"
    virsh reboot "$name"
    echo "[ok] reboot requested for $name (ACPI; guest may take a moment to come back)"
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

# ---------- resize：调整已存在 VM 的内存/CPU/磁盘 ----------
# 内存/CPU 只在关机状态改（create 不预留 maxvcpu/maxmemory，在线热调不可靠）；
# 磁盘只放行扩大——qcow2 收缩有丢数据风险，正确路径是新建大盘迁移，工具不提供一键缩小。
# 幂等：请求值与现值相同 → [skip]；全部无变化 → [STATUS] skipped，有任一变更 → changed。

# 从 qemu-img info 抓虚拟盘当前字节数（"virtual size: 20 GiB (21474836480 bytes)"）
# 管道整体 || true：qemu-img 失败时输出空串，由调用方的 [ -n ] 检查给出 die 信息
# （pipefail 下不兜底会让赋值失败直接中止，绕过那段人话报错）
_resize_cur_bytes() { # $1=镜像文件
    qemu-img info "$1" 2>/dev/null \
        | awk '/^virtual size/ { for (i = 1; i <= NF; i++) if ($i ~ /^\(/) { gsub(/[()]/, "", $i); print $i } }' \
        | head -n1 || true
}

do_resize() {
    need_root "$@"
    local name="${1:-}" mem="" vcpu="" disk=""
    [ -n "$name" ] || die "usage: resize <name> [-m MB] [-c N] [--disk +20G|-s 40G]"
    shift || true
    while [ $# -gt 0 ]; do
        case $1 in
            -m) mem="$2"; shift 2 ;;
            -c) vcpu="$2"; shift 2 ;;
            -s|--disk) disk="$2"; shift 2 ;;
            *) die "usage: resize <name> [-m MB] [-c N] [--disk +20G|-s 40G]" ;;
        esac
    done
    [ -n "$name" ] || die "usage: resize <name> [-m MB] [-c N] [--disk +20G|-s 40G]"
    [ -n "$mem" ] || [ -n "$vcpu" ] || [ -n "$disk" ] \
        || die "nothing to resize: give -m MB / -c N / --disk +20G|-s 40G"
    virsh dominfo "$name" >/dev/null 2>&1 || die "VM not found: $name"

    case "$mem" in "") ;; *) [[ "$mem" =~ ^[0-9]+$ ]] || die "mem must be MB number: -m $mem" ;; esac
    case "$vcpu" in "") ;; *) [[ "$vcpu" =~ ^[0-9]+$ ]] || die "vcpu must be a number: -c $vcpu" ;; esac

    local state diskimg="" target="" cur_bytes disk_bytes changed=0 skipped=0
    state=$(virsh domstate "$name" 2>/dev/null || echo unknown)

    # 内存/CPU：关机才动（运行中拒绝并指路，绝不悄悄热调）
    if [ -n "$mem" ] || [ -n "$vcpu" ]; then
        case "$state" in
            *"shut off"*) ;;
            *) die "resize mem/vcpu needs the VM shut off (current state: $state). Run 'stop $name' first" ;;
        esac
    fi

    # 磁盘：定位镜像文件 + 目标字节（缩盘在这里直接拒绝，不做任何部分变更）。
    # 规格解析内联在本函数里（不进 $() 子 shell）：die 必须落在函数层级，
    # 测试环境（run_fn 关 errexit）与真实运行的行为才一致
    if [ -n "$disk" ]; then
        diskimg=$(virsh dumpxml "$name" 2>/dev/null \
            | awk -F"'" '/<source file=/{print $2; exit}')
        [ -n "$diskimg" ] || die "cannot locate the disk image of $name (raw/managed storage not supported by resize)"
        [ -f "$diskimg" ] || die "disk image not found: $diskimg"
        cur_bytes=$(_resize_cur_bytes "$diskimg")
        [ -n "$cur_bytes" ] || die "cannot read current size of $diskimg (qemu-img info failed)"
        case "$disk" in
            +*) local rel=1 v="${disk#+}" ;;
            *)  local rel=0 v="$disk" ;;
        esac
        local num="${v%[Gg]}"
        [ "$num" != "$v" ] || die "disk size needs a G suffix: $disk (e.g. --disk +20G or -s 40G)"
        [[ "$num" =~ ^[0-9]+$ ]] || die "invalid disk size: $disk (e.g. --disk +20G or -s 40G)"
        disk_bytes=$(( num * 1024 * 1024 * 1024 ))
        [ "$rel" -eq 0 ] || disk_bytes=$(( cur_bytes + num * 1024 * 1024 * 1024 ))
        if [ "$disk_bytes" -lt "$cur_bytes" ]; then
            die "shrinking is refused: $diskimg stays at $(awk -v b="$cur_bytes" 'BEGIN{printf "%.0fG", b/1073741824}') (shrink = rebuild with a bigger disk and migrate)"
        fi
    fi

    # ---- 内存 ----
    if [ -n "$mem" ]; then
        local cur_mem_mb
        cur_mem_mb=$(virsh dumpxml "$name" 2>/dev/null \
            | awk -F'[<>]' '/<memory unit=/{print $3; exit}')
        cur_mem_mb=$(( ${cur_mem_mb:-0} / 1024 ))
        if [ "$cur_mem_mb" -eq "$mem" ]; then
            echo "[skip] mem already ${mem}M"
            skipped=$(( skipped + 1 ))
        else
            virsh setmem "$name" "${mem}M" --config || die "setmem failed for $name"
            echo "[ok] mem ${cur_mem_mb}M -> ${mem}M (applies on next start)"
            changed=$(( changed + 1 ))
        fi
    fi

    # ---- CPU ----
    if [ -n "$vcpu" ]; then
        local cur_vcpu
        cur_vcpu=$(virsh dumpxml "$name" 2>/dev/null \
            | awk -F'[<>]' '/<vcpu /{print $3; exit}')
        if [ "${cur_vcpu:-0}" -eq "$vcpu" ]; then
            echo "[skip] vcpu already $vcpu"
            skipped=$(( skipped + 1 ))
        else
            virsh setvcpu "$name" "$vcpu" --config || die "setvcpu failed for $name"
            echo "[ok] vcpu ${cur_vcpu:-?} -> $vcpu (applies on next start)"
            changed=$(( changed + 1 ))
        fi
    fi

    # ---- 磁盘 ----
    if [ -n "$disk" ]; then
        if [ "$disk_bytes" -eq "$cur_bytes" ]; then
            echo "[skip] disk already $(awk -v b="$cur_bytes" 'BEGIN{printf "%.0fG", b/1073741824}')"
            skipped=$(( skipped + 1 ))
        else
            local new_spec
            new_spec=$(awk -v b="$disk_bytes" 'BEGIN{printf "%.0fG", b/1073741824}')
            case "$state" in
                *"shut off"*)
                    qemu-img resize "$diskimg" "$new_spec" || die "qemu-img resize failed for $diskimg"
                    ;;
                *)
                    target=$(virsh domblklist "$name" --details 2>/dev/null | awk '$2 == "disk" {print $3; exit}')
                    [ -n "$target" ] || die "cannot find the disk target device of $name"
                    virsh blockresize "$name" "$target" --size "$new_spec" \
                        || die "blockresize failed for $name ($target) - try shutting the VM off first"
                    ;;
            esac
            echo "[ok] disk -> $new_spec ($diskimg)"
            changed=$(( changed + 1 ))
        fi
    fi

    echo "[info] grow filesystem inside the VM after disk resize: growpart + resize2fs/xfs_growfs"
    if [ "$changed" -gt 0 ]; then
        echo "[STATUS] changed"
    else
        echo "[STATUS] skipped"
    fi
}

# destroy：永久删除 VM 定义 + 磁盘镜像（不可恢复，需手敲 VM 名确认）
do_destroy() {
    need_root "$@"
    local name="${1:-}" force=0 snap=0
    shift || true
    while [ $# -gt 0 ]; do
        case $1 in
            -y) force=1 ;;
            --snapshot) snap=1 ;;
            *) die "usage: destroy <name> [-y] [--snapshot]" ;;
        esac
        shift
    done
    [ -n "$name" ] || die "usage: destroy <name> [-y] [--snapshot]"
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
    if [ "$snap" -eq 1 ]; then
        # 删除前先打内部快照（存于 qcow2 磁盘内）；快照失败显式 die，绝不动原 VM。
        # 快照随磁盘走：删除成功后不可再恢复，只在后续删除步骤失败时留作检查点
        local tag
        tag="snap-$(date +%Y%m%d-%H%M%S)"
        virsh snapshot-create-as "$name" "$tag" "pre-destroy snapshot (kvm-setup.sh v$VERSION)" \
            || die "pre-destroy snapshot failed for $name, VM left untouched"
        echo "[ok] pre-destroy snapshot '$tag' created for $name"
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

# ---------- isolate：一键隔离（S5 事件响应） ----------
# 断业务网、保留管理网；动手前先打内部快照留现场。默认管理网 = NAT 'default'
# （本工具的跳板链是 Windows -> 宿主机 -> VM 的 NAT IP）；源为桥接/直连的业务网卡
# 全部卸下，管理路径挂在别的网络里时用 --keep <source> 指定。
# 安全阀：keep 的源在网卡列表里找不到、隔离会把网卡一块不剩地卸掉时直接拒绝。
# 幂等：没有业务网卡时打 skipped 提示，不重复打快照。
do_isolate() {
    need_root "$@"
    need_cmd virsh
    local name="${1:-}" assume=0 keep="default" nosnap=0
    if [ $# -gt 0 ]; then shift; fi
    while [ $# -gt 0 ]; do
        case $1 in
            -y) assume=1 ;;
            --no-snapshot) nosnap=1 ;;
            --keep) keep="${2:-}"; shift ;;
            *) die "usage: isolate <name> [-y] [--no-snapshot] [--keep <network|bridge source>]" ;;
        esac
        shift
    done
    [ -n "$name" ] && [ -n "$keep" ] || die "usage: isolate <name> [-y] [--no-snapshot] [--keep <source>]"
    # 不写 >/dev/null 2>&1（log-gaps 的 swallow 指标）：看 dominfo 是否给出 Id 行
    virsh dominfo "$name" 2>&1 | grep -q "^Id:" || die "VM not found: $name"
    if [ "$assume" -ne 1 ]; then
        if [[ -t 0 ]]; then
            local reply
            echo "Isolate '$name': snapshot first, then detach every NIC whose source is not '$keep'."
            read -r -p "Proceed? [y/N]: " reply
            case $reply in y|Y) ;; *) die "Cancelled" ;; esac
        else
            die "Non-interactive: pass -y to confirm"
        fi
    fi
    # 盘点网卡（domiflist 列序：Interface Type Source Model MAC）
    local nics_file total=0 business=0 unsupported=0 det_type det_src det_mac
    nics_file=$(mktemp "${TMPDIR:-/tmp}/domiflist-$name.XXXXXX")
    virsh domiflist "$name" | awk 'NF>=5 && $1 != "Interface" && $2 !~ /^-+$/ {print $2"|"$3"|"$5}' > "$nics_file" || :
    while IFS='|' read -r det_type det_src det_mac; do
        [ -n "$det_type" ] || continue
        case "$det_type" in
            network|bridge|direct|ethernet)
                total=$((total + 1))
                [ "$det_src" = "$keep" ] || business=$((business + 1)) ;;
            *) unsupported=$((unsupported + 1)) ;;
        esac
    done < "$nics_file"
    if [ "$unsupported" -gt 0 ]; then
        echo "[warn] $unsupported NIC(s) use a type this script cannot detach (hostdev/vhostuser?) - check: virsh domiflist $name"
    fi
    if [ "$business" -eq 0 ]; then
        rm -f -- "$nics_file"
        echo "[ok] $name already isolated (no NIC outside '$keep' to detach)"
        if [ "$total" -gt 1 ]; then
            echo "     note: all $total NIC(s) share source '$keep' - isolate them at the switch/firewall (VLAN/ACL) instead"
        fi
        return 0
    fi
    if [ "$business" -eq "$total" ]; then
        rm -f -- "$nics_file"
        die "isolation would detach every NIC of '$name' (source '$keep' not found among its NICs) - keep one reachable via --keep <source>"
    fi
    # 动手前先打快照：失败就不动网卡（快照随磁盘走，事后可回滚到隔离前状态）；
    # --no-snapshot 是「快照打不了也要先断网」的应急出口
    local tag=""
    if [ "$nosnap" -eq 1 ]; then
        echo "[warn] --no-snapshot: skipping pre-isolate snapshot (no rollback point)"
    else
        tag="iso-$(date +%Y%m%d-%H%M%S)"
        if ! virsh snapshot-create-as "$name" "$tag" "pre-isolate snapshot (kvm-setup.sh v$VERSION)"; then
            rm -f -- "$nics_file"
            die "pre-isolate snapshot failed for $name, VM left untouched (retry, or pass --no-snapshot to isolate without a snapshot)"
        fi
        echo "[ok] pre-isolate snapshot '$tag' created for $name"
    fi
    # 非关机（含 paused/pmsuspended）的 VM 同时卸 live 与持久配置（重启后业务网不再回来）；关机的只卸配置
    local state live_flags="" failed=0
    state=$(virsh domstate "$name" 2>&1 || :)
    case "$state" in
        *"shut off"*) live_flags="" ;;
        *) live_flags="--live" ;;
    esac
    while IFS='|' read -r det_type det_src det_mac; do
        [ -n "$det_type" ] || continue
        case "$det_type" in
            network|bridge|direct|ethernet) ;;
            *) continue ;;
        esac
        [ "$det_src" = "$keep" ] && continue
        # shellcheck disable=SC2086
        if ! virsh detach-interface "$name" --type "$det_type" --mac "$det_mac" $live_flags --config; then
            echo "[warn] detach failed for $det_mac ($det_type/$det_src) - check virsh domiflist manually"
            failed=$((failed + 1))
        fi
    done < "$nics_file"
    rm -f -- "$nics_file"
    if [ "$failed" -gt 0 ]; then
        die "isolation incomplete for $name: $failed of $business business NIC(s) failed to detach - business network may still be reachable; check: virsh domiflist $name"
    fi
    echo "[ok] isolated $name: detached $business NIC(s), kept $((total - business)) on '$keep'"
    echo "     verify: virsh domiflist $name ; snapshot: sudo bash $0 snapshot-list $name"
}

# ---------- forensics：取证包（S5 事件响应） ----------
# 宿主机侧采集 virsh dumpxml / domiflist / 快照列表；guest 侧经 ssh（BatchMode，key
# 认证；ssh 到不了就失败并把宿主机侧现场留在临时目录）采集只读现场：
# 进程 / 连接 / cron / timers / units / authorized_keys / /etc /usr/bin /tmp 最近改动。
# 打包落 outdir（默认 $VM_DIR）并 chmod 600 —— 事件期间证据不出宿主机，离线分析。
do_forensics() {
    need_root "$@"
    need_cmd virsh
    local name="${1:-}" target="${2:-}" outdir="${3:-$VM_DIR}"
    [ -n "$name" ] && [ -n "$target" ] || die "usage: forensics <name> <user@vm-ip> [outdir]"
    virsh dominfo "$name" 2>&1 | grep -q "^Id:" || die "VM not found: $name"
    [ -d "$outdir" ] || die "output dir not found: $outdir (pass the VM disk dir or create it)"
    [ -n "$(command -v ssh)" ] || die "ssh not found on this host"
    local ts work tarball
    ts=$(date +%Y%m%d-%H%M%S)
    work=$(mktemp -d "${TMPDIR:-/tmp}/forensics-$name.XXXXXX")
    tarball="$outdir/forensics-$name-$ts.tar.gz"
    # 宿主机侧：virsh 失败不中断取证（有多少收多少）
    virsh dumpxml "$name" > "$work/host-virsh-dumpxml.txt" || :
    virsh domiflist "$name" > "$work/host-virsh-domiflist.txt" || :
    virsh snapshot-list "$name" > "$work/host-virsh-snapshots.txt" || :
    printf '%s\n' "$ts" > "$work/host-collected-at.txt"
    # guest 侧：只读采集脚本喂给 ssh bash -s，正文回传。guest 里的命令不写任何东西；
    # 最后 exit 0：个别命令缺失/失败不影响整体退出码（分节内容缺了看得出来）
    if ! ssh -o BatchMode=yes -o ConnectTimeout=10 -- "$target" bash -s \
        > "$work/guest-collect.txt" 2> "$work/guest-collect.err" <<'GUEST'
echo "=== basic ==="
hostname
date -u
uname -a
uptime
echo "=== network ==="
ip -br addr || ip addr
ip route
echo "=== processes ==="
ps auxf
echo "=== connections ==="
ss -tunap
ss -s
echo "=== cron ==="
crontab -l
cat /etc/crontab
ls -la /etc/cron.d /etc/cron.daily /etc/cron.hourly
cat /etc/cron.d/* 2>&1
ls -la /var/spool/cron /var/spool/cron/crontabs
echo "=== timers ==="
systemctl list-timers --all --no-pager
echo "=== units (services) ==="
systemctl list-units --type=service --all --no-pager
ls -la /etc/systemd/system /etc/systemd/system/multi-user.target.wants
echo "=== authorized_keys ==="
cat /root/.ssh/authorized_keys
cat /home/*/.ssh/authorized_keys
echo "=== recent changes (7d): /etc /usr/bin ==="
find /etc /usr/bin -xdev -mtime -7 -ls
echo "=== recent changes (7d): /tmp ==="
ls -la /tmp
find /tmp -xdev -mtime -7 -ls
echo "=== logins (last) ==="
last -aF -n 50
exit 0
GUEST
    then
        die "guest collection failed over ssh ($target) - key auth from this host to the VM required, and BatchMode also rejects an unknown host key (add it to known_hosts first); host-side artifacts kept in $work"
    fi
    # umask 077 子 shell 内创建，避免「按 umask 建完再 chmod」之间的可读窗口
    ( umask 077; tar -czf "$tarball" -C "$work" . )
    chmod 600 "$tarball"
    rm -rf -- "$work"
    echo "[ok] forensics bundle: $tarball"
    if [ -n "$(command -v sha256sum)" ]; then
        digest=$(sha256sum "$tarball" | awk '{print $1}') || :
        if [ -n "${digest:-}" ]; then
            ( umask 077; printf '%s  %s\n' "$digest" "${tarball##*/}" > "$tarball.sha256" )
            echo "     sha256: $digest  ($tarball.sha256)"
        fi
    fi
    echo "     contents: host virsh xml/ifaces/snapshots + guest ps/conn/cron/timers/units/keys/recent-changes"
    echo "     copy it OFF this host before further actions; analyze offline"
}

# ---------- clone：全量克隆（virt-clone；源 VM 必须关机） ----------
do_clone() {
    need_root "$@"
    need_cmd virt-clone
    local src="" new="" force=0
    while [ $# -gt 0 ]; do
        case $1 in
            -n) new=$2; shift ;;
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

# ---------- cache-list / cache-delete：云镜像缓存维护 ----------
# create --cloud 下载的镜像按 "$VM_DIR/.cache-<URL basename>" 保存，长期积累会占
# 几十 GB。GUI「运维台 → 虚拟机缓存」调 cache-list 展示 + cache-delete 清理。
# cache-list 输出 ---VM-CACHE--- 块，每行 13 列以 | 分隔：
#   filename|os|version|arch|format|mtime|size|bytes|vsize|epoch|path|verify|sig
# 取不到的字段用 '-'，绝不因单个文件信息缺失让整份清单失败。
# verify = ok|mismatch|no-checksum|unsupported|partial（对照 <cache>.CHECKSUM 校验）；
# sig = yes|no（<cache>.CHECKSUM.asc 是否存在）。校验文件本身不作为缓存行输出。

vm_cache_os_info() { # $1=缓存文件名 -> "OS|版本|架构|格式"
    local f="${1#.cache-}" ext arch="-" os="Unknown" ver="-" raw="$1"
    [[ "$raw" == *.part ]] && raw="${raw%.part}"
    f="${raw#.cache-}"
    ext="${f##*.}"
    [ "$ext" = "$f" ] && ext="-"
    case "$f" in
        *amd64*|*x86_64*|*X86_64*) arch="x86_64" ;;
        *aarch64*|*arm64*|*ARM64*) arch="aarch64" ;;
    esac
    case "$f" in
        Fedora-Cloud-Base-*|Fedora-Cloud-*|fedora-*)
            os="Fedora Cloud"
            if [[ "$f" =~ [Ff]edora[^0-9]*([0-9]+) ]]; then ver="${BASH_REMATCH[1]}"; fi ;;
        ubuntu-*|Ubuntu-*|noble-*|jammy-*|focal-*|plucky-*|questing-*|resolute-*)
            os="Ubuntu"
            if [[ "$f" =~ ([0-9]+)\.([0-9]+) ]]; then ver="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"; fi
            case "$f" in
                noble-*)   [ "$ver" = "-" ] && ver="24.04" ;;
                jammy-*)   [ "$ver" = "-" ] && ver="22.04" ;;
                focal-*)   [ "$ver" = "-" ] && ver="20.04" ;;
                plucky-*)  [ "$ver" = "-" ] && ver="25.04" ;;
                questing-*) [ "$ver" = "-" ] && ver="25.10" ;;
                resolute-*) [ "$ver" = "-" ] && ver="26.04" ;;
            esac ;;
        debian-*|Debian-*|bookworm-*|trixie-*|bullseye-*|forky-*)
            os="Debian"
            if [[ "$f" =~ [Dd]ebian[^0-9]*([0-9]+) ]]; then ver="${BASH_REMATCH[1]}"; fi
            case "$f" in
                bookworm-*) [ "$ver" = "-" ] && ver="12" ;;
                trixie-*)   [ "$ver" = "-" ] && ver="13" ;;
                bullseye-*) [ "$ver" = "-" ] && ver="11" ;;
                forky-*)    [ "$ver" = "-" ] && ver="14" ;;
            esac ;;
        Rocky-*|rocky-*) os="Rocky Linux"
            if [[ "$f" =~ [Rr]ocky[^0-9]*([0-9]+) ]]; then ver="${BASH_REMATCH[1]}"; fi ;;
        AlmaLinux-*|almalinux-*) os="AlmaLinux"
            if [[ "$f" =~ [Aa]lma[Ll]inux[^0-9]*([0-9]+) ]]; then ver="${BASH_REMATCH[1]}"; fi ;;
        CentOS-*|centos-*) os="CentOS Stream"
            if [[ "$f" =~ [Cc]ent[Oo][Ss][^0-9]*([0-9]+) ]]; then ver="${BASH_REMATCH[1]}"; fi ;;
        openSUSE-*|opensuse-*) os="openSUSE"
            if [[ "$f" =~ [Tt]umbleweed ]]; then ver="Tumbleweed"
            elif [[ "$f" =~ [Ll]eap[^0-9]*([0-9]+\.[0-9]+) ]]; then ver="${BASH_REMATCH[1]}"; fi ;;
        Windows-*|windows-*|win*) os="Windows" ;;
    esac
    printf '%s|%s|%s|%s\n' "$os" "$ver" "$arch" "$ext"
}

# 校验单个缓存镜像（对照同目录的 <cache>.CHECKSUM / <cache>.CHECKSUM.asc）：
# 输出 "verify|sig"：
#   verify: ok=哈希一致 / mismatch=不一致 / no-checksum=没有校验文件 /
#           unsupported=校验文件解析不出已知哈希或缺少对应哈希工具 / partial=.part 未下完
#   sig:    yes/no = <cache>.CHECKSUM.asc 是否存在（仅提示，不做 GPG 验签）
# 哈希算法按校验文件里十六进制串的长度推断（64=SHA256、128=SHA512 等）。
vm_cache_verify() { # $1=缓存镜像路径
    local p=$1 csum="$1.CHECKSUM" asc="$1.CHECKSUM.asc"
    local expected="" actual="" hcmd="" hcmd_path="" status="" sig=no
    if [ -s "$asc" ]; then
        sig=yes
    fi
    case "$p" in
        *.part)
            printf 'partial|%s\n' "$sig"
            return 0 ;;
    esac
    if [ ! -s "$csum" ]; then
        printf 'no-checksum|%s\n' "$sig"
        return 0
    fi
    expected=$(awk '
        /^-----BEGIN PGP SIGNATURE-----/ { exit }
        {
            s = $0
            while (match(s, /[0-9a-fA-F]+/)) {
                t = substr(s, RSTART, RLENGTH)
                n = length(t)
                if (n == 32 || n == 40 || n == 64 || n == 96 || n == 128) { print t; exit }
                s = substr(s, RSTART + RLENGTH)
            }
        }' "$csum") || expected=""
    case "${#expected}" in
        128) hcmd=sha512sum ;;
        96)  hcmd=sha384sum ;;
        64)  hcmd=sha256sum ;;
        40)  hcmd=sha1sum ;;
        32)  hcmd=md5sum ;;
        *)   printf 'unsupported|%s\n' "$sig"; return 0 ;;
    esac
    hcmd_path=$(command -v "$hcmd") || hcmd_path=""
    if [ -z "$hcmd_path" ]; then
        printf 'unsupported|%s\n' "$sig"
        return 0
    fi
    if actual=$("$hcmd" -- "$p"); then
        actual=${actual%% *}
        if [ "${actual,,}" = "${expected,,}" ]; then
            status=ok
        else
            status=mismatch
        fi
    else
        status=unsupported
    fi
    printf '%s|%s\n' "$status" "$sig"
}

do_cache_list() {
    need_root "$@"
    local d="${VM_DIR:-/var/lib/libvirt/images}" p name info os ver arch fmt
    local stat_out raw_bytes epoch mtime_full mtime="-" sz_readable="-" vsize="-" vbytes
    local verify_out verify sig
    echo '---VM-CACHE---'
    [ -d "$d" ] || return 0
    while IFS= read -r p; do
        [[ -n "$p" && -f "$p" ]] || continue
        name=${p##*/}
        case "$name" in
            *.CHECKSUM|*.CHECKSUM.*) continue ;;
        esac
        info=$(vm_cache_os_info "$name")
        IFS='|' read -r os ver arch fmt <<< "$info"
        stat_out=$(stat -c '%s|%Y|%y' -- "$p" 2>/dev/null || true)
        if IFS='|' read -r raw_bytes epoch mtime_full <<< "$stat_out" \
            && [ -n "$raw_bytes" ] && [[ "$raw_bytes" =~ ^[0-9]+$ ]]; then
            sz_readable=$(human_size "$raw_bytes")
            mtime="${mtime_full:0:19}"
        else
            raw_bytes="-"; epoch="-"
        fi
        vsize="-"
        if command -v qemu-img >/dev/null 2>&1; then
            vbytes=$(qemu-img info --output=json "$p" 2>/dev/null \
                | sed -n 's/.*"virtual-size"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' \
                | grep -m1 . || true)
            [ -n "$vbytes" ] && vsize=$(human_size "$vbytes")
        fi
        verify_out=$(vm_cache_verify "$p")
        IFS='|' read -r verify sig <<< "$verify_out"
        printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' \
            "$name" "$os" "$ver" "$arch" "$fmt" "$mtime" \
            "$sz_readable" "$raw_bytes" "$vsize" "$epoch" "$p" "$verify" "$sig"
    done < <(ls -1t "$d"/.cache-* 2>/dev/null)
}

do_cache_delete() {
    need_root "$@"
    local name="${1:-}" d="${VM_DIR:-/var/lib/libvirt/images}" p
    [ -n "$name" ] || die "usage: cache-delete <cache-filename>"
    [[ "$name" == .cache-* && "$name" != */* && "$name" != '.' && "$name" != '..' ]] \
        || die "cache-delete: only .cache-* files under $VM_DIR can be deleted: '$name'"
    case "$name" in
        *.CHECKSUM|*.CHECKSUM.*)
            die "cache-delete: '$name' is a checksum sidecar; delete its image instead" ;;
    esac
    p="$d/$name"
    [ -f "$p" ] || die "cache file not found: $p"
    rm -f -- "$p" "$p.CHECKSUM" "$p.CHECKSUM.asc" "$p.CHECKSUM.part" "$p.CHECKSUM.asc.part"
    echo "[ok] deleted cache: $name"
}

# ---------- 主流程 ----------
main() {
    log_init kvm-setup
    log_diag_register kvm network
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
        # 兜底的确认/回滚入口（另一条 SSH 会话或 GUI 调用）: 退出码原样传出，不走 ERR 处理
        net-confirm)  net_confirm_cmd "$@" || exit $? ;;
        net-rollback) net_rollback_cmd "$@" || exit $? ;;
        uninstall) do_uninstall "$@" ;;
        list)     do_list "$@" ;;
        inventory) do_inventory "$@" ;;
        console)  do_console "$@" ;;
        start)    do_start "$@" ;;
        reboot)   do_reboot "$@" ;;
        stop)     do_stop "$@" ;;
        autostart) do_autostart "$@" ;;
        resize)   do_resize "$@" ;;
        destroy)  do_destroy "$@" ;;
        snapshot) do_snapshot "$@" ;;
        snapshot-list) do_snapshot_list "$@" ;;
        snapshot-restore) do_snapshot_restore "$@" ;;
        snapshot-delete) do_snapshot_delete "$@" ;;
        isolate)  do_isolate "$@" ;;
        forensics) do_forensics "$@" ;;
        clone)    do_clone "$@" ;;
        cache-list)   do_cache_list "$@" ;;
        cache-delete) do_cache_delete "$@" ;;
        version|-V|--version) echo "kvm-setup.sh v$VERSION" ;;
        help|-h|--help)
            case "${1:-}" in
                create) usage_create ;;
                *)      usage ;;
            esac ;;
        *)        usage; die "unknown action: $action" ;;
    esac
}
