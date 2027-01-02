#!/usr/bin/env bats
# kvm-setup.sh 的单元测试：纯逻辑 + 命令拼装，全部走桩，不碰系统、不联网。
# 运行: bash scripts/__tests__/run.sh kvm
source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script kvm-setup.sh

# 宿主机架构来自 uname -m: 全局放一个桩，各测试用 FAKE_ARCH 控制（默认 x86_64）
stub uname <<'EOF'
#!/usr/bin/env bash
echo "${FAKE_ARCH:-x86_64}"
EOF

# 写一份假的 os-release 给被测函数读
osr() { # 各参数=文件的一行
    printf '%s\n' "$@" > "$TMP_DIR/os-release"
    OS_RELEASE_FILE="$TMP_DIR/os-release"
}

# inventory 相关的桩: 镜像目录指到临时目录（退回默认目录找磁盘的分支会用到）
VM_DIR="$TMP_DIR/images"
# need_root 看 id -u
stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
# 假的 virsh: 两台 VM（vm1 运行中、vm2 已关机），行为由环境变量开关控制
stub virsh <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "list --all")
    [ -z "${VIRSH_LIST_FAIL:-}" ] || exit 1
    printf '%s\n' vm1 vm2 ;;
  "domstate vm1")    echo running ;;
  "domstate vm2")    echo "shut off" ;;
  "domifaddr vm1")   printf ' Name    MAC address        Protocol   Address\n vm1     52:54:00:aa:bb:01   ipv4       192.168.122.10/24\n' ;;
  "domifaddr vm2")   echo " (none)" ;;
  "domblklist vm1")
    [ -z "${VIRSH_NO_BLKLIST:-}" ] || exit 1
    printf ' Type    Device   Target   Source\n ---------------------------------------------\n file    disk     vda      /pool/vm1.qcow2\n file    disk     vdb      /pool/vm1-data.qcow2\n file    cdrom    sda      /pool/vm1-cloud-init.iso\n block   disk     vdc      -\n' ;;
  "domblklist vm2")  exit 1 ;;
  "domblklist vm3")  exit 1 ;;
  *) echo "virsh stub: unexpected $*" >&2; exit 2 ;;
esac
EOF
# 假的 stat: 只认 "-c %s -- <路径>"，大小查 STAT_SIZES（"路径=字节" 以空格分隔）
stub stat <<'EOF'
#!/usr/bin/env bash
p="${!#}"
for s in ${STAT_SIZES:-}; do
    [ "${s%%=*}" = "$p" ] && { echo "${s##*=}"; exit 0; }
done
exit 1
EOF
stub df <<'EOF'
#!/usr/bin/env bash
echo "Filesystem      Size  Used Avail Use% Mounted on"
echo "/dev/sda1       100G   40G   60G  40% /"
EOF

# ---------- 家族判定 ----------

# 仅靠机器上存在的包管理器判家族
@test "t_detect_family_by_tools" {
    local f
    FAKE_ONLY=1
    for f in "apt-get deb" "dnf rhel" "yum rhel" "zypper suse"; do
        FAKE_CMDS=${f%% *}
        run_fn detect_family
        assert_eq "${f##* }" "$OUT" "only ${f%% *} -> ${f##* }"
        assert_eq 0 "$RC" "only ${f%% *}: exit code"
    done
    FAKE_CMDS=""
    run_fn detect_family
    assert_eq "" "$OUT" "no package manager: empty output"
    assert_eq 1 "$RC" "no package manager: exit code"
    FAKE_ONLY=""
}

# apt 与 dnf 并存时按 os-release 的倾向消歧；两种分隔符写法、大写 ID 都要认
@test "t_detect_family_disambiguates_by_os_release" {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get dnf"
    osr 'ID="rocky"' 'ID_LIKE="rhel fedora centos"'
    run_fn detect_family
    assert_eq rhel "$OUT" "apt+dnf on a RHEL-blooded distro -> rhel"

    osr 'ID="Kylin"' 'ID_LIKE="rhel,fedora,centos"'
    run_fn detect_family
    assert_eq rhel "$OUT" "comma-separated ID_LIKE and upper-case ID -> rhel"

    osr 'ID="uos"' 'ID_LIKE="debian"'
    run_fn detect_family
    assert_eq deb "$OUT" "apt+dnf on a debian-blooded distro -> deb"
    FAKE_ONLY=""
    FAKE_CMDS=""
}

@test "t_detect_family_env_override" {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    KVM_SETUP_FAMILY=rhel
    run_fn detect_family
    assert_eq rhel "$OUT" "KVM_SETUP_FAMILY forces the family"
# 被测脚本读取的家族覆盖变量
# shellcheck disable=SC2034
    KVM_SETUP_FAMILY=rhelos
    run_fn detect_family
    assert_eq 1 "$RC" "invalid KVM_SETUP_FAMILY is rejected"
    assert_contains "must be deb, rhel or suse" "$ERR" "invalid override explains itself"
    unset KVM_SETUP_FAMILY
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# 不支持的家族不是默默失败，而是给出可以照着做的手动指引
@test "t_require_family_gives_guidance_when_unsupported" {
    FAKE_ONLY=1
    osr 'ID="opensuse-leap"' 'PRETTY_NAME="openSUSE Leap 15.5"'
    FAKE_CMDS="zypper"
    run_fn require_family install
    assert_eq 1 "$RC" "suse: install refuses"
    assert_contains "zypper install" "$ERR" "suse: tells how to install by hand"

    FAKE_CMDS=""
    run_fn require_family uninstall
    assert_eq 1 "$RC" "unknown family: uninstall refuses"
    assert_contains "openSUSE Leap 15.5" "$ERR" "unknown family: names the distro"
    assert_contains "KVM_SETUP_FAMILY" "$ERR" "unknown family: mentions the override"

    FAKE_CMDS="apt-get"
    run_fn require_family install
    assert_eq deb "$OUT" "deb: passes through"
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# 显示名逐行解析，不 source os-release（发行版控制的内容不该进当前 shell）
@test "t_distro_label_reads_os_release_without_sourcing" {
    osr 'NAME="Ubuntu"' 'VERSION="24.04.1 LTS (Noble Numbat)"' 'ID="ubuntu"' \
        'VERSION_ID="24.04"' 'PRETTY_NAME="Ubuntu 24.04.1 LTS"'
    run_fn distro_label
    assert_eq "Ubuntu 24.04.1 LTS (ubuntu)" "$OUT" "ubuntu"

    osr 'NAME="Kylin Linux Advanced Server"' 'ID=kylin' 'PRETTY_NAME="Kylin Linux Advanced Server V10 (Sword)"'
    run_fn distro_label
    assert_eq "Kylin Linux Advanced Server V10 (Sword) (kylin)" "$OUT" "kylin, unquoted ID"

    osr 'NAME="openEuler"' 'ID="openEuler"' 'PRETTY_NAME="openEuler 24.03 LTS"'
    run_fn distro_label
    assert_eq "openEuler 24.03 LTS (openEuler)" "$OUT" "mixed-case ID kept as is"

# 被测脚本读取的路径覆盖变量
# shellcheck disable=SC2034
    OS_RELEASE_FILE="$TMP_DIR/does-not-exist"
    run_fn distro_label
    assert_eq "unknown distro" "$OUT" "missing os-release"
}

@test "t_pkg_manager" {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"; run_fn pkg_manager deb;  assert_eq apt-get "$OUT" "deb -> apt-get"
    FAKE_CMDS="dnf";     run_fn pkg_manager rhel; assert_eq dnf     "$OUT" "rhel with dnf -> dnf"
    FAKE_CMDS="yum";     run_fn pkg_manager rhel; assert_eq yum     "$OUT" "rhel with only yum -> yum"
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# install 与 uninstall 共用的包名清单：按家族 + 宿主机架构
@test "t_kvm_pkgs_per_family_and_arch" {
    export FAKE_ARCH=x86_64
    run_fn kvm_pkgs deb 0
    assert_eq "qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst qemu-utils" "$OUT" "deb x86_64"
    export FAKE_ARCH=aarch64
    run_fn kvm_pkgs deb 0
    assert_eq "qemu-system-arm qemu-efi-aarch64 libvirt-daemon-system libvirt-clients virtinst qemu-utils" \
        "$OUT" "deb aarch64 (qemu-system-arm carries the aarch64 binary)"
    run_fn kvm_pkgs rhel 0
    assert_eq "qemu-kvm libvirt virt-install" "$OUT" "rhel (arch-independent package names)"
    run_fn kvm_pkgs rhel 1
    assert_eq "qemu-kvm libvirt virt-install virt-manager" "$OUT" "rhel + gui"
    run_fn kvm_pkgs suse 0
    assert_eq 1 "$RC" "unsupported family refused"
    unset FAKE_ARCH
}

# install/uninstall 不再写死 Ubuntu 与 apt（v1.15 及以前的行为），统一走 require_family
@test "t_install_is_not_ubuntu_only" {
    local body
    body=$(declare -f do_install do_uninstall)
    assert_eq "" "$(echo "$body" | grep -E 'Ubuntu hosts only|apt-get (install|purge)')" \
        "no Ubuntu guard and no hard-coded apt in install/uninstall"
    assert_contains "require_family install" "$body" "install goes through require_family"
    assert_contains "require_family uninstall" "$body" "uninstall goes through require_family"
    assert_contains "enable_libvirt" "$body" "install enables libvirt through enable_libvirt"
}

# ---------- libvirt 判活 / 启用 ----------

# 单体 libvirtd 或模块化 virtqemud.socket 任一 active 即可用
@test "t_libvirt_state_any_daemon_active" {
    stub systemctl <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
  "is-active libvirtd")         echo "${ST_LIBVIRTD:-inactive}";         [ "${ST_LIBVIRTD:-inactive}" = active ] ;;
  "is-active virtqemud.socket") echo "${ST_VQ_SOCKET:-inactive}";        [ "${ST_VQ_SOCKET:-inactive}" = active ] ;;
  *) exit 0 ;;
esac
EOF
    run_fn libvirt_state
    assert_eq inactive "$OUT" "nothing running"
    export ST_LIBVIRTD=active
    run_fn libvirt_state
    assert_eq active "$OUT" "monolithic libvirtd"
    export ST_LIBVIRTD=inactive ST_VQ_SOCKET=active
    run_fn libvirt_state
    assert_eq active "$OUT" "modular: socket listening while libvirtd is inactive"
    export ST_VQ_SOCKET=inactive
    run_fn libvirt_state
    assert_eq inactive "$OUT" "both down"
    unset ST_LIBVIRTD ST_VQ_SOCKET
}

# 启用哪一套跟随发行版默认：libvirtd 被包启用 -> 单体；只有模块化 socket 单元 -> 模块化
@test "t_enable_libvirt_follows_distro_default" {
    stub systemctl <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/systemctl.log"
case "$1 $2" in
  "is-enabled libvirtd")              echo "${ST_LIBVIRTD_ENABLED:-disabled}" ;;
  "list-unit-files virtqemud.socket") [ "${ST_VQ_UNIT:-no}" = yes ] && echo "virtqemud.socket enabled enabled" ;;
