
# 字节数 -> 人类可读（20G / 1.2G / 348M），口径同 ls -lh: 1024 进制，满 10 不带小数
human_size() { # $1=字节数
    awk -v b="$1" 'BEGIN {
        n = split("B K M G T P", u, " ")
        i = 1
        while (b >= 1024 && i < n) { b /= 1024; i++ }
        if (i == 1 || b >= 10) printf "%.0f%s", b, u[i]
        else printf "%.1f%s", b, u[i]
    }'
}

# 宿主机上的网桥名，一行一个（sysfs 直读；目录读不到时输出空）。总是返回 0
host_bridges() {
    local d
    [ -d "$SYSFS_NET" ] || return 0
    for d in "$SYSFS_NET"/*; do
        [ -d "$d/bridge" ] && echo "${d##*/}"
    done
    return 0
}

# 一台 VM 的磁盘占用（人类可读）。问 libvirt 这台 VM 的盘在哪（domblklist），
# 累加 file 类型的硬盘——不含 cdrom（cloud-init 的种子盘是 cdrom，不算占用）；
# libvirt 答不上来时退回默认目录的同名文件（本脚本 create 出来的盘都在那）；
# 一个都找不到则输出空（调用方显示 N/A）。总是返回 0
vm_disk_usage() { # $1=VM 名
    local paths p total=0 sz
    paths=$(virsh domblklist "$1" --details 2>/dev/null \
        | awk '$1 == "file" && $2 == "disk" && $4 != "-" {print $4}' || true)
    [ -n "$paths" ] || paths="$VM_DIR/$1.qcow2"
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        sz=$(stat -c %s -- "$p" 2>/dev/null || true)
        case "$sz" in ''|*[!0-9]*) continue ;; esac
        total=$((total + sz))
    done <<< "$paths"
    [ "$total" -gt 0 ] || return 0
    human_size "$total"
}