esac
exit 0
EOF
    local log
    # Ubuntu / RHEL 8-9: 包装完 libvirtd 就是 enabled -> 单体，不碰模块化 socket
    : > "$TMP_DIR/systemctl.log"
    export ST_LIBVIRTD_ENABLED=enabled ST_VQ_UNIT=yes
    run_fn enable_libvirt
    log=$(cat "$TMP_DIR/systemctl.log")
    assert_contains "enable --now libvirtd" "$log" "libvirtd enabled by the package: monolithic"
    assert_eq "" "$(echo "$log" | grep virtqemud | grep -v list-unit-files)" \
        "monolithic host: no modular sockets touched"

    # Fedora: libvirtd 没启用、有模块化单元 -> 模块化，绝不同时启用两套
    : > "$TMP_DIR/systemctl.log"
    export ST_LIBVIRTD_ENABLED=disabled ST_VQ_UNIT=yes
    run_fn enable_libvirt
    log=$(cat "$TMP_DIR/systemctl.log")
    assert_contains "enable --now virtqemud.socket" "$log" "modular host: starts virtqemud.socket"
    assert_contains "enable --now virtnetworkd.socket" "$log" "modular host: starts virtnetworkd.socket"
    assert_eq "" "$(echo "$log" | grep -v is-enabled | grep libvirtd)" \
        "modular host: never enables monolithic libvirtd"

    # 精简安装: 都没启用也没有模块化单元 -> 兜底单体
    : > "$TMP_DIR/systemctl.log"
    export ST_LIBVIRTD_ENABLED=disabled ST_VQ_UNIT=no
    run_fn enable_libvirt
    log=$(cat "$TMP_DIR/systemctl.log")
    assert_contains "enable --now libvirtd" "$log" "nothing enabled anywhere: falls back to libvirtd"
    unset ST_LIBVIRTD_ENABLED ST_VQ_UNIT
}

# ---------- 架构 ----------

@test "t_guest_arch_tag" {
    export FAKE_ARCH=x86_64
    run_fn host_arch
    assert_eq x86_64 "$OUT" "host_arch"
    run_fn guest_arch_tag deb; assert_eq amd64  "$OUT" "x86_64 deb"
    run_fn guest_arch_tag rpm; assert_eq x86_64 "$OUT" "x86_64 rpm"
    export FAKE_ARCH=aarch64
    run_fn guest_arch_tag deb; assert_eq arm64   "$OUT" "aarch64 deb"
    run_fn guest_arch_tag rpm; assert_eq aarch64 "$OUT" "aarch64 rpm"
    export FAKE_ARCH=ppc64le
    run_fn guest_arch_tag deb
    assert_eq "" "$OUT" "ppc64le: no mapping"
    assert_eq 1 "$RC" "ppc64le: rc 1"
    unset FAKE_ARCH
}

# ---------- 云镜像 ----------

@test "t_cloud_img_pair_x86_64" {
    export FAKE_ARCH=x86_64
    run_fn cloud_img_pair ubuntu24.04
    assert_eq "https://mirrors.tuna.tsinghua.edu.cn/ubuntu-cloud-images/noble/current/noble-server-cloudimg-amd64.img https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img" \
        "$OUT" "ubuntu24.04: TUNA + official"
    run_fn cloud_img_pair debian12
    assert_eq "https://mirrors.nju.edu.cn/debian-cdimage/cloud/bookworm/latest/debian-12-generic-amd64.qcow2 https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-amd64.qcow2" \
        "$OUT" "debian12: NJU + official"
    run_fn cloud_img_pair centos9
    assert_eq "https://mirrors.nju.edu.cn/centos-cloud/centos/9-stream/x86_64/images/CentOS-Stream-GenericCloud-9-latest.x86_64.qcow2 https://cloud.centos.org/centos/9-stream/x86_64/images/CentOS-Stream-GenericCloud-9-latest.x86_64.qcow2" \
        "$OUT" "centos9: NJU + official"
    run_fn cloud_img_pair almalinux9
    assert_eq "https://mirrors.aliyun.com/almalinux/9/cloud/x86_64/images/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2 https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/AlmaLinux-9-GenericCloud-latest.x86_64.qcow2" \
        "$OUT" "almalinux9: aliyun + official"
    run_fn cloud_img_pair rocky9
    assert_eq "https://download.rockylinux.org/pub/rocky/9/images/x86_64/Rocky-9-GenericCloud-Base.latest.x86_64.qcow2" \
        "$OUT" "rocky9: official only (no CN mirror)"
    unset FAKE_ARCH
}

@test "t_cloud_img_pair_aarch64" {
    export FAKE_ARCH=aarch64
    run_fn cloud_img_pair ubuntu24.04
    assert_eq "https://mirrors.tuna.tsinghua.edu.cn/ubuntu-cloud-images/noble/current/noble-server-cloudimg-arm64.img https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-arm64.img" \
        "$OUT" "ubuntu24.04 on aarch64"
    run_fn cloud_img_pair debian12
    assert_eq "https://mirrors.nju.edu.cn/debian-cdimage/cloud/bookworm/latest/debian-12-generic-arm64.qcow2 https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-generic-arm64.qcow2" \
        "$OUT" "debian12 on aarch64"
    run_fn cloud_img_pair centos9
    assert_eq "https://mirrors.nju.edu.cn/centos-cloud/centos/9-stream/aarch64/images/CentOS-Stream-GenericCloud-9-latest.aarch64.qcow2 https://cloud.centos.org/centos/9-stream/aarch64/images/CentOS-Stream-GenericCloud-9-latest.aarch64.qcow2" \
        "$OUT" "centos9 on aarch64 (directory and file name both follow the arch)"
    run_fn cloud_img_pair almalinux9
    assert_eq "https://mirrors.aliyun.com/almalinux/9/cloud/aarch64/images/AlmaLinux-9-GenericCloud-latest.aarch64.qcow2 https://repo.almalinux.org/almalinux/9/cloud/aarch64/images/AlmaLinux-9-GenericCloud-latest.aarch64.qcow2" \
        "$OUT" "almalinux9 on aarch64"
    unset FAKE_ARCH
}

# 没有内置镜像的架构明确拒绝，绝不拿别的架构的镜像顶包
@test "t_cloud_img_unsupported_arch_refuses" {
    export FAKE_ARCH=ppc64le
    run_fn cloud_img_pair ubuntu24.04
    assert_eq "" "$OUT" "ppc64le: no image"
    assert_contains "no built-in cloud image" "$ERR" "ppc64le: explains why"
    run_fn resolve_fedora_cloud fedora43
    assert_eq "" "$OUT" "ppc64le: fedora refused before any network call"
    unset FAKE_ARCH
}

# Fedora 的文件名带点版本号，要解析目录；目录段随宿主机架构变
@test "t_fedora_cloud_image_follows_arch" {
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
case "$*" in
  *"aarch64/images/"*) echo '<a href="Fedora-Cloud-Base-Generic-43-1.6.aarch64.qcow2">' ;;
  *)                   echo '<a href="Fedora-Cloud-Base-Generic-43-1.6.x86_64.qcow2">' ;;
esac
EOF
    export FAKE_ARCH=aarch64
    run_fn resolve_fedora_cloud fedora43
    assert_eq "https://mirrors.ustc.edu.cn/fedora/releases/43/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-43-1.6.aarch64.qcow2 https://download.fedoraproject.org/pub/fedora/linux/releases/43/Cloud/aarch64/images/Fedora-Cloud-Base-Generic-43-1.6.aarch64.qcow2" \
        "$OUT" "fedora43 on aarch64: USTC + official"
    grep -q "releases/43/Cloud/aarch64/images/" "$TMP_DIR/curl.log"
    assert_eq 0 $? "fedora: the directory listing was requested for the host arch"
    unset FAKE_ARCH
}

# 代号表里没有的 Ubuntu 版本落官方直链；EOL 的 CentOS 明确拒绝
@test "t_cloud_img_unmapped_versions" {
    export FAKE_ARCH=x86_64
    run_fn cloud_img_pair ubuntu99.04
    assert_eq "https://cloud-images.ubuntu.com/releases/99.04/release/ubuntu-99.04-server-cloudimg-amd64.img https://cloud-images.ubuntu.com/releases/99.04/release/ubuntu-99.04-server-cloudimg-amd64.img" \
        "$OUT" "unmapped ubuntu: official only (cn == official)"
    run_fn cloud_img_pair centos7
    assert_eq "" "$OUT" "centos7: no default image"
    assert_contains "EOL" "$ERR" "centos7: says it is EOL"
    unset FAKE_ARCH
}

# ---------- os-variant ----------

# oslist 末尾的机器可读块: 人读列表筛出哪些行，块里就是哪些短 ID
# （表格取 | 之前，旧格式去掉冒号，4.x 别名格式按逗号拆开）
@test "t_emit_osids_block" {
    run_fn emit_osids $'  almalinux9           | AlmaLinux 9 | 9\n  ubuntu24.04          | Ubuntu 24.04 LTS | 24.04\n  sles15               | SUSE Linux Enterprise Server 15 | 15'
    assert_eq "---OSIDS---
almalinux9
ubuntu24.04
sles15
---END---" "$OUT" "one short id per line between the markers"

    # virt-install 4.x 没装 osinfo-tools 时的输出: "id, 别名, 别名"（真机 91-log 踩过的坑:
    # 旧实现只取行首字段，ubuntu 系列全拖着尾逗号被 GUI 挡掉）
    run_fn emit_osids $'ubuntu-lts-latest, ubuntu-stable-latest, ubuntu26.04, ubunturesolute\nubuntu25.10, ubuntuquesting\nalmalinux10'
    assert_eq "---OSIDS---
ubuntu-lts-latest
ubuntu-stable-latest
ubuntu26.04
ubunturesolute
ubuntu25.10
ubuntuquesting
almalinux10
---END---" "$OUT" "alias lists are split on commas, ids emitted clean"

    run_fn emit_osids ""
    assert_eq "---OSIDS---
---END---" "$OUT" "nothing matched: an empty block, still with both markers"
    assert_eq 0 "$RC" "empty block is not an error"
}

# oslist 的人读列表与末尾的短 ID 块出自同一批行; 三种工具输出都要认
@test "t_oslist_lists_ids_for_machine_and_human" {
    stub osinfo-query <<'EOF'
#!/usr/bin/env bash
cat <<'TBL'
 ---------------------+-----------------------+--------+
  Short ID             | Name                  | Version |
 ---------------------+-----------------------+--------+
  almalinux9           | AlmaLinux 9           | 9      |
  fedora44             | Fedora 44             | 44     |
  msdos6.22            | Microsoft MS-DOS 6.22 | 6.22   |
TBL
EOF
    FAKE_ONLY=1
    FAKE_CMDS="virt-install osinfo-query"
    run_fn do_oslist
    assert_contains "  almalinux9           | AlmaLinux 9           | 9      |" "$OUT" \
        "osinfo-query: human list keeps the table rows"
    assert_contains "---OSIDS---
almalinux9
fedora44
---END---" "$OUT" "osinfo-query: ids come from the same filtered rows"
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c msdos)" \
        "a row outside the common families is in neither list"
    assert_eq 0 "$RC" "exit code"

    # 没有 osinfo-tools: virt-install 4.x 的 --osinfo list，一行一个 id
    stub virt-install <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "--osinfo list")  printf '%s\n' debian12 fedora44 ;;
  *) exit 2 ;;
esac
EOF
    FAKE_CMDS="virt-install"
    run_fn do_oslist
    assert_contains "---OSIDS---
debian12
fedora44
---END---" "$OUT" "virt-install --osinfo list: one id per line"

    # 4.x 的另一种行格式: "id, 别名"（Ubuntu 宿主机上每行都带别名，见 91-log）
    stub virt-install <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "--osinfo list")  printf '%s\n' "almalinux10" "ubuntu-lts-latest, ubuntu-stable-latest, ubuntu26.04" "ubuntu25.10, ubuntuquesting" ;;
  *) exit 2 ;;
esac
EOF
    run_fn do_oslist
    assert_contains "---OSIDS---
almalinux10
ubuntu-lts-latest
ubuntu-stable-latest
ubuntu26.04
ubuntu25.10
ubuntuquesting
---END---" "$OUT" "alias lists: every comma-separated id reaches the block"

    # virt-install 2.x 的 --os-variant list: "id : Name"
    stub virt-install <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "--osinfo list")   exit 2 ;;
  "--os-variant list") printf '%s\n' "ubuntu20.04 : Ubuntu 20.04 LTS" "win10 : Microsoft Windows 10" ;;
  *) exit 2 ;;
esac
EOF
    run_fn do_oslist
    assert_contains "---OSIDS---
ubuntu20.04
win10
---END---" "$OUT" "old --os-variant list: id before the colon"

    # 什么都列不出来: 空块 + 提示，不报错
    stub virt-install <<'EOF'
#!/usr/bin/env bash
exit 2
EOF
    FAKE_CMDS="virt-install"
    run_fn do_oslist
    assert_contains "could not list variants" "$OUT" "explains why the list is empty"
    assert_contains "---OSIDS---
---END---" "$OUT" "no list: empty block"
    assert_eq 0 "$RC" "exit code"
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# ---------- inventory：机器可读的虚拟机清单 ----------

# 人读的字节数: 1024 进制，满 10 不带小数
@test "t_human_size" {
    local c
    for c in "0 0B" "1023 1023B" "1024 1.0K" "365076220 348M" "2147483648 2.0G" "10737418240 10G" "1099511627776 1.0T"; do
        run_fn human_size "${c%% *}"
        assert_eq "${c##* }" "$OUT" "human_size ${c%% *}"
    done
}

# 网桥靠 sysfs 直读: 有 bridge 子目录的才是网桥; 目录不存在时输出空且不报错
@test "t_host_bridges" {
    local net="$TMP_DIR/net"
    mkdir -p "$net/br0/bridge" "$net/ens18" "$net/virbr0/bridge"
    SYSFS_NET="$net" run_fn host_bridges
    assert_eq "br0
virbr0" "$OUT" "only interfaces with a bridge subdir"
    assert_eq 0 "$RC" "exit code"

    SYSFS_NET="$TMP_DIR/no-such-dir" run_fn host_bridges
    assert_eq "" "$OUT" "sysfs unreadable: empty"
    assert_eq 0 "$RC" "sysfs unreadable: still exit 0"
}

# 磁盘占用问 libvirt: file 类型的硬盘都算，cdrom 不算; domblklist 答不上来时退回默认目录的同名文件
@test "t_vm_disk_usage" {
    export STAT_SIZES="/pool/vm1.qcow2=2147483648 /pool/vm1-data.qcow2=524288000 $VM_DIR/vm2.qcow2=365076220"
    run_fn vm_disk_usage vm1
    assert_eq "2.5G" "$OUT" "two data disks are summed"

    # vm2 的 domblklist 失败: 退回默认目录的同名文件
    run_fn vm_disk_usage vm2
    assert_eq "348M" "$OUT" "domblklist failed: falls back to <VM_DIR>/<name>.qcow2"

    run_fn vm_disk_usage vm3
    assert_eq "" "$OUT" "no disk anywhere: empty (caller shows N/A)"
    assert_eq 0 "$RC" "missing disk is not an error"

    export VIRSH_NO_BLKLIST=1
    run_fn vm_disk_usage vm1
    assert_eq "" "$OUT" "libvirt busy and no file in the default dir: empty"
    run_fn vm_disk_usage vm2
    assert_eq "348M" "$OUT" "libvirt busy: default-dir file still works"
    unset VIRSH_NO_BLKLIST STAT_SIZES
}

# 整份清单的契约: 三段标记 + 收尾标记; 取不到的东西降级成空值而不是让整份清单失败
@test "t_inventory_contract" {
    # 单独一个 sysfs 目录: host_bridges 的用例在同名目录里留了 virbr0
    local net="$TMP_DIR/net-inventory"
    mkdir -p "$net/br0/bridge" "$net/ens18"
    export STAT_SIZES="/pool/vm1.qcow2=2147483648 /pool/vm1-data.qcow2=524288000"
    SYSFS_NET="$net" run_fn do_inventory
    assert_eq "---VMINV---
vm1|running|192.168.122.10/24|52:54:00:aa:bb:01|2.5G
vm2|shut off|||N/A
---STORAGE---
/dev/sda1       100G   40G   60G  40% /
---BRIDGES---
br0
---END---" "$OUT" "name|state|ip|mac|disk per VM, then storage, bridges and the end marker"
    assert_eq "" "$ERR" "healthy host: no warnings"
    assert_eq 0 "$RC" "exit code"

    # libvirt 没起来: 清单为空但三段标记齐全——GUI 据此"保留上次数据"而不是把 VM 清空
    export VIRSH_LIST_FAIL=1
    SYSFS_NET="$net" run_fn do_inventory
    assert_eq "---VMINV---
---STORAGE---
/dev/sda1       100G   40G   60G  40% /
---BRIDGES---
br0
---END---" "$OUT" "virsh failing: empty VM section, other sections intact"
    assert_contains "'virsh list' failed" "$ERR" "the warning goes to stderr, outside the sections"
    assert_eq 0 "$RC" "virsh failing is still not a script failure"
    unset VIRSH_LIST_FAIL

    # 这台机器根本没装 KVM: 同样是空清单 + 一句说明
    FAKE_ONLY=1
    FAKE_CMDS=""
    SYSFS_NET="$net" run_fn do_inventory
    assert_eq "" "$(printf '%s\n' "$OUT" | sed -n "/^---VMINV---$/,/^---STORAGE---$/{/^---/!p}")" \
        "no virsh: VM section is empty"
    assert_contains "virsh not found" "$ERR" "no virsh: says so"
    assert_eq 0 "$RC" "no virsh: exit code"
    FAKE_ONLY=""
    FAKE_CMDS=""
    unset STAT_SIZES
}

@test "t_osvar_known" {
    stub virt-install <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "--osinfo list") printf '%s\n' ubuntu24.04 debian12 generic ;;
  *) echo "unknown flag" >&2; exit 2 ;;
esac
EOF
    FAKE_ONLY=1
    FAKE_CMDS="virt-install"
    run_fn osvar_known ubuntu24.04; assert_eq 0 "$RC" "listed variant: known"
    run_fn osvar_known ubuntu99.04; assert_eq 1 "$RC" "unlisted variant: unknown"

    # 什么都查不到（没装 osinfo-tools，virt-install 又老到不认 --osinfo/--os-variant）:
    # 必须回答"说不准"而不是"不认识"，否则会把合法的 os-variant 误改成 generic
    stub virt-install <<'EOF'
#!/usr/bin/env bash
exit 2
EOF
    FAKE_CMDS=""
    run_fn osvar_known ubuntu24.04
    assert_eq 2 "$RC" "no way to list variants: cannot tell (caller must not touch os-variant)"
    FAKE_ONLY=""
}

# osinfo-query 的表格、--osinfo list、旧的 --os-variant list 三种输出都要解析
@test "t_osvar_known_parses_three_formats" {
    stub virt-install <<'EOF'
#!/usr/bin/env bash
echo "ubuntu20.04 : Ubuntu 20.04 LTS"
echo "generic     : Generic OS"
EOF
    stub osinfo-query <<'EOF'
#!/usr/bin/env bash
echo " ---------------------+ "
echo "  Short ID             | "
echo " ---------------------+ "
echo "  almalinux9           | "
echo "  generic              | "
EOF
    FAKE_ONLY=1
    FAKE_CMDS="virt-install"
    run_fn osvar_known ubuntu20.04;    assert_eq 0 "$RC" "--os-variant list format"
    run_fn osvar_known generic;        assert_eq 0 "$RC" "generic is always a valid fallback"
    FAKE_CMDS="osinfo-query"
    run_fn osvar_known almalinux9;     assert_eq 0 "$RC" "osinfo-query table format"
    run_fn osvar_known almalinux;      assert_eq 1 "$RC" "must match the whole short-id"
    run_fn osvar_known "almalinux9 |"; assert_eq 1 "$RC" "table decoration is not part of the id"
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# virt-install 4.x 没装 osinfo-tools 时 --osinfo list 每行是 "id, 别名"（91-log 真机）:
# 旧实现只取行首字段，ubuntu24.04 拖着尾逗号被误判 unknown，白回落 generic
@test "t_osvar_known_parses_virt_install_comma_aliases" {
    stub virt-install <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "--osinfo list")
    printf '%s\n' "ubuntu-lts-latest, ubuntu-stable-latest, ubuntu26.04, ubunturesolute" \
                  "ubuntu24.04, ubuntunoble" "almalinux10" ;;
  *) exit 2 ;;
esac
EOF
    FAKE_ONLY=1
    FAKE_CMDS="virt-install"
    run_fn osvar_known ubuntu24.04;      assert_eq 0 "$RC" "id before comma is known"
    run_fn osvar_known ubuntunoble;      assert_eq 0 "$RC" "alias after comma is known (valid -o value)"
    run_fn osvar_known ubuntu-lts-latest; assert_eq 0 "$RC" "first token in an alias list is known"
    run_fn osvar_known "ubuntu24.04,";   assert_eq 1 "$RC" "trailing comma is not part of the id"
    run_fn osvar_known ubuntu99.04;      assert_eq 1 "$RC" "unlisted variant is still unknown"
# 空值用于恢复 command -v 假查询表默认行为
# shellcheck disable=SC2034
    FAKE_ONLY=""
# 空值用于恢复 command -v 假查询表默认行为
# shellcheck disable=SC2034
    FAKE_CMDS=""
}

# 大镜像下载期间必须有心跳输出: 全程静默会被 GUI 的"无输出超时"（默认 180s）误杀；
# 且必须 --continue 续传、心跳带百分比与速度、失败保留 .part 供重跑续传
@test "t_wget_quiet_progress_heartbeat" {
    # 本用例心跳依赖真实时间间隔：恢复 sleep（全局桩是 no-op），wget 桩直接调 /bin/sleep
    stub sleep <<'EOF'
#!/usr/bin/env bash
exec /bin/sleep "$@"
EOF
    stub wget <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TMP_DIR/wget-calls.log"
out=""
while [ $# -gt 0 ]; do
    case "$1" in
        -O) out=$2; shift 2 ;;
        *)  shift ;;
    esac
done
printf 'partial' > "$out"
printf ' 100K .......... 50%% 1.0M 1s\r' >&2
/bin/sleep 0.5
[ -z "${WGET_FAIL:-}" ] || exit 2
printf 'complete' > "$out"
EOF
    export KVM_DOWNLOAD_HEARTBEAT_SECS=0.1
    export STAT_SIZES="$TMP_DIR/dl.img=7 $TMP_DIR/dl-part.img=7"
    unset WGET_FAIL
    run_fn wget_quiet_progress https://cloud-images.ubuntu.com/x.img "$TMP_DIR/dl.img"
    assert_eq 0 "$RC" "successful download exits 0"
    assert_contains "[info] downloading cloud image..." "$OUT" "start line still printed"
    assert_contains "[info] still downloading... 7B so far (50%, 7B/s)" "$OUT" \
        "heartbeat shows size, percent and speed and keeps the GUI watchdog alive"
    assert_contains "[ok] download complete: dl.img" "$OUT" "completion line"
    assert_eq "complete" "$(cat "$TMP_DIR/dl.img")" "output file holds the downloaded content"
    assert_contains "--continue" "$(cat "$TMP_DIR/wget-calls.log")" "download passes --continue for resume"

    export WGET_FAIL=1
    run_fn wget_quiet_progress https://cloud-images.ubuntu.com/x.img "$TMP_DIR/dl-part.img"
    assert_eq 1 "$RC" "failed download exits 1"
    assert_contains "download failed" "$ERR" "failure names the URL"
    assert_contains "partial kept" "$ERR" "failure says partial is kept for resume"
    assert_eq "partial" "$(cat "$TMP_DIR/dl-part.img" 2>/dev/null || echo absent)" \
        "failed download keeps the partial file for resume"
    unset WGET_FAIL KVM_DOWNLOAD_HEARTBEAT_SECS STAT_SIZES
}