# ---------- inventory：机器可读的虚拟机清单 ----------
# GUI「刷新清单」与外部脚本用；人读请用 list。
# 契约见文件前部对 ---VMINV--- 等标记的说明。只读、不改任何东西。
# 任何一项取不到都降级成空值，不让整份清单失败——"没有 VM"和"清单命令失败"
# 对 GUI 是两回事: 前者可以覆盖缓存，后者不能。所以 virsh 出错时也以 0 退出，
# 只在标记之前打一行 warn（解析方不看标记之前的内容）。
do_inventory() {
    need_root "$@"
    local names="" rc=0 vm state mac ip disk
    if ! command -v virsh >/dev/null 2>&1; then
        echo "[warn] virsh not found - no KVM stack on this host (kvm-setup.sh install)" >&2
    else
        names=$(virsh list --all --name 2>/dev/null) || rc=$?
        if [ "$rc" -ne 0 ]; then
            echo "[warn] 'virsh list' failed (exit $rc, libvirt: $(libvirt_state)) - list left empty" >&2
            names=""
        fi
    fi
    echo "$INV_BEGIN"
    while IFS= read -r vm; do
        [ -n "$vm" ] || continue
        state=$(virsh domstate "$vm" 2>/dev/null || echo unknown)
        # domifaddr 每行: 名称  MAC  协议  地址/掩码；取第一条 ipv4 行的 MAC 与地址
        read -r mac ip <<< "$(virsh domifaddr "$vm" 2>/dev/null | awk '/ipv4/ {print $2, $4; exit}' || true)"
        disk=$(vm_disk_usage "$vm")
        printf '%s|%s|%s|%s|%s\n' "$vm" "$state" "$ip" "$mac" "${disk:-N/A}"
    done <<< "$names"
    echo "$STORAGE_BEGIN"
    df -h "$VM_DIR" 2>/dev/null | tail -1 || true
    echo "$BRIDGES_BEGIN"
    host_bridges
    echo "$SECTIONS_END"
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
      options: [-b br0] [--rollback [SECS] | --no-rollback]
               network changes arm an automatic rollback unless confirmed in time;
               interactive terminals get it by default
  natrange <CIDR>      rewrite the default NAT network range, e.g. 192.168.100.0/24
                       options: [--dhcp-start IP] [--dhcp-end IP] [-y]
                       (must NOT overlap the host LAN - use bridge for that)
  unbridge [-b br0]    undo the bridge (NIC back to direct IP)
      options: [--rollback [SECS] | --no-rollback]  (same as bridge)
  net-confirm          keep the unconfirmed network change: cancels the rollback.
                       Run it from any session (e.g. a new SSH connection after the
                       IP moved) within the rollback window.
  net-rollback         restore the previous network config right now
  create -n vm1 --cloud [URL] | --iso FILE
      options: [-m MB] [-c CPU] [-s GB] [-u user] [-p pass]
               [-o os-variant] [--bridge br0 | --nat] [--autostart]
  list                 list all VMs
  inventory            machine-readable VM inventory (name|state|ip|mac|disk per line,
                       plus storage and bridge sections; read-only)
  start <name>         power on a VM
  reboot <name>        ACPI reboot a running VM (via libvirt, no guest SSH needed)
  stop <name> [-f]     graceful shutdown (-f = force power off)
  console <name>       attach serial console (exit with Ctrl+])
  destroy <name> [-y] [--snapshot]
                       PERMANENTLY delete VM + disk (not a stop!); --snapshot
                       takes an internal snapshot first, failure aborts the delete
  snapshot <name> [tag]        create a snapshot (default tag: snap-<timestamp>)
  snapshot-list <name>         list snapshots of a VM
  snapshot-restore <name> <tag> [-y]   revert VM to a snapshot (changes since are LOST)
  snapshot-delete <name> <tag>         delete a snapshot
  isolate <name> [-y] [--no-snapshot] [--keep SRC]     incident response: snapshot first, then detach
                       every NIC whose source is not SRC (default: NAT 'default');
                       refuses to detach every NIC (keep one reachable via --keep);
                       idempotent when there is nothing to detach
  forensics <name> <user@vm-ip> [outdir]
                       read-only evidence bundle (tar.gz, 0600, in VM_DIR):
                       host-side virsh dumpxml/domiflist/snapshot-list + guest-side
                       ps/connections/cron/timers/units/authorized_keys/recent
                       changes (/etc /usr/bin /tmp, 7d) via ssh key auth (BatchMode)
  clone <src> -n <new> [-y]    full disk clone of a shut-off VM (virt-clone)
  autostart <name> on|off   control auto-start at host boot
  resize <name> [-m MB] [-c N] [--disk +20G|-s 40G]
                       adjust memory/vcpu (shut-off VMs only) and grow disks
                       (grows only - shrinking is refused; a running VM grows
                       its disk online via virsh blockresize)
  cache-list               machine-readable cloud image cache list (---VM-CACHE--- block)
  cache-delete <filename>  delete one .cache-* file from $VM_DIR (GUI cache maintenance)
  uninstall [-y] [--purge-disks]   remove the KVM stack itself

Typical flow: setup-ip.sh -> setup-proxy.sh -> install -> [bridge] -> create
  (bridge is OPTIONAL: skip it and VMs run behind NAT, host-only access)

Hosts: apt family (Ubuntu/Debian and derivatives) or dnf/yum family (Fedora/RHEL/Rocky/
  Alma/CentOS Stream and RHEL-blooded derivatives such as openEuler or Kylin V10),
  on x86_64 or aarch64. Only install/uninstall depend on the distro; every other
  action just needs virsh. openSUSE (zypper) is not supported by install/uninstall.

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
  --pass-stdin     read the password from stdin instead of -p, so it never
                   shows up in the command line (`ps` sees command lines).
                   Interactive terminal: you are prompted. Non-interactive:
                   the first line of the form "__SECRET__vmpass=<password>"
                   is used and every other line is ignored (the GUI sends it
                   after the sudo password line).
                   The password is reported in a ---RESULT-BEGIN--- block;
                   on a terminal an extra "login pass :" line is printed.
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