# 国内镜像路线探测: 先直连，直连不通且有代理环境变量时再走代理
# （纯代理内网没有直接出口，旧实现只试直连 → 永远落慢的官方源）
_route_test() {
    probe_url_route "$1"
    local rc=$?
    echo "rc=$rc route=${URL_FETCH_ROUTE:-}"
    return 0
}
_use_route() {
    URL_FETCH_ROUTE=$1
    shift
    wget_for_url "$1" -q
}
@test "t_probe_url_route_direct_then_proxy" {
    stub wget <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TMP_DIR/wget-calls.log"
has_noproxy=0
for a in "$@"; do [ "$a" = "--no-proxy" ] && has_noproxy=1; done
if [ "$has_noproxy" = 1 ]; then
    [ -n "${WGET_DIRECT_OK:-}" ] || exit 1
else
    [ -n "${WGET_PROXY_OK:-}" ] && [ -n "${http_proxy:-}" ] || exit 1
fi
exit 0
EOF
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    # 路线判定本身不依赖 /etc/environment（文件代理兜底在 t_route_and_fetch_use_file_proxy 里测）
    export KVM_ENV_PROXY_FILE="$TMP_DIR/no-env-file"
    local cn="https://mirrors.tuna.tsinghua.edu.cn/ubuntu-cloud-images/noble/current/noble-server-cloudimg-amd64.img"

    # 1) 有直连出口: 直连成功，不走代理
    export WGET_DIRECT_OK=1
    unset WGET_PROXY_OK
    run_fn _route_test "$cn"
    assert_eq "rc=0 route=direct" "$OUT" "direct reachable: direct route wins"

    # 2) 纯代理内网: 直连失败、会话有代理环境变量 → 退到代理路线
    unset WGET_DIRECT_OK
    export WGET_PROXY_OK=1 http_proxy=http://192.168.40.198:8888
    : > "$TMP_DIR/wget-calls.log"
    run_fn _route_test "$cn"
    assert_eq "rc=0 route=proxy" "$OUT" "direct fail + proxy env: proxy route"
    assert_eq 2 "$(wc -l < "$TMP_DIR/wget-calls.log" | tr -d ' ')" "tries direct first, then proxy"
    assert_eq 1 "$(sed -n 1p "$TMP_DIR/wget-calls.log" | grep -c -- '--no-proxy')" "first probe is direct"
    assert_eq 0 "$(sed -n 2p "$TMP_DIR/wget-calls.log" | grep -c -- '--no-proxy')" "second probe goes via proxy"

    # 3) 没有代理环境变量: 只试直连一次，不重复直连
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    : > "$TMP_DIR/wget-calls.log"
    run_fn _route_test "$cn"
    assert_eq "rc=1 route=" "$OUT" "unreachable without proxy: reports failure"
    assert_eq 1 "$(wc -l < "$TMP_DIR/wget-calls.log" | tr -d ' ')" "no proxy env: direct probe only"

    # 4) 官方源: 走环境默认，不强制 --no-proxy
    export WGET_PROXY_OK=1 http_proxy=http://192.168.40.198:8888
    run_fn _route_test "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img"
    assert_eq "rc=0 route=env" "$OUT" "official URL: environment default route"

    # 5) 下载器遵守探测出来的路线
    : > "$TMP_DIR/wget-calls.log"
    run_fn _use_route proxy "$cn"
    assert_eq 0 "$(grep -c -- '--no-proxy' "$TMP_DIR/wget-calls.log")" "proxy route drops --no-proxy"
    : > "$TMP_DIR/wget-calls.log"
    run_fn _use_route direct "$cn"
    assert_eq 1 "$(grep -c -- '--no-proxy' "$TMP_DIR/wget-calls.log")" "direct route forces --no-proxy"

    unset WGET_DIRECT_OK WGET_PROXY_OK http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    unset KVM_ENV_PROXY_FILE
}

# 会话没有代理变量（GUI 旧会话快照，apply 之后不刷新）但 /etc/environment 有时：
# 路线探测与下载器都要现读文件注入代理——wget 认的是进程环境
@test "t_route_and_fetch_use_file_proxy" {
    printf 'http_proxy="http://puser:secret@192.168.40.198:8888"\nhttps_proxy="http://puser:secret@192.168.40.198:8888"\n' \
        > "$TMP_DIR/environment"
    export KVM_ENV_PROXY_FILE="$TMP_DIR/environment"
    export WGET_PROXY_OK=1
    unset http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY
    stub wget <<'EOF'
#!/usr/bin/env bash
has_noproxy=0
for a in "$@"; do [ "$a" = "--no-proxy" ] && has_noproxy=1; done
printf 'noproxy=%s https_proxy=[%s]\n' "$has_noproxy" "${https_proxy:-none}" >> "$TMP_DIR/wget-calls.log"
if [ "$has_noproxy" = 1 ]; then
    [ -n "${WGET_DIRECT_OK:-}" ] || exit 1
fi
# 模拟"无直连出口"的机器：走代理路线的 wget 只有真拿到代理变量才算成功
# （旧会话快照里没有代理变量 → 环境默认路由必失败，逼出文件代理兜底）
[ -n "${https_proxy:-}" ] || exit 1
EOF
    local cn="https://mirrors.tuna.tsinghua.edu.cn/ubuntu-cloud-images/noble/current/noble-server-cloudimg-amd64.img"

    # 探测：国内源直连失败 → 会话无代理变量 → 现读 /etc/environment 走代理
    run_fn _route_test "$cn"
    assert_eq "rc=0 route=proxy" "$OUT" "file-only proxy: proxy route detected"
    assert_contains "https_proxy=[http://puser:secret@192.168.40.198:8888]" "$(cat "$TMP_DIR/wget-calls.log")" \
        "wget 收到的代理来自文件（引号已剥）"

    # 下载器按 proxy 路线执行时同样注入
    : > "$TMP_DIR/wget-calls.log"
    run_fn _use_route proxy "$cn"
    assert_contains "https_proxy=[http://puser:secret@192.168.40.198:8888]" "$(cat "$TMP_DIR/wget-calls.log")" \
        "wget_for_url proxy 路线同样注入文件代理"

    # 官方源默认路线：会话无代理变量时也走文件代理兜底
    : > "$TMP_DIR/wget-calls.log"
    run_fn _route_test "https://cloud-images.ubuntu.com/releases/24.04/release/ubuntu-24.04-server-cloudimg-amd64.img"
    assert_eq "rc=0 route=proxy" "$OUT" "official URL: falls back to file proxy"
    unset KVM_ENV_PROXY_FILE
}

# ---------- 桥接 ----------

# Fedora/Rocky/Alma 默认是 DHCP 连接: 没有可平移的静态地址时沿用 DHCP，不再直接失败。
# 测试里 stdin 不是终端，函数会停在交互确认那一步——这里只验证走到那一步之前的分支选择。
@test "t_bridge_nmcli_accepts_dhcp_connection" {
    stub nmcli <<'EOF'
#!/usr/bin/env bash
case "$*" in
  "-t -f NAME,DEVICE con show --active") echo "ens3:ens3" ;;
  "-g ipv4.addresses con show ens3")     echo "" ;;
  "-g ipv4.gateway con show ens3")       echo "" ;;
  "-g ipv4.dns con show ens3")           echo "" ;;
  "-g ipv4.method con show ens3")        echo "${NM_METHOD:-auto}" ;;
esac
EOF
    run_fn _bridge_nmcli ens3 br0
    assert_contains "WARNING: ens3 uses DHCP (ipv4.method=auto)" "$OUT" \
        "DHCP connection: keeps going and says so"
    assert_contains "Non-interactive" "$ERR" "stops at the interactive confirmation"

    export NM_METHOD=manual
    run_fn _bridge_nmcli ens3 br0
    assert_contains "could not read IP address of ens3 via nmcli (ipv4.method='manual')" "$ERR" \
        "no address and not DHCP: still refuses, naming the method"
    unset NM_METHOD
}

# ---------- 密钥走 stdin、结果走结果块 ----------

# 非交互: 只认带前缀的那一行。前面的 sudo 密码行读出来就丢——sudo 凭据在缓存期时
# 它不会被读走，"读第一行当密码"会把 sudo 密码误当成 VM 密码
@test "t_secret_from_stdin_only_takes_prefixed_line" {
    local out rc
    rc=0
    out=$(printf '%s\n' 'SudoPass123' '__SECRET__vmpass=VmPass456' | secret_from_stdin vmpass) || rc=$?
    assert_eq 0 "$rc" "prefixed line after a sudo password line: exit code"
    assert_eq "VmPass456" "$out" "takes the prefixed line, never the sudo password line"

    out=$(printf '%s\n' '__SECRET__vmpass=pa=ss' | secret_from_stdin vmpass) || rc=$?
    assert_eq "pa=ss" "$out" "value may contain '='"

    rc=0
    out=$(printf '%s\n' '__SECRET__other=x' | secret_from_stdin vmpass) || rc=$?
    assert_eq 1 "$rc" "another key's line does not match"

    rc=0
    out=$(printf '%s\n' 'just-a-line' | secret_from_stdin vmpass) || rc=$?
    assert_eq 1 "$rc" "no prefixed line before EOF: exit code"
    assert_eq "" "$out" "no prefixed line before EOF: nothing is taken"

    rc=0
    out=$(secret_from_stdin vmpass </dev/null) || rc=$?
    assert_eq 1 "$rc" "empty stdin: exit code"
}

@test "t_emit_result_block" {
    run_fn emit_result "vm_name=vm1" "vm_user=dev" "vm_pass=p@ss"
    assert_eq "---RESULT-BEGIN---
vm_name=vm1
vm_user=dev
vm_pass=p@ss
---RESULT-END---" "$OUT" "key=value lines between the two markers"
}

# ---------- 改网络的"确认或回滚"兜底 ----------

# 文本里某个片段第一次出现的位置（找不到返回 -1）
index_of() { # $1=文本 $2=片段
    local before="${1%%"$2"*}"
    [ "$before" = "$1" ] && { echo -1; return; }
    echo "${#before}"
}

# 兜底开关只认 1: 未指定时 NET_GUARD 是 -1，(( NET_GUARD )) 会把它当成真
@test "t_net_guard_on_only_when_enabled" {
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

# 窗口有下限；非交互且未指定时兜底关着（交互终端的默认开启只能上真机验）
@test "t_net_guard_resolve_default" {
    NET_GUARD=-1 NET_GUARD_SECS=180
    run_fn net_guard_resolve_default </dev/null
    assert_eq 0 "$RC" "unspecified, non-interactive: accepted"
    NET_GUARD=1 NET_GUARD_SECS=5
    run_fn net_guard_resolve_default
    assert_eq 1 "$RC" "--rollback 5: rejected"
    assert_contains "at least 10 seconds" "$ERR" "says what the minimum is"
# 被测兜底原语读取的全局变量
# shellcheck disable=SC2034
    NET_GUARD=-1 NET_GUARD_SECS=180
}

# nmcli 桥接的还原脚本: 逆着变更的每一步；按连接操作，不碰配置文件
@test "t_bridge_nmcli_restore_body_reverses_the_change" {
    run_fn _bridge_nmcli_restore_body ens3 br0 UUID-OLD
    assert_contains 'nmcli connection down "br0"' "$OUT" "takes the bridge down first"
    assert_contains 'nmcli connection delete "br0"' "$OUT" "deletes the bridge connection"
    assert_contains 'nmcli connection delete "br0-port-ens3"' "$OUT" "deletes the port connection"
    assert_contains 'nmcli connection modify uuid "UUID-OLD" connection.autoconnect yes' "$OUT" \
        "the original connection auto-connects again"
    assert_contains 'nmcli connection up uuid "UUID-OLD" ifname "ens3"' "$OUT" "the original connection is re-activated"
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c '/etc/NetworkManager')" \
        "does not touch NM's config files (they may be keyfile or ifcfg)"
}

@test "t_bridge_netplan_restore_body" {
    BACKUP_DIR=/var/backups/kvm-config/T
    run_fn _bridge_netplan_restore_body
    assert_contains "rm -f /etc/netplan/*.yaml" "$OUT" "drops what the change wrote"
    assert_contains 'cp -a "/var/backups/kvm-config/T"/*.yaml /etc/netplan/' "$OUT" "puts the moved files back"
    assert_contains "netplan apply" "$OUT" "reloads"
}

# 撤销桥接的还原脚本: 网桥连接马上要被删，按原样重建（静态与 DHCP 两种建法都要能还原）
@test "t_unbridge_nmcli_restore_body_rebuilds_the_bridge" {
    run_fn _unbridge_nmcli_restore_body br0 br0-port-ens3 ens3 UUID-OLD \
        'ipv4.method manual ipv4.addresses "192.168.1.10/24" ipv4.gateway "192.168.1.1" ipv4.dns "223.5.5.5"'
    assert_contains 'nmcli connection add type bridge con-name "br0" ifname "br0" \' "$OUT" "re-creates the bridge"
    assert_contains 'ipv4.method manual ipv4.addresses "192.168.1.10/24" ipv4.gateway "192.168.1.1" ipv4.dns "223.5.5.5" connection.autoconnect yes' \
        "$OUT" "with the bridge's static IPv4 settings"
    assert_contains 'nmcli connection add type bridge-slave con-name "br0-port-ens3" ifname "ens3" master "br0" \' \
        "$OUT" "re-creates the port"
    assert_contains 'nmcli connection modify uuid "UUID-OLD" connection.autoconnect no' "$OUT" "the NIC connection steps back"
    assert_contains 'nmcli connection up "br0"' "$OUT" "brings the bridge up"

    run_fn _unbridge_nmcli_restore_body br0 br0-port-ens3 ens3 UUID-OLD 'ipv4.method auto ipv4.dns ""'
    assert_contains 'ipv4.method auto ipv4.dns "" connection.autoconnect yes' "$OUT" "a DHCP bridge is rebuilt as DHCP"
}

@test "t_unbridge_netplan_restore_body" {
# 被测还原脚本读取的全局变量
# shellcheck disable=SC2034
    BACKUP_DIR=/var/backups/kvm-config/T
    run_fn _unbridge_netplan_restore_body
    assert_contains "rm -f /etc/netplan/99-static-ip.yaml" "$OUT" "drops what the change wrote"
    assert_contains 'cp -a "/var/backups/kvm-config/T/99-kvm-bridge.yaml" /etc/netplan/' "$OUT" "puts the bridge config back"
    assert_contains "netplan apply" "$OUT" "reloads"
}

# 接入顺序: 备份 → 登记回滚 → 变更（独立子进程）→ 等确认；兜底关着时直接变更
@test "t_bridge_and_unbridge_wire_the_guard_in_order" {
    local b ib ia order_ok
    b=$(declare -f _bridge_nmcli)
    assert_contains "net_guard_arm" "$b" "nmcli bridge: arms the rollback"
    assert_eq 1 "$(printf '%s\n' "$b" | grep -c 'net_guard_apply _bridge_nmcli_apply')" \
        "nmcli bridge: the change runs detached, once"
    assert_contains "net_guard_finish" "$b" "nmcli bridge: waits for the confirmation"
    # 备份必须在变更之前（v1.17 以前是改完才拷，备份到的是新配置，回滚时用不上）
    ib=$(index_of "$b" "system-connections")
    ia=$(index_of "$b" "net_guard_apply")
    order_ok=1
    if [ "$ib" -ge 0 ] && [ "$ia" -ge 0 ] && [ "$ib" -lt "$ia" ]; then
        order_ok=0
    fi
    assert_eq 0 "$order_ok" "nmcli bridge: the backup is taken before the change"
    assert_eq 0 "$(declare -f _bridge_nmcli_apply | grep -c system-connections)" \
        "nmcli bridge: nothing is backed up after the change"
    assert_contains "_bridge_nmcli_apply \"\$iface\"" "${b#*net_guard_apply _bridge_nmcli_apply}" \
        "nmcli bridge: without the guard the change runs directly"

    b=$(declare -f _bridge_netplan)
    assert_eq 1 "$(printf '%s\n' "$b" | grep -c 'net_guard_apply _bridge_netplan_apply')" \
        "netplan bridge: the change runs detached, once"
    assert_contains "net_guard_finish" "$b" "netplan bridge: waits for the confirmation"

    b=$(declare -f do_unbridge)
    assert_eq 2 "$(printf '%s\n' "$b" | grep -c 'net_guard_apply _unbridge_')" \
        "unbridge: both backends (nmcli, netplan) run their change detached"
    assert_eq 2 "$(printf '%s\n' "$b" | grep -c 'net_guard_finish')" "unbridge: both backends wait for the confirmation"

    local fn
    for fn in _bridge_netplan_apply _unbridge_netplan_apply; do
        b=$(declare -f "$fn")
        assert_contains "netplan apply" "$b" "$fn: applies"
        assert_eq 0 "$(printf '%s\n' "$b" | grep -c 'netplan try')" "$fn: no more netplan try"
    done
    for fn in do_bridge do_unbridge; do
        b=$(declare -f "$fn")
        assert_contains "--rollback)" "$b" "$fn: accepts --rollback"
        assert_contains "--no-rollback)" "$b" "$fn: accepts --no-rollback"
        assert_contains "net_guard_resolve_default" "$b" "$fn: resolves the default"
    done
    # 变更做到一半失败: ERR 处理里立即回滚
    assert_contains "net_rollback_cmd" "$(declare -f on_error)" "a half-applied change is rolled back at once"
}

# ---------- 杂项 ----------

# 版本号抽不出来的 os-variant 不拼畸形 URL
@test "t_cloud_img_versionless_variant_refuses" {
    export FAKE_ARCH=x86_64
    run_fn cloud_img_pair almalinux
    assert_eq "" "$OUT" "almalinux without a release: no URL"
    assert_contains "cannot tell the AlmaLinux release" "$ERR" "almalinux: explains"
    run_fn cloud_img_pair rocky
    assert_eq "" "$OUT" "rocky without a release: no URL"
    unset FAKE_ARCH
}

@test "t_ip_helpers_roundtrip" {
    run_fn int2ip "$(ip2int 10.1.2.3)"
    assert_eq "10.1.2.3" "$OUT" "ip2int/int2ip roundtrip"
}

# 换源后仍复用已下载的缓存: Ubuntu 国内源与官方源文件名不同
# （noble-server-cloudimg-amd64.img vs ubuntu-24.04-server-cloudimg-amd64.img），
# 缓存按 URL basename 命名，旧实现只认当前 URL 名字 → 换源后必然重下 580MB
@test "t_cached_cloud_image_for_finds_cache_across_mirror_and_official" {
    export FAKE_ARCH=x86_64
    rm -rf "$VM_DIR"; mkdir -p "$VM_DIR"
    run_fn cached_cloud_image_for ubuntu24.04
    assert_eq "" "$OUT" "empty cache dir: no cache"

    printf 'img' > "$VM_DIR/.cache-ubuntu-24.04-server-cloudimg-amd64.img"
    run_fn cached_cloud_image_for ubuntu24.04
    assert_eq "$VM_DIR/.cache-ubuntu-24.04-server-cloudimg-amd64.img" "$OUT" \
        "official-URL cache is found even when the CN mirror is the default source"

    rm -f "$VM_DIR/.cache-ubuntu-24.04-server-cloudimg-amd64.img"
    printf 'img' > "$VM_DIR/.cache-noble-server-cloudimg-amd64.img"
    run_fn cached_cloud_image_for ubuntu24.04
    assert_eq "$VM_DIR/.cache-noble-server-cloudimg-amd64.img" "$OUT" \
        "mirror-URL cache is found"

    # 别的版本/架构不能顶包
    rm -f "$VM_DIR/.cache-noble-server-cloudimg-amd64.img"
    printf 'img' > "$VM_DIR/.cache-jammy-server-cloudimg-amd64.img"
    printf 'img' > "$VM_DIR/.cache-noble-server-cloudimg-arm64.img"
    run_fn cached_cloud_image_for ubuntu24.04
    assert_eq "" "$OUT" "cache for another Ubuntu release or arch is not reused"

    # 0 字节的残留不算命中（下载到一半/失败）
    : > "$VM_DIR/.cache-ubuntu-24.04-server-cloudimg-amd64.img"
    run_fn cached_cloud_image_for ubuntu24.04
    assert_eq "" "$OUT" "empty cache file is ignored"

    rm -rf "$VM_DIR"; mkdir -p "$VM_DIR"
    unset FAKE_ARCH
}

# ---------- reboot：宿主机侧 virsh reboot ----------

@test "t_reboot_requires_name_and_running_vm" {
    stub virsh <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/virsh.log"
case "$1 $2" in
  "dominfo vm1"|"dominfo vm2") exit 0 ;;
  "domstate vm1") echo running ;;
  "domstate vm2") echo "shut off" ;;
  *) exit 1 ;;
esac
EOF
    run_fn do_reboot
    assert_eq 1 "$RC" "缺 VM 名报错"
    assert_contains "usage: reboot <name>" "$ERR" "给出用法"

    : > "$TMP_DIR/virsh.log"
    run_fn do_reboot vm2
    assert_eq 1 "$RC" "关机 VM 拒绝重启"
    assert_contains "is not running" "$ERR" "说明未运行"
    assert_eq 0 "$(grep -c '^reboot' "$TMP_DIR/virsh.log")" "未调用 virsh reboot"
}

@test "t_reboot_calls_virsh_reboot_on_running_vm" {
    stub virsh <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/virsh.log"
case "$1 $2" in
  "dominfo vm1") exit 0 ;;
  "domstate vm1") echo running ;;
  "reboot vm1") echo "Domain vm1 is being rebooted"; exit 0 ;;
  *) exit 1 ;;
esac
EOF
    run_fn do_reboot vm1
    assert_eq 0 "$RC" "rc 0"
    assert_eq 1 "$(grep -c '^reboot vm1$' "$TMP_DIR/virsh.log")" "调用 virsh reboot vm1"
    assert_contains "[ok] reboot requested for vm1" "$OUT" "输出成功提示"
}

# ---------- resize：调整内存/CPU（仅关机）与磁盘（只扩不缩） ----------

# resize 共用桩：vm1 运行中、vm2 已关机（内存 2G / vcpu 2 / 盘 20G，文件在 $TMP_DIR 下）。
# 桩有状态：setmem/setvcpu/qemu-img resize 写标记文件，dumpxml/qemu-img info 随之反映新值——
# 幂等重跑的断言才成立。virsh 与 qemu-img 的调用全记进 $TMP_DIR/virsh.log / qemu-img.log
_resize_stubs() {
    : > "$TMP_DIR/vm1.qcow2"
    : > "$TMP_DIR/vm2.qcow2"
    stub virsh <<EOF
#!/usr/bin/env bash
echo "\$*" >> "\$TMP_DIR/virsh.log"
mem=2097152; vcpu=2
[ -f "\$TMP_DIR/resized-mem" ] && mem=4194304
[ -f "\$TMP_DIR/resized-vcpu" ] && vcpu=4
case "\$1 \$2" in
  "dominfo vm1"|"dominfo vm2") exit 0 ;;
  "domstate vm1") echo running ;;
  "domstate vm2") echo "shut off" ;;
  "dumpxml vm1"|"dumpxml vm2")
    cat <<XML
<domain type='kvm'>
  <memory unit='KiB'>\$mem</memory>
  <vcpu placement='static'>\$vcpu</vcpu>
  <devices>
    <disk type='file' device='disk'>
      <source file='\$TMP_DIR/vm2.qcow2'/>
    </disk>
  </devices>
</domain>
XML
    ;;
  "domblklist vm1")
    printf ' Type    Device   Target   Source\n ---------------------------------------------\n file    disk     vda      %s/vm1.qcow2\n' "\$TMP_DIR" ;;
  setmem\\ *)
    [ -n "\${VIRSH_SET_FAIL:-}" ] && exit 1
    touch "\$TMP_DIR/resized-mem"
    exit 0 ;;
  setvcpu\\ *)
    [ -n "\${VIRSH_SET_FAIL:-}" ] && exit 1
    touch "\$TMP_DIR/resized-vcpu"
    exit 0 ;;
  blockresize\\ *)
    [ -n "\${VIRSH_SET_FAIL:-}" ] && exit 1
    touch "\$TMP_DIR/resized-disk"
    exit 0 ;;
  *) exit 1 ;;
esac
EOF
    stub qemu-img <<EOF
#!/usr/bin/env bash
echo "\$*" >> "\$TMP_DIR/qemu-img.log"
disk_g=20
[ -f "\$TMP_DIR/resized-disk" ] && disk_g=40
case "\$1 \$2" in
  "info "*) printf 'image: vm.qcow2\nfile format: qcow2\nvirtual size: %d GiB (%d bytes)\ndisk size: 2.1G\n' "\$disk_g" "\$(( disk_g * 1024 * 1024 * 1024 ))" ;;
  resize*)
    [ -n "\${QEMU_RESIZE_FAIL:-}" ] && exit 1
    touch "\$TMP_DIR/resized-disk"
    exit 0 ;;
  *) exit 1 ;;
esac
EOF
}

@test "t_resize_usage_and_nothing_todo" {
    _resize_stubs
    run_fn do_resize
    assert_eq 1 "$RC" "缺 VM 名报错"
    assert_contains "usage: resize <name>" "$ERR" "给出用法"

    run_fn do_resize vm2
    assert_eq 1 "$RC" "一项规格都不给报错"
    assert_contains "nothing to resize" "$ERR" "说明要给 -m/-c/--disk"

    run_fn do_resize vm9 -m 4096
    assert_eq 1 "$RC" "不存在的 VM 报错"
    assert_contains "VM not found: vm9" "$ERR" "说明 VM 不存在"
}

@test "t_resize_mem_vcpu_refused_when_running" {
    _resize_stubs
    run_fn do_resize vm1 -m 4096
    assert_eq 1 "$RC" "运行中拒改内存"
    assert_contains "needs the VM shut off" "$ERR" "说明要先关机"
    assert_contains "stop vm1" "$ERR" "指路优雅关机"
    assert_eq 0 "$(grep -c '^setmem' "$TMP_DIR/virsh.log")" "未调用 setmem"

    run_fn do_resize vm1 -c 4
    assert_eq 1 "$RC" "运行中拒改 vcpu"
    assert_contains "needs the VM shut off" "$ERR" "vcpu 同一立场"
    assert_eq 0 "$(grep -c '^setvcpu' "$TMP_DIR/virsh.log")" "未调用 setvcpu"
}

@test "t_resize_mem_vcpu_on_shutoff_with_idempotent_rerun" {
    _resize_stubs
    run_fn do_resize vm2 -m 4096 -c 4
    assert_eq 0 "$RC" "关机 VM 改内存/CPU 成功"
    assert_contains "[ok] mem 2048M -> 4096M" "$OUT" "内存变更行"
    assert_contains "[ok] vcpu 2 -> 4" "$OUT" "vcpu 变更行"
    assert_contains "[STATUS] changed" "$OUT" "状态打标 changed"
    assert_eq 1 "$(grep -c '^setmem vm2 4096M --config$' "$TMP_DIR/virsh.log")" "setmem 带单位与 --config"
    assert_eq 1 "$(grep -c '^setvcpu vm2 4 --config$' "$TMP_DIR/virsh.log")" "setvcpu --config"

    # 幂等：同值重跑 → 两项都 [skip]，状态 skipped，不再调 setmem/setvcpu
    # （桩有状态：setmem 后 dumpxml 已反映 4096M/vcpu 4）
    : > "$TMP_DIR/virsh.log"
    run_fn do_resize vm2 -m 4096 -c 4
    assert_eq 0 "$RC" "同值重跑 rc 0"
    assert_contains "[skip] mem already 4096M" "$OUT" "内存已是目标值"
    assert_contains "[skip] vcpu already 4" "$OUT" "vcpu 已是目标值"
    assert_contains "[STATUS] skipped" "$OUT" "状态打标 skipped"
    assert_eq 0 "$(grep -c '^setmem' "$TMP_DIR/virsh.log")" "重跑不再调 setmem"
}

@test "t_resize_disk_offline_grow_and_shrink_refused" {
    _resize_stubs
    run_fn do_resize vm2 -s 40G
    assert_eq 0 "$RC" "关机扩盘成功"
    assert_contains "[ok] disk -> 40G" "$OUT" "扩盘行"
    assert_contains "resize $TMP_DIR/vm2.qcow2 40G" "$(cat "$TMP_DIR/qemu-img.log")" "qemu-img resize 到目标值"
    assert_contains "[STATUS] changed" "$OUT" "状态打标 changed"

    # 幂等：同值重跑 → [skip]（桩有状态：resize 后 info 已是 40G）
    run_fn do_resize vm2 -s 40G
    assert_contains "[skip] disk already 40G" "$OUT" "已是目标值"
    assert_contains "[STATUS] skipped" "$OUT" "skipped"
    assert_eq 1 "$(grep -c "resize $TMP_DIR/vm2.qcow2 40G" "$TMP_DIR/qemu-img.log")" "重跑不再 resize"

    # 缩盘拒绝；相对增量换算正确；非法输入给示例
    run_fn do_resize vm2 -s 10G
    assert_eq 1 "$RC" "缩盘拒绝"
    assert_contains "shrinking is refused" "$ERR" "说明只扩不缩"

    run_fn do_resize vm2 --disk +5G
    assert_eq 0 "$RC" "相对增量成功"
    assert_contains "resize $TMP_DIR/vm2.qcow2 45G" "$(cat "$TMP_DIR/qemu-img.log")" "40G+5G=45G"

    run_fn do_resize vm2 --disk 15
    assert_eq 1 "$RC" "无单位拒绝"
    assert_contains "G suffix" "$ERR" "给单位示例"
}

@test "t_resize_disk_online_when_running" {
    _resize_stubs
    run_fn do_resize vm1 --disk 40G
    assert_eq 0 "$RC" "运行中在线扩盘（不动内存/CPU）"
    assert_contains "[ok] disk -> 40G" "$OUT" "扩盘行"
    assert_contains "blockresize vm1 vda --size 40G" "$(cat "$TMP_DIR/virsh.log")" "走 virsh blockresize"
    assert_contains "[STATUS] changed" "$OUT" "changed"
    assert_contains "growpart" "$OUT" "提示 VM 内扩文件系统"
}

# ---------- destroy：永久删除（--snapshot 删除前先打内部快照） ----------

@test "t_destroy_usage_and_plain_delete_skips_snapshot" {
    stub virsh <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/virsh.log"
case "$1" in
  dominfo|destroy|undefine) exit 0 ;;
  *) exit 1 ;;
esac
EOF
    run_fn do_destroy
    assert_eq 1 "$RC" "缺 VM 名报错"
    assert_contains "usage: destroy <name> [-y] [--snapshot]" "$ERR" "给出用法"

    : > "$TMP_DIR/virsh.log"
    run_fn do_destroy vm1 --bogus
    assert_eq 1 "$RC" "未知选项报错"
    assert_contains "usage: destroy <name> [-y] [--snapshot]" "$ERR" "未知选项给出用法"

    : > "$TMP_DIR/virsh.log"
    run_fn do_destroy vm1 -y
    assert_eq 0 "$RC" "rc 0"
    assert_grep_count "^destroy vm1$" "$TMP_DIR/virsh.log" 1 "先 virsh destroy 断电"
    assert_grep_count "^undefine vm1 --remove-all-storage$" "$TMP_DIR/virsh.log" 1 "undefine 连磁盘删除"
    assert_grep_count "^snapshot-create-as" "$TMP_DIR/virsh.log" 0 "默认不打快照"
    assert_contains "[ok] vm1 destroyed, disk removed" "$OUT" "输出成功提示"
}

@test "t_destroy_snapshot_takes_snapshot_before_undefine" {
    stub virsh <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/virsh.log"
case "$1" in
  dominfo|destroy|undefine|snapshot-create-as) exit 0 ;;
  *) exit 1 ;;
esac
EOF
    run_fn do_destroy vm1 -y --snapshot
    assert_eq 0 "$RC" "rc 0"
    assert_contains "[ok] pre-destroy snapshot 'snap-" "$OUT" "输出快照 tag 提示"
    # 顺序：快照在断电/删除之前（快照失败绝不动原 VM）
    assert_eq "dominfo snapshot-create-as destroy undefine" \
        "$(awk '{print $1}' "$TMP_DIR/virsh.log" | paste -sd' ')" "调用顺序：快照先于 destroy/undefine"
    assert_grep_count "^snapshot-create-as vm1 snap-[0-9]{8}-[0-9]{6} " "$TMP_DIR/virsh.log" 1 "tag 自动按时间生成"
    assert_grep_count "^undefine vm1 --remove-all-storage$" "$TMP_DIR/virsh.log" 1 "快照后仍连磁盘删除"
}

@test "t_destroy_snapshot_failure_aborts_delete" {
    stub virsh <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/virsh.log"
case "$1" in
  dominfo) exit 0 ;;
  snapshot-create-as) echo "internal snapshot error" >&2; exit 1 ;;
  *) exit 0 ;;
esac
EOF
    run_fn do_destroy vm1 -y --snapshot
    assert_eq 1 "$RC" "快照失败 die 即中止"
    assert_contains "pre-destroy snapshot failed for vm1" "$ERR" "报错说明 VM 未动"
    assert_grep_count "^destroy " "$TMP_DIR/virsh.log" 0 "未断电"
    assert_grep_count "^undefine" "$TMP_DIR/virsh.log" 0 "原 VM 不动"
    assert_not_contains "destroyed" "$OUT" "不输出删除成功"
}

# ---------- 云镜像缓存维护：cache-list / cache-delete ----------

@test "t_vm_cache_os_info_recognizes_common_images" {
    run_fn vm_cache_os_info ".cache-Fedora-Cloud-Base-Generic-44-1.6.x86_64.qcow2"
    assert_eq 0 "$RC" "Fedora 识别成功"
    assert_eq "Fedora Cloud|44|x86_64|qcow2" "$OUT" "Fedora 名称/版本/架构/格式"

    run_fn vm_cache_os_info ".cache-noble-server-cloudimg-amd64.img"
    assert_eq "Ubuntu|24.04|x86_64|img" "$OUT" "Ubuntu 代号反推版本"

    run_fn vm_cache_os_info ".cache-debian-13-generic-amd64.qcow2.part"
    assert_eq "Debian|13|x86_64|qcow2" "$OUT" ".part 残留按原名解析格式"
}

@test "t_cache_list_reports_metadata" {
    mkdir -p "$VM_DIR"
    local f=".cache-Fedora-Cloud-Base-Generic-44-1.6.x86_64.qcow2"
    printf 'x' > "$VM_DIR/$f"
    local h; h=$(sha256sum "$VM_DIR/$f"); h=${h%% *}
    printf '%s  %s\n' "$h" "$f" > "$VM_DIR/$f.CHECKSUM"
    printf 'SIG' > "$VM_DIR/$f.CHECKSUM.asc"
    printf 'y' > "$VM_DIR/vm1.qcow2"
    stub stat <<'STUB_STAT'
#!/usr/bin/env bash
if [ "$2" = "%s|%Y|%y" ]; then
    echo "608174080|1766640000|2026-12-25 10:20:30.000000000 +0800"
    exit 0
fi
echo "608174080"
STUB_STAT
    stub qemu-img <<'STUB_QEMU_IMG'
#!/usr/bin/env bash
echo '{ "virtual-size": 10737418240 }'
STUB_QEMU_IMG
    run_fn do_cache_list
    assert_eq 0 "$RC" "cache-list 成功"
    assert_contains "---VM-CACHE---" "$OUT" "机器可读标记"
    assert_contains "$f|Fedora Cloud|44|x86_64|qcow2|2026-12-25 10:20:30|580M|608174080|10G|1766640000|$VM_DIR/$f|ok|yes" "$OUT" "完整元数据行含校验结果"
    assert_eq 1 "$(grep -c '^\.cache-' <<< "$OUT" || true)" "校验文件不作为独立缓存行"
    assert_eq 0 "$(grep -c -- 'vm1.qcow2' <<< "$OUT" || true)" "普通磁盘不混入缓存列表"
}

@test "t_vm_cache_verify_checksum_states" {
    local img="$TMP_DIR/cache.img" h
    printf 'hello image' > "$img"
    run_fn vm_cache_verify "$img"
    assert_eq "no-checksum|no" "$OUT" "无 CHECKSUM 时为 no-checksum"
    h=$(sha256sum "$img"); h=${h%% *}
    printf 'SHA256 (cache.img) = %s\n' "$h" > "$img.CHECKSUM"
    run_fn vm_cache_verify "$img"
    assert_eq "ok|no" "$OUT" "SHA256(文件名) 格式匹配"
    printf 'SIGNATURE' > "$img.CHECKSUM.asc"
    run_fn vm_cache_verify "$img"
    assert_eq "ok|yes" "$OUT" "存在 .asc 时标记 sig=yes"
    printf '%s  cache.img\n' "$h" > "$img.CHECKSUM"
    run_fn vm_cache_verify "$img"
    assert_eq "ok|yes" "$OUT" "sha256sum 两列格式同样匹配"
    printf 'SHA256 (cache.img) = %064d\n' 0 > "$img.CHECKSUM"
    run_fn vm_cache_verify "$img"
    assert_eq "mismatch|yes" "$OUT" "哈希不一致为 mismatch"
    printf 'no hash here\n' > "$img.CHECKSUM"
    run_fn vm_cache_verify "$img"
    assert_eq "unsupported|yes" "$OUT" "解析不出哈希为 unsupported"
    printf 'partial' > "$TMP_DIR/x.part"
    run_fn vm_cache_verify "$TMP_DIR/x.part"
    assert_eq "partial|no" "$OUT" ".part 残留标记 partial"
}

@test "t_fetch_image_checksum_sidecars_downloads_present" {
    stub wget <<'EOF'
#!/usr/bin/env bash
out=""
url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -O) out=$2; shift 2 ;;
        -*) shift ;;
        *) url=$1; shift ;;
    esac
done
printf '%s\n' "$url" >> "$TMP_DIR/wget-urls.log"
case "$url" in
    *.CHECKSUM.asc)
        [ -z "${NO_ASC:-}" ] || exit 8
        printf 'SIGNATURE' > "$out" ;;
    *.CHECKSUM)
        [ -z "${NO_SUM:-}" ] || exit 8
        printf 'abc  x.qcow2\n' > "$out" ;;
    *) exit 8 ;;
esac
EOF
    local img="$TMP_DIR/img/x.qcow2"
    mkdir -p "$TMP_DIR/img"
    printf 'img' > "$img"
    unset NO_ASC NO_SUM
    run_fn fetch_image_checksum_sidecars https://example.com/x.qcow2 "$img"
    assert_eq 0 "$RC" "下载校验文件只尽力而为，rc 0"
    assert_contains "[info] checksum file downloaded: x.qcow2.CHECKSUM" "$OUT" "下载 CHECKSUM"
    assert_contains "[info] checksum file downloaded: x.qcow2.CHECKSUM.asc" "$OUT" "下载 CHECKSUM.asc"
    assert_eq "abc  x.qcow2" "$(cat "$img.CHECKSUM")" "CHECKSUM 内容正确"
    assert_eq "SIGNATURE" "$(cat "$img.CHECKSUM.asc")" ".asc 内容正确"
    assert_contains "https://example.com/x.qcow2.CHECKSUM" "$(cat "$TMP_DIR/wget-urls.log")" "URL 拼上 .CHECKSUM"
    assert_contains "https://example.com/x.qcow2.CHECKSUM.asc" "$(cat "$TMP_DIR/wget-urls.log")" "URL 拼上 .CHECKSUM.asc"

    # 已存在的 CHECKSUM 不重下；源站没有 .asc 时跳过且不报错
    : > "$TMP_DIR/wget-urls.log"
    rm -f "$img.CHECKSUM.asc"
    export NO_ASC=1
    run_fn fetch_image_checksum_sidecars https://example.com/x.qcow2 "$img"
    assert_eq 0 "$RC" "缺少 .asc 也返回 0"
    assert_eq "0" "$(grep -c 'x.qcow2\.CHECKSUM$' "$TMP_DIR/wget-urls.log" || true)" "已有 CHECKSUM 不重下"
    assert_contains "https://example.com/x.qcow2.CHECKSUM.asc" "$(cat "$TMP_DIR/wget-urls.log")" ".asc 仍会尝试"
    assert_contains "no x.qcow2.CHECKSUM.asc on server (skipped)" "$OUT" "缺失时提示 skipped"
    [ ! -e "$img.CHECKSUM.asc" ] || { echo "  FAIL 缺失的 .asc 不应留下空文件" >&2; return 1; }
    unset NO_ASC
}

@test "t_cache_delete_only_removes_cache_files" {
    mkdir -p "$VM_DIR"
    printf 'x' > "$VM_DIR/.cache-foo.qcow2"
    printf 'c' > "$VM_DIR/.cache-foo.qcow2.CHECKSUM"
    printf 's' > "$VM_DIR/.cache-foo.qcow2.CHECKSUM.asc"
    printf 'c' > "$VM_DIR/.cache-bar.qcow2.CHECKSUM"
    printf 'y' > "$VM_DIR/vm1.qcow2"
    run_fn do_cache_delete "../etc/passwd"
    assert_eq 1 "$RC" "拒绝目录穿越"
    run_fn do_cache_delete "vm1.qcow2"
    assert_eq 1 "$RC" "拒绝非 .cache-* 文件"
    run_fn do_cache_delete ".cache-bar.qcow2.CHECKSUM"
    assert_eq 1 "$RC" "拒绝直接删除校验文件"
    run_fn do_cache_delete ".cache-foo.qcow2"
    assert_eq 0 "$RC" "删除缓存成功"
    [ ! -e "$VM_DIR/.cache-foo.qcow2" ] || { echo "  FAIL 缓存文件未删除" >&2; return 1; }
    [ ! -e "$VM_DIR/.cache-foo.qcow2.CHECKSUM" ] || { echo "  FAIL CHECKSUM 未随缓存删除" >&2; return 1; }
    [ ! -e "$VM_DIR/.cache-foo.qcow2.CHECKSUM.asc" ] || { echo "  FAIL CHECKSUM.asc 未随缓存删除" >&2; return 1; }
    [ -e "$VM_DIR/vm1.qcow2" ] || { echo "  FAIL 普通磁盘被误删" >&2; return 1; }
}


# 桥接变更本体要逐步记台账，且只用自包含的 run_chg/chg_note（net_guard_apply 的独立子进程没有日志模块）
@test "t_bridge_apply_functions_log_changes" {
    local fn body
    for fn in _bridge_nmcli_apply _bridge_netplan_apply _unbridge_nmcli_apply _unbridge_netplan_apply; do
        body=$(declare -f "$fn")
        assert_contains "run_chg" "$body" "$fn: records changes via the self-contained helper"
        assert_eq 0 "$(printf '%s\n' "$body" | grep -c 'log_chg\|log_cmd')" \
            "$fn: no direct log-module calls (detached child has none)"
    done
    stub nmcli <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    run_fn _bridge_nmcli_apply ens18 br0 "Wired connection 1" 192.168.1.100/24 192.168.1.1 "223.5.5.5"
    assert_eq 0 "$RC" "_bridge_nmcli_apply rc"
    assert_contains "[chg] nmcli add bridge br0 -> rc=0" "$OUT" "bridge creation is recorded"
    assert_contains "[chg] nmcli up br0 -> rc=0" "$OUT" "bridge activation is recorded"
}

# ---------- isolate：一键隔离（S5 事件响应） ----------

# isolate 共用桩：vm1 运行中、vm2 已关机；网卡布局由 $TMP_DIR/domiflist.fixture 控制
_isolate_stubs() { # 可选参数：覆盖 vm2 的 domiflist 正文；默认两块网卡（NAT + 桥接）
    cat > "$TMP_DIR/domiflist.fixture" <<'EOF'
 Interface   Type      Source        Model       MAC
-------------------------------------------------------------
 vnet0       network   default       virtio      52:54:00:aa:bb:01
 vnet1       bridge    br0           virtio      52:54:00:aa:bb:02
EOF
    if [ -n "${1:-}" ]; then printf '%s\n' "$1" > "$TMP_DIR/domiflist.fixture"; fi
    stub virsh <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/virsh.log"
case "$1 $2" in
  "dominfo vm1"|"dominfo vm2"|"dominfo vm3") printf 'Id: 1\nName: %s\nState: running\n' "$2" ;;
  "domstate vm1") echo running ;;
  "domstate vm2") echo "shut off" ;;
  "domstate vm3") echo paused ;;
  "domiflist vm1"|"domiflist vm2"|"domiflist vm3") cat "$TMP_DIR/domiflist.fixture" ;;
  "snapshot-create-as"*) if [ -n "${SNAP_FAIL:-}" ]; then exit 1; fi; exit 0 ;;
  "detach-interface"*) if [ -n "${DETACH_FAIL:-}" ]; then exit 1; fi; exit 0 ;;
  *) exit 1 ;;
esac
EOF
}

@test "t_isolate_snapshots_first_then_detaches_business_nics" {
    _isolate_stubs
    run_fn do_isolate vm1 -y
    assert_eq 0 "$RC" "rc 0"
    # 快照在卸网卡之前（动手前先留现场）
    assert_eq 1 "$(grep -c '^snapshot-create-as vm1 iso-' "$TMP_DIR/virsh.log")" "先打 pre-isolate 快照"
    assert_eq 1 "$(grep -c '^detach-interface vm1 --type bridge --mac 52:54:00:aa:bb:02' "$TMP_DIR/virsh.log")" "卸业务网卡（按 MAC）"
    # 运行中的 VM：live + config 都卸（重启后不再回来）
    assert_eq 1 "$(grep -c 'detach-interface vm1.*--live --config' "$TMP_DIR/virsh.log")" "运行中同时卸 live 与持久配置"
    # 管理网（NAT default）不动
    assert_eq 0 "$(grep -c '52:54:00:aa:bb:01' "$TMP_DIR/virsh.log")" "NAT 管理网卡不动"
    assert_contains "[ok] isolated vm1" "$OUT" "成功提示"
}

@test "t_isolate_shut_off_vm_detaches_config_only" {
    _isolate_stubs
    run_fn do_isolate vm2 -y
    assert_eq 0 "$RC" "rc 0"
    assert_eq 1 "$(grep -c 'detach-interface vm2.*--config' "$TMP_DIR/virsh.log")" "关机 VM 只卸持久配置"
    assert_eq 0 "$(grep -c 'detach-interface vm2.*--live' "$TMP_DIR/virsh.log")" "不传 --live"
}

@test "t_isolate_refuses_when_every_nic_would_go" {
    # 只有桥接网卡：默认 keep=default 会一块不剩——必须拒绝，不给操作员留死局
    _isolate_stubs ' vnet1       bridge    br0           virtio      52:54:00:aa:bb:02'
    run_fn do_isolate vm1 -y
    assert_eq 1 "$RC" "全部网卡都会被卸下 -> 拒绝"
    assert_contains "would detach every NIC" "$ERR" "说明原因与 --keep 用法"
    assert_eq 0 "$(grep -c 'detach-interface' "$TMP_DIR/virsh.log")" "没有卸任何网卡"
    assert_eq 0 "$(grep -c 'snapshot-create-as' "$TMP_DIR/virsh.log")" "没动手就不打快照"
}

@test "t_isolate_idempotent_when_no_business_nic" {
    _isolate_stubs ' vnet0       network   default       virtio      52:54:00:aa:bb:01'
    run_fn do_isolate vm1 -y
    assert_eq 0 "$RC" "rc 0（幂等）"
    assert_contains "already isolated" "$OUT" "打 skipped 提示"
    assert_eq 0 "$(grep -c 'detach-interface' "$TMP_DIR/virsh.log")" "无可卸网卡不重复动手"
    assert_eq 0 "$(grep -c 'snapshot-create-as' "$TMP_DIR/virsh.log")" "不重复打快照"
}

@test "t_isolate_keep_option_and_confirmation" {
    _isolate_stubs ' vnet1       bridge    br0           virtio      52:54:00:aa:bb:02'
    # --keep br0：桥接当管理网，仍无业务网卡可卸 -> 幂等
    run_fn do_isolate vm1 -y --keep br0
    assert_eq 0 "$RC" "--keep br0 rc"
    assert_contains "already isolated" "$OUT" "--keep 指定的源被保留"
    assert_eq 0 "$(grep -c 'detach-interface' "$TMP_DIR/virsh.log")" "没有卸网卡"
    # 非 -y 的非交互调用拒绝执行
    _isolate_stubs
    : > "$TMP_DIR/virsh.log"
    run_fn do_isolate vm1
    assert_eq 1 "$RC" "非交互无 -y 拒绝"
    assert_contains "Non-interactive: pass -y" "$ERR" "给出 -y 提示"
    assert_eq 0 "$(grep -c 'snapshot-create-as\|detach-interface' "$TMP_DIR/virsh.log")" "拒绝时什么都没做"
}

@test "t_isolate_requires_existing_vm" {
    _isolate_stubs
    run_fn do_isolate nosuchvm -y
    assert_eq 1 "$RC" "不存在的 VM 报错"
    assert_contains "VM not found: nosuchvm" "$ERR" "说明原因"
}

# review P1：卸网卡失败不能报成功（曾 [warn] 后仍 [ok] rc 0，GUI 显示隔离成功实际业务网还挂着）
@test "t_isolate_detach_failure_is_not_success" {
    _isolate_stubs
    export DETACH_FAIL=1
    run_fn do_isolate vm1 -y
    unset DETACH_FAIL
    assert_eq 1 "$RC" "卸网卡失败 -> 非零退出"
    assert_contains "detach failed" "$OUT" "打出失败提示"
    assert_contains "isolation incomplete" "$ERR" "明确指出隔离未完成"
    assert_eq 0 "$(printf '%s\n' "$OUT" | grep -c '^\[ok\] isolated')" "不得再打成功行"
}

# review P3：paused/pmsuspended 不是关机：必须同时卸 live+config
@test "t_isolate_paused_vm_uses_live_flags" {
    _isolate_stubs
    run_fn do_isolate vm3 -y
    assert_eq 0 "$RC" "rc 0"
    assert_eq 1 "$(grep -c 'detach-interface vm3.*--live --config' "$TMP_DIR/virsh.log")" "paused 也卸 live"
}

# review P3：快照失败默认拒绝，但留应急出口 --no-snapshot；die 路径清理临时盘点文件
@test "t_isolate_snapshot_failure_and_no_snapshot_escape" {
    _isolate_stubs
    export SNAP_FAIL=1
    run_fn do_isolate vm1 -y
    assert_eq 1 "$RC" "快照失败 -> 拒绝"
    assert_contains "pre-isolate snapshot failed" "$ERR" "说明快照失败"
    assert_contains "--no-snapshot" "$ERR" "提示应急出口"
    assert_eq 0 "$(grep -c 'detach-interface' "$TMP_DIR/virsh.log")" "快照失败不动网卡"
    assert_eq 0 "$(ls "$TMPDIR"/domiflist-vm1.* 2>/dev/null | wc -l)" "die 路径清理 /tmp/domiflist-*"
    unset SNAP_FAIL
    : > "$TMP_DIR/virsh.log"
    run_fn do_isolate vm1 -y --no-snapshot
    assert_eq 0 "$RC" "--no-snapshot 可继续"
    assert_eq 0 "$(grep -c 'snapshot-create-as' "$TMP_DIR/virsh.log")" "跳过快照"
    assert_eq 1 "$(grep -c 'detach-interface' "$TMP_DIR/virsh.log")" "照常卸业务网卡"
}

# review P3：hostdev/vhostuser 网卡不能静默跳过；同源网卡提示去交换机/防火墙隔离
@test "t_isolate_warns_unsupported_nic_type_and_same_source" {
    _isolate_stubs ' vnet0       network   default       virtio      52:54:00:aa:bb:01
 vnet1       bridge    br0           virtio      52:54:00:aa:bb:02
 vnet2       hostdev   --            virtio      52:54:00:aa:bb:03'
    run_fn do_isolate vm1 -y
    assert_eq 0 "$RC" "rc 0"
    assert_contains "cannot detach" "$OUT" "不支持的网卡类型有告警"
    assert_contains "hostdev" "$OUT" "提示具体类型"
    _isolate_stubs ' vnet0       network   default       virtio      52:54:00:aa:bb:01
 vnet1       network   default       virtio      52:54:00:aa:bb:02'
    run_fn do_isolate vm1 -y
    assert_eq 0 "$RC" "同源幂等 rc 0"
    assert_contains "share source 'default'" "$OUT" "同源提示交换机/防火墙隔离"
}

# ---------- forensics：取证包（S5 事件响应） ----------

_forensics_stubs() {
    mkdir -p "$VM_DIR"
    : > "$TMP_DIR/virsh.log"; : > "$TMP_DIR/ssh.log"
    stub virsh <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/virsh.log"
case "$1 $2" in
  "dominfo vm1") printf 'Id: 1\nName: vm1\nState: running\n' ;;
  "dumpxml vm1") echo "<domain type='kvm'><name>vm1</name></domain>" ;;
  "domiflist vm1") echo " vnet0       network   default       virtio      52:54:00:aa:bb:01" ;;
  "snapshot-list vm1") echo " snap-x" ;;
  *) exit 1 ;;
esac
EOF
    # ssh 桩：吐出预置的 guest 采集正文；SSH_FAIL=1 模拟连不上
    stub ssh <<'EOF'
#!/usr/bin/env bash
echo "ssh $*" >> "$TMP_DIR/ssh.log"
if [ -n "${SSH_FAIL:-}" ]; then exit 255; fi
cat "$TMP_DIR/guest.fixture"
EOF
    cat > "$TMP_DIR/guest.fixture" <<'EOF'
=== os ===
Linux vm1 6.1.0
=== ps ===
    1 ?  Ss  /sbin/init
=== conn ===
ESTAB 192.168.122.10:22
EOF
}

@test "t_forensics_bundles_host_and_guest_artifacts" {
    _forensics_stubs
    run_fn do_forensics vm1 root@192.168.122.10 "$VM_DIR"
    assert_eq 0 "$RC" "rc 0"
    # 宿主机侧三件套都采了
    grep -q '^dumpxml vm1$' "$TMP_DIR/virsh.log" || { echo "  FAIL 未采 dumpxml" >&2; return 1; }
    grep -q '^snapshot-list vm1$' "$TMP_DIR/virsh.log" || { echo "  FAIL 未采快照列表" >&2; return 1; }
    # guest 侧走 ssh key 认证（BatchMode），目标是 user@ip
    grep -q 'BatchMode=yes' "$TMP_DIR/ssh.log" || { echo "  FAIL 未用 BatchMode" >&2; return 1; }
    grep -q 'root@192.168.122.10' "$TMP_DIR/ssh.log" || { echo "  FAIL 目标不对" >&2; return 1; }
    # 包落在 $VM_DIR，权限 600，内容含宿主机与 guest 两部分
    local tarball
    tarball=$(printf '%s\n' "$OUT" | grep -o "$VM_DIR/forensics-vm1-[0-9-]*\.tar\.gz" | head -n1)
    [ -n "$tarball" ] || { echo "  FAIL 输出里没有包路径" >&2; return 1; }
    [ -f "$tarball" ] || { echo "  FAIL 包不存在: $tarball" >&2; return 1; }
    assert_eq 1 "$(test -r "$tarball" && test ! -x "$tarball" && echo 1 || echo 0)" "包权限 600（不可执行）"
    assert_eq 1 "$(tar -tzf "$tarball" | grep -c 'host-virsh-dumpxml.txt')" "宿主机 dumpxml 在包里"
    assert_eq 1 "$(tar -tzf "$tarball" | grep -c 'guest-collect.txt')" "guest 采集正文在包里"
    # review P3：取证包附 sha256；ssh 目标前加 --
    assert_eq 1 "$(test -f "$tarball.sha256" && echo 1 || echo 0)" "附 sha256 校验文件"
    assert_eq "$(sha256sum "$tarball" | awk '{print $1}')" "$(awk '{print $1}' "$tarball.sha256")" "sha256 与包一致"
    grep -q 'ConnectTimeout=10 -- root@192.168.122.10' "$TMP_DIR/ssh.log" || { echo "  FAIL ssh 目标前缺 --" >&2; return 1; }
}

@test "t_forensics_guest_ssh_failure_reports_and_keeps_host_side" {
    _forensics_stubs
    export SSH_FAIL=1
    run_fn do_forensics vm1 root@192.168.122.10 "$VM_DIR"
    assert_eq 1 "$RC" "guest 采集失败 -> 非零"
    assert_contains "guest collection failed" "$ERR" "说明是 guest 侧失败"
    assert_contains "host-side artifacts kept" "$ERR" "宿主机侧现场保留（可另行取走）"
    assert_contains "known_hosts" "$ERR" "提示 BatchMode 会拒绝未知主机密钥"
}

@test "t_forensics_requires_name_and_target" {
    _forensics_stubs
    run_fn do_forensics
    assert_eq 1 "$RC" "缺参数报错"
    assert_contains "usage: forensics <name> <user@vm-ip>" "$ERR" "给出用法"
    run_fn do_forensics vm1
    assert_eq 1 "$RC" "缺 guest 地址报错"
    run_fn do_forensics nosuchvm root@127.0.0.1
    assert_eq 1 "$RC" "不存在的 VM 报错"
    assert_contains "VM not found: nosuchvm" "$ERR" "说明原因"
}
