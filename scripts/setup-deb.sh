#!/usr/bin/env bash
# ============================================================
# setup-deb.sh —— Debian/Ubuntu 系工具链
#                 apt 换源 + Docker + Kubernetes
# （与 RHEL 系的 setup-rhel.sh 结构对称，一个文件管全家）
#
# 用法:
#   sudo bash setup-deb.sh mirror [1|2|3|4|域名]    # apt 源换国内镜像
#        1)阿里(默认) 2)清华 3)中科大 4)官方(恢复)
#   sudo bash setup-deb.sh docker [1|2|3|4|域名] [--test]   # 装 Docker CE
#        1)阿里 2)清华 3)中科大 4)download.docker.com(官方)
#   sudo bash setup-deb.sh k8s [-k 1.34]            # 装 kubelet/kubeadm/kubectl
#   sudo bash setup-deb.sh runtime                  # containerd 配置(必做!)
#   sudo bash setup-deb.sh init [-a IP] [-c CIDR] [--hostname NAME] [--disable-swap]
#   sudo bash setup-deb.sh cni [flannel|calico] [-c CIDR] | join | status | reset [-y] | version | help
#
# 支持发行版: Ubuntu 18.04+ / Debian 11+（含 ID_LIKE 衍生版识别）
# Debian 10 及更老不支持（安全源命名规则不同）
#
# 三条通道自动打通:
#   apt 源           -> deb822 文件（国内镜像可选）
#   GPG/文件下载      -> 自动复用 apt 已配置的代理（95proxy）
#   docker/k8s 镜像   -> daemon 代理 + registry.aliyuncs.com/google_containers
#
# 注意: 本文件注释为中文；运行时输出保持英文，避免终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.1"
K8S_SERIES_DEFAULT="1.37"
PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10"
IMAGE_REPO="registry.aliyuncs.com/google_containers"
CNI_URL="https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml"
# 固定 tag 而非 master：清单随版本变，生产环境要可复现；v3.32 起 CALICO_IPV4POOL_CIDR
# 块默认注释，do_cni 里做了放开+改网段的兼容处理
CALICO_URL="https://raw.githubusercontent.com/projectcalico/calico/v3.33.0/manifests/calico.yaml"

# 调试模式: sudo DEBUG=1 bash setup-deb.sh <action> ...
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

die() {
    echo "[ERROR] $*" >&2
    exit 1
}

on_error() {
    local rc=$1 cmd=$2 line=$3
    echo "" >&2
    echo "[ERROR] setup-deb.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    echo "        debug: sudo DEBUG=1 bash $0 <action> ..." >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"
}

# ---------- 识别发行版（mirror/docker/k8s 三个动作都要用） ----------
detect_distro() {
    [ -r /etc/os-release ] || die "/etc/os-release not found"
    . /etc/os-release
    DIST="${ID:-}"
    case $DIST in
        ubuntu|debian) ;;
        *)
            case "${ID_LIKE:-}" in
                *ubuntu*) DIST=ubuntu ;;
                *debian*) DIST=debian ;;
                *) die "Ubuntu/Debian only, detected: ${DIST:-unknown} ${VERSION_ID:-}" ;;
            esac ;;
    esac
    CODENAME="${VERSION_CODENAME:-}"
    [ -n "$CODENAME" ] || die "Cannot read VERSION_CODENAME"
    if [ "$DIST" = "debian" ]; then
        MAJOR="${VERSION_ID%%.*}"
        [[ "$MAJOR" =~ ^[0-9]+$ ]] || MAJOR=13
        (( MAJOR >= 11 )) || die "Debian $MAJOR not supported (security suite naming changed in 11)"
    fi
}

# 复用 apt 已配置的代理（95proxy）: curl/wget 只认环境变量，sudo 会丢 export
use_apt_proxy() {
    local p
    p=$(apt-config dump 2>/dev/null \
        | awk '$1 ~ /^Acquire::http::Proxy$/ {gsub(/[";]/, "", $2); print $2; exit}')
    [ -z "$p" ] && p=$(apt-config dump 2>/dev/null \
        | awk '$1 ~ /^Acquire::https::Proxy$/ {gsub(/[";]/, "", $2); print $2; exit}')
    if [ -n "$p" ]; then
        export http_proxy="$p" https_proxy="$p"
        echo "Using apt-configured proxy for downloads: $p"
    fi
}

# ---------- mirror: apt 源换国内镜像 ----------
do_mirror() {
    need_root "$@"
    detect_distro

    # 官方源地址按发行版自动区分
    local official="archive.ubuntu.com"
    [ "$DIST" = "debian" ] && official="deb.debian.org"

    # 仓库布局按发行版分支（Ubuntu 的 security 与主仓库同路径；Debian 独立）
    local repo_path="/ubuntu" sec_path="/ubuntu" keyring="ubuntu-archive-keyring.gpg"
    local components="main restricted universe multiverse"
    if [ "$DIST" = "debian" ]; then
        repo_path="/debian"
        sec_path="/debian-security"
        keyring="debian-archive-keyring.gpg"
        components="main contrib non-free non-free-firmware"
        (( MAJOR >= 12 )) || components="main contrib non-free"
    fi

    # 选镜像
    local arg="${1:-}" choice MIRROR=""
    case "$arg" in
        "")
            if [[ -t 0 ]]; then
                echo "Select apt mirror:"
                echo "  1) mirrors.aliyun.com             (Aliyun, default)"
                echo "  2) mirrors.tuna.tsinghua.edu.cn   (Tsinghua TUNA)"
                echo "  3) mirrors.ustc.edu.cn            (USTC)"
                echo "  4) $official   (official, restore)"
                echo "  0) enter a custom host"
                read -r -p "Choice [1]: " choice || choice=""
                case "${choice:-1}" in
                    1|"") MIRROR="mirrors.aliyun.com" ;;
                    2)    MIRROR="mirrors.tuna.tsinghua.edu.cn" ;;
                    3)    MIRROR="mirrors.ustc.edu.cn" ;;
                    4)    MIRROR="$official" ;;
                    0)    read -r -p "Mirror host: " choice
                          [ -n "$choice" ] || die "Empty host"
                          MIRROR="$choice" ;;
                    *)    die "Invalid choice: $choice" ;;
                esac
            else
                MIRROR="mirrors.aliyun.com"
                echo "Non-interactive session, using default mirror: $MIRROR"
            fi ;;
        1) MIRROR="mirrors.aliyun.com" ;;
        2) MIRROR="mirrors.tuna.tsinghua.edu.cn" ;;
        3) MIRROR="mirrors.ustc.edu.cn" ;;
        4) MIRROR="$official" ;;
        *) MIRROR="$arg" ;;
    esac
    echo "[setup-deb.sh v$VERSION]"
    echo "Detected: $DIST ${VERSION_ID:-?} ($CODENAME) -> mirror: $MIRROR"

    use_apt_proxy

    # 备份（带时间戳，重复运行不覆盖旧备份）
    local deb822="/etc/apt/sources.list.d/${DIST}.sources" legacy=/etc/apt/sources.list
    local ts backup_dir
    ts=$(date +%Y%m%d-%H%M%S)
    backup_dir="/etc/apt/sources-backup-$ts"
    mkdir -p "$backup_dir"
    [ -f "$deb822" ] && cp -a "$deb822" "$backup_dir/" || true
    [ -f "$legacy" ] && cp -a "$legacy" "$backup_dir/" || true
    echo "Backed up to $backup_dir"

    # 停用遗留的一行式源，避免新旧两套并存导致源重复
    if [ -f "$legacy" ] && grep -Eq '^[[:space:]]*deb(-src)?[[:space:]]' "$legacy"; then
        mv "$legacy" "$legacy.disabled"
        echo "Renamed $legacy -> $legacy.disabled"
    fi

    mkdir -p /etc/apt/sources.list.d
    cat > "$deb822" <<EOF
Types: deb
URIs: https://${MIRROR}${repo_path}/
Suites: ${CODENAME} ${CODENAME}-updates ${CODENAME}-backports
Components: ${components}
Signed-By: /usr/share/keyrings/${keyring}

Types: deb
URIs: https://${MIRROR}${sec_path}/
Suites: ${CODENAME}-security
Components: ${components}
Signed-By: /usr/share/keyrings/${keyring}
EOF
    chmod 644 "$deb822"
    echo "New sources written -> $deb822"

    echo "Running apt-get update ..."
    apt-get update
}

# ---------- docker: 安装 Docker CE ----------
do_docker() {
    need_root "$@"
    detect_distro

    local arg="" test=0 choice MIRROR=""
    while [ $# -gt 0 ]; do
        case $1 in
            --test) test=1 ;;
            *) arg=$1 ;;
        esac
        shift
    done
    case "$arg" in
        "")
            if [[ -t 0 ]]; then
                echo "Select Docker apt mirror:"
                echo "  1) mirrors.aliyun.com             (Aliyun, default)"
                echo "  2) mirrors.tuna.tsinghua.edu.cn   (Tsinghua TUNA)"
                echo "  3) mirrors.ustc.edu.cn            (USTC)"
                echo "  4) download.docker.com            (official)"
                read -r -p "Choice [1]: " choice || choice=""
                case "${choice:-1}" in
                    1|"") MIRROR="mirrors.aliyun.com" ;;
                    2)    MIRROR="mirrors.tuna.tsinghua.edu.cn" ;;
                    3)    MIRROR="mirrors.ustc.edu.cn" ;;
                    4)    MIRROR="download.docker.com" ;;
                    *)    die "Invalid choice: $choice" ;;
                esac
            else
                MIRROR="mirrors.aliyun.com"
                echo "Non-interactive session, using default mirror: $MIRROR"
            fi ;;
        1) MIRROR="mirrors.aliyun.com" ;;
        2) MIRROR="mirrors.tuna.tsinghua.edu.cn" ;;
        3) MIRROR="mirrors.ustc.edu.cn" ;;
        4) MIRROR="download.docker.com" ;;
        *) MIRROR="$arg" ;;
    esac

    # docker-ce 仓库路径按发行版分支: linux/ubuntu 与 linux/debian
    local repo_os="$DIST"

    use_apt_proxy

    echo "Installing prerequisites (ca-certificates curl gnupg) ..."
    apt-get install -y ca-certificates curl gnupg

    local backup_dir="/var/backups/docker-config/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup_dir" /etc/apt/keyrings
    [ -f /etc/apt/sources.list.d/docker.sources ] \
        && cp -a /etc/apt/sources.list.d/docker.sources "$backup_dir/" || true

    # 代号新旧回退: Ubuntu 回 noble、Debian 回 bookworm（镜像站同步滞后的通行做法）
    local suite="$CODENAME" fallback="noble"
    [ "$DIST" = "debian" ] && fallback="bookworm"
    if command -v wget >/dev/null 2>&1; then
        if ! wget -q --spider --tries=1 --timeout=8 \
            "https://${MIRROR}/docker-ce/linux/${repo_os}/dists/${suite}/Release"; then
            if [ "$suite" != "$fallback" ]; then
                echo "WARNING: dists/${suite} not found on ${MIRROR}; falling back to ${fallback}"
                suite="$fallback"
            fi
        fi
    fi

    local keyring=/etc/apt/keyrings/docker.asc
    curl --connect-timeout 5 --max-time 60 -fsSL \
        "https://${MIRROR}/docker-ce/linux/${repo_os}/gpg" -o "$keyring"
    chmod a+r "$keyring"

    cat > /etc/apt/sources.list.d/docker.sources <<EOF
Types: deb
URIs: https://${MIRROR}/docker-ce/linux/${repo_os}
Suites: ${suite}
Components: stable
Signed-By: ${keyring}
EOF
    chmod 644 /etc/apt/sources.list.d/docker.sources
    echo "Repo written: $MIRROR (suite: $suite)"

    apt-get update
    apt-get install -y docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin

    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER:-}" != "root" ]; then
        usermod -aG docker "${SUDO_USER}" 2>/dev/null || true
        echo "Added ${SUDO_USER} to docker group - re-login to use docker without sudo"
    fi

    # 守护进程代理: docker pull 不走 apt 也不走 shell 环境变量，必须单独配
    local p
    p=$(apt-config dump 2>/dev/null \
        | awk '$1 ~ /^Acquire::http::Proxy$/ {gsub(/[";]/, "", $2); print $2; exit}')
    if [ -n "$p" ]; then
        mkdir -p /etc/systemd/system/docker.service.d
        cat > /etc/systemd/system/docker.service.d/proxy.conf <<EOF
[Service]
Environment="HTTP_PROXY=${p}"
Environment="HTTPS_PROXY=${p}"
Environment="NO_PROXY=localhost,127.0.0.1,::1"
EOF
        systemctl daemon-reload
        echo "[ok] docker daemon proxy -> /etc/systemd/system/docker.service.d/proxy.conf"
    fi

    systemctl enable --now docker
    systemctl restart docker
    sleep 2

    echo ""
    echo "== docker info (proxy lines mean the daemon can pull) =="
    docker info 2>/dev/null | grep -i proxy || echo "(no proxy on daemon - docker pull may fail in proxy-only networks)"
    if [ "$test" -eq 1 ]; then
        echo ""
        echo "== final test: docker run --rm hello-world =="
        if docker run --rm hello-world; then
            echo "[ok] full chain works (apt -> daemon -> registry)"
        else
            echo "[warn] hello-world failed; check daemon proxy / registry reachability"
        fi
    fi
    echo ""
    echo "Docker $(docker --version | awk '{print $3}' | tr -d ,) installed."
}

# ---------- k8s: kubelet/kubeadm/kubectl ----------
# pkgs.k8s.io 官方 apt 源（幂等：key/源文件已存在时重写为同内容；install 与 k8s-update 共用）
k8s_repo() {
    local series="$1"
    local base="https://pkgs.k8s.io/core:/stable:/v${series}/deb"
    echo "Kubernetes apt repo (official pkgs.k8s.io, series v$series):"
    echo "  $base"
    use_apt_proxy

    apt-get install -y gnupg
    mkdir -p /etc/apt/keyrings
    curl --connect-timeout 5 --max-time 60 -fsSL "$base/Release.key" \
        | gpg --dearmor --yes -o /etc/apt/keyrings/kubernetes-apt-keyring.gpg
    chmod a+r /etc/apt/keyrings/kubernetes-apt-keyring.gpg

    cat > /etc/apt/sources.list.d/kubernetes.sources <<EOF
Types: deb
URIs: $base/
Suites: /
Signed-By: /etc/apt/keyrings/kubernetes-apt-keyring.gpg
EOF
    chmod 644 /etc/apt/sources.list.d/kubernetes.sources
}

do_k8s() {
    need_root "$@"
    detect_distro
    local series="$K8S_SERIES_DEFAULT"
    while [ $# -gt 0 ]; do
        case $1 in
            -k) series=$2; shift ;;
            *) die "k8s: unknown option $1" ;;
        esac
        shift
    done

    k8s_repo "$series"

    apt-get update
    apt-get install -y kubelet kubeadm kubectl cri-tools
    # 锁版本: k8s 升级必须走受控流程，apt upgrade 不能自动动它
    apt-mark hold kubelet kubeadm kubectl cri-tools
    systemctl enable kubelet

    echo ""
    echo "[ok] kubelet/kubeadm/kubectl + cri-tools installed (versions held)"
    echo "Next: sudo bash $0 runtime"
}

# ---------- index-update: 只刷新软件源索引（高频轻操作，不做升级） ----------
do_index_update() {
    need_root "$@"
    detect_distro
    use_apt_proxy

    echo "Refreshing apt index ..."
    apt-get update

    echo ""
    echo "[ok] apt index refreshed (no packages upgraded)"
}

# ---------- update: 系统软件包更新（索引 + 全量升级，不含内核） ----------
do_update() {
    need_root "$@"
    detect_distro
    use_apt_proxy

    # 内核族包临时 pin 成 -1（禁止安装/升级），日常升级不碰内核；
    # 内核更新走专门的 kernel-update（需重启，属计划内操作）。用完即删，不留持久配置
    local pin="/etc/apt/preferences.d/99-gui-no-kernel"
    cat > "$pin" <<'EOF'
Package: /linux-(image|headers|modules|firmware|generic|virtual|lowlatency|signed|kvm|aws|gcp|azure|oem)/
Pin: release *
Pin-Priority: -1
EOF

    echo "Refreshing apt index ..."
    apt-get update
    echo "Upgrading installed packages (kernel excluded; use 'kernel-update' for kernels) ..."
    if DEBIAN_FRONTEND=noninteractive apt-get -y \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        upgrade; then
        rm -f "$pin"
    else
        rm -f "$pin"
        die "apt upgrade failed"
    fi

    echo ""
    echo "[ok] system packages upgraded (kernel untouched; run 'kernel-update' for kernels)"
}

# ---------- kernel-update: 更新内核（单独、计划内；需重启生效） ----------
do_kernel_update() {
    need_root "$@"
    detect_distro
    use_apt_proxy

    apt-get update

    # 找已安装的内核元包：Ubuntu generic/virtual/云变体（含 hwe-XX.XX）；Debian 用 linux-image-<arch> 元包
    local metas
    metas=$(dpkg -l 2>/dev/null | awk '/^ii/{print $2}' \
        | grep -E '^linux-(generic|virtual|lowlatency|kvm|aws|gcp|azure|oem)(-hwe-[0-9]{2}\.[0-9]{2})?$' \
        | sort -u)
    if [ -z "$metas" ]; then
        metas=$(dpkg -l 2>/dev/null | awk '/^ii/{print $2}' \
            | grep -E '^linux-image-(amd64|arm64|armhf|i386)$' | sort -u)
    fi
    [ -n "$metas" ] || die "no kernel meta package found (unknown kernel variant)"

    echo "Upgrading kernel meta package(s): $metas"
    DEBIAN_FRONTEND=noninteractive apt-get install -y $metas
    # 固件随内核一起更新（个别系统没有该包，失败忽略）
    DEBIAN_FRONTEND=noninteractive apt-get install -y linux-firmware 2>/dev/null || true

    echo ""
    echo "[ok] kernel updated. REBOOT REQUIRED to boot into it."
    echo "     Old kernels are kept (grub fallback available); reboot via the ops page."
}

# ---------- docker-update: 更新 Docker CE 到最新 ----------
do_docker_update() {
    need_root "$@"
    detect_distro
    use_apt_proxy

    apt-get update
    echo "Upgrading Docker CE packages to latest ..."
    DEBIAN_FRONTEND=noninteractive apt-get install -y --only-upgrade \
        docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin \
        || die "docker update failed (if Docker was not installed via apt, run 'docker' first)"

    echo ""
    docker -v
    echo "[ok] Docker updated (daemon restarts automatically; containers recover per restart policy)"
}

# ---------- k8s-update: kubelet/kubeadm/kubectl 升级（系列内补丁或换系列） ----------
do_k8s_update() {
    need_root "$@"
    detect_distro
    local series="$K8S_SERIES_DEFAULT"
    while [ $# -gt 0 ]; do
        case $1 in
            -k) series=$2; shift ;;
            *) die "k8s-update: unknown option $1" ;;
        esac
        shift
    done

    k8s_repo "$series"

    apt-get update
    # 安装时锁了版本：升级前解锁，装完锁回去
    apt-mark unhold kubelet kubeadm kubectl cri-tools 2>/dev/null || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y --allow-change-held-packages \
        kubelet kubeadm kubectl cri-tools
    apt-mark hold kubelet kubeadm kubectl cri-tools
    systemctl enable kubelet

    echo ""
    kubelet --version
    echo "[ok] k8s binaries updated (versions held again)"
    echo "Note: binaries only. Control-plane cluster upgrade still needs 'kubeadm upgrade apply' (controlled flow)"
}

# ---------- runtime: containerd 配置 ----------
do_runtime() {
    need_root "$@"
    command -v containerd >/dev/null 2>&1 || die "containerd not found - run: sudo bash $0 docker"

    local backup_dir="/var/backups/k8s-config/$(date +%Y%m%d-%H%M%S)"
    mkdir -p /etc/containerd "$backup_dir"
    [ -f /etc/containerd/config.toml ] && cp -a /etc/containerd/config.toml "$backup_dir/" || true

    # 从 containerd 默认模板生成，再改两处:
    #   SystemdCgroup=true -> 与 kubelet 的 cgroup 驱动一致(kubeadm 硬要求)
    #   sandbox_image      -> 指向国内仓库，pause 组件免代理直拉
    containerd config default > /etc/containerd/config.toml
    sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
    sed -i -E "s#^[[:space:]]*sandbox_image = .*#sandbox_image = \"$PAUSE_IMAGE\"#" /etc/containerd/config.toml

    # kubeadm init/join 会把 sandbox_image 改写成 registry.k8s.io/<pause>（Google 制品库，
    # 内网代理到不了）——给 registry.k8s.io 配 aliyun 映射，改写后的拉取也落到可达仓库
    plugin_key='io.containerd.grpc.v1.cri'
    grep -q 'io.containerd.cri.v1.images' /etc/containerd/config.toml && plugin_key='io.containerd.cri.v1.images'
    grep -q 'registry.mirrors."registry.k8s.io"' /etc/containerd/config.toml || cat >> /etc/containerd/config.toml <<EOF

[plugins."$plugin_key".registry.mirrors."registry.k8s.io"]
  endpoint = ["https://registry.aliyuncs.com/google_containers"]
EOF

    # 再把 kubeadm 版本对应的 pause 镜像预拉 + 双注册成 registry.k8s.io 引用名：
    # 本地命中后，kubeadm 改写 sandbox_image 也完全不碰网络。
    # ctr 的拉取需要代理环境变量（containerd 进程有 drop-in，但 ctr 是独立进程）
    if command -v kubeadm >/dev/null 2>&1 && command -v ctr >/dev/null 2>&1; then
        p=$(kubeadm config images list --image-repository registry.k8s.io 2>/dev/null \
            | grep '/pause:' | head -n1)
        src=$(echo "$p" | sed 's#^registry.k8s.io#registry.aliyuncs.com/google_containers#')
        if [ -n "$p" ] && [ -n "$src" ]; then
            pp=$(apt-config dump 2>/dev/null \
                | awk '$1 ~ /^Acquire::http::Proxy$/ {gsub(/[";]/, "", $2); print $2; exit}')
            [ -n "$pp" ] && export http_proxy="$pp" https_proxy="$pp"
            ctr -n k8s.io images inspect "$src" >/dev/null 2>&1 || \
                ctr -n k8s.io images pull "$src" >/dev/null 2>&1 || true
            ctr -n k8s.io images tag "$src" "$p" 2>/dev/null \
                && echo "[ok] pause pre-pulled and tagged: $p"
        fi
    fi

    # 容器镜像拉取走 containerd(CRI)，不认 apt 的代理——有代理时注入 systemd
    # drop-in（EnvironmentFile 引用 /etc/environment，见 setup-rhel.sh 同款注释），
    # 否则 kubeadm init 拉控制面镜像会 i/o timeout。
    # deb 的代理源是 apt 配置：先把代理写进 /etc/environment 供 EnvironmentFile 用
    local p
    p=$(apt-config dump 2>/dev/null \
        | awk '$1 ~ /^Acquire::http::Proxy$/ {gsub(/[";]/, "", $2); print $2; exit}')
    if [ -n "$p" ]; then
        mkdir -p /etc/systemd/system/containerd.service.d
        touch /etc/environment
        grep -Eq '^https_proxy=' /etc/environment || \
            printf 'http_proxy="%s"\nhttps_proxy="%s"\n' "$p" "$p" >> /etc/environment
        cat > /etc/systemd/system/containerd.service.d/proxy.conf <<EOF
[Service]
EnvironmentFile=-/etc/environment
EOF
        systemctl daemon-reload
        echo "[ok] containerd proxy -> /etc/systemd/system/containerd.service.d/proxy.conf (from /etc/environment)"
    fi

    systemctl restart containerd
    if systemctl is-active --quiet docker; then
        systemctl restart docker
        echo "(docker restarted to re-attach to containerd)"
    fi
    echo "[ok] containerd configured: SystemdCgroup=true, sandbox=$PAUSE_IMAGE"
    echo "Next: sudo bash $0 init"
}

# ---------- 节点准备公共函数（init 与 node-prep 共用） ----------

# 节点名即 k8s Node 名：云镜像默认主机名全一样，第二个 worker join 会撞 Node 对象；
# k8s-ops.sh drain/uncordon 也按 Node 名操作。幂等：已同名则跳过
set_hostname() {
    local hostname="$1"
    [ -n "$hostname" ] || return 0
    [[ "$hostname" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
        || die "hostname must be a lowercase DNS name (letters/digits/dots/hyphens): '$hostname'"
    if [ "$(hostname)" = "$hostname" ]; then
        echo "hostname already '$hostname', unchanged"
    else
        hostnamectl set-hostname "$hostname"
        echo "[ok] hostname set to '$hostname' (this becomes the k8s Node name)"
    fi
}

# 关 swap：本次 swapoff + fstab 注释；桌面版 Ubuntu/Fedora 系会用 zram-generator 造
# /dev/zram0（不在 fstab 里），swapoff 只管本次开机，清空生成器配置 + 关它的 unit，重启后 swap 才不复活
disable_swap_permanent() {
    if [ -z "$(LC_ALL=C swapon --show 2>/dev/null)" ]; then
        echo "swap already off"
        return 0
    fi
    swapoff -a
    cp -a /etc/fstab /etc/fstab.k8s-bak 2>/dev/null || true
    sed -i '/\sswap\s/s/^/#/' /etc/fstab
    if LC_ALL=C swapon --show=NAME,TYPE 2>/dev/null | awk '{print $2}' | grep -qx zram; then
        systemctl disable --now systemd-zram-setup@zram0.service 2>/dev/null || true
        mkdir -p /etc/systemd
        : > /etc/systemd/zram-generator.conf
        echo "[ok] zram swap disabled (generator config emptied; survives reboot)"
    fi
    echo "[ok] swap disabled now and in /etc/fstab (backup: /etc/fstab.k8s-bak)"
}

# ---------- node-prep: worker/次节点前置（hostname + swap），控制面由 init 覆盖 ----------
do_node_prep() {
    need_root "$@"
    local hostname="" disable_swap=0
    while [ $# -gt 0 ]; do
        case $1 in
            -n|--hostname) hostname=$2; shift ;;
            --disable-swap) disable_swap=1 ;;
            *) die "node-prep: unknown option $1 (supported: -n NAME, --disable-swap)" ;;
        esac
        shift
    done
    set_hostname "$hostname"
    if [ "$disable_swap" -eq 1 ]; then
        disable_swap_permanent
    fi
    # join preflight 硬性要求 ip_forward=1 + bridge-nf-call（与 master init 同款内核前置）
    k8s_kernel_sysctl
    # CNI 插件二进制（新版 flannel 清单不再自带 install-cni，缺失会让所有
    # 非 hostNetwork Pod 卡在 ContainerCreating）
    cni_binaries
}

# ---------- 集群内地址豁免代理（kubeadm/kubectl 专用） ----------
# kubeadm/kubectl 是 Go 工具，会读 http(s)_proxy 环境变量；集群网段/节点地址
# 走外网代理必然失败（代理路由不回内网）。SSH 会话的环境是连接建立时注入的，
# 之后改 /etc/environment 不会刷新——这里直接 export，不依赖会话状态。
# CIDR 写法 Go 系原生支持。
export_kube_noproxy() {
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
    export no_proxy="$np" NO_PROXY="$np"
}

# ---------- 节点准备公共函数（init 与 node-prep 共用） ----------

# k8s 内核前置：overlay/br_netfilter 模块 + ip_forward/bridge-nf-call（join preflight
# 硬性要求 ip_forward=1，worker 侧 node-prep 与 master 侧 init 共用）
k8s_kernel_sysctl() {
    modprobe overlay 2>/dev/null || true
    modprobe br_netfilter 2>/dev/null || true
    cat > /etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
    sysctl --system >/dev/null 2>&1 || true
    echo "[ok] kernel prep: overlay/br_netfilter modules + ip_forward=1 + bridge-nf-call (join preflight ready)"
}

# CNI 插件二进制（loopback/bridge/portmap/host-local...）部署到 /opt/cni/bin：
# 新版 flannel 清单移除了 install-cni 头容器，缺失会让所有非 hostNetwork Pod
# 卡在 ContainerCreating（loopback plugin not found）
cni_binaries() {
    local dir="${CNI_BIN_DIR:-/opt/cni/bin}"
    mkdir -p "$dir"
    if [ -e "$dir/loopback" ]; then
        echo "[ok] cni binaries already in $dir"
        return 0
    fi
    apt-get install -y kubernetes-cni >/dev/null
    if [ -e "$dir/loopback" ]; then
        echo "[ok] cni binaries installed -> $dir"
    else
        echo "[warn] cni binaries not found in $dir (loopback missing)"
    fi
    return 0
}

# ---------- init: 初始化控制平面 ----------
do_init() {
    need_root "$@"
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found - run: sudo bash $0 k8s"
    local advertise="" cidr="10.244.0.0/16" disable_swap=0 hostname=""
    while [ $# -gt 0 ]; do
        case $1 in
            -a) advertise=$2; shift ;;
            -c) cidr=$2; shift ;;
            --hostname) hostname=$2; shift ;;
            --disable-swap) disable_swap=1 ;;
            *) die "init: unknown option $1 (supported: -a IP, -c CIDR, --hostname NAME, --disable-swap)" ;;
        esac
        shift
    done

    # 节点名即 k8s Node 名（幂等，见 set_hostname）
    set_hostname "$hostname"

    # swap: kubeadm 硬要求关闭；默认不自动动系统，需显式授权
    if [ -n "$(LC_ALL=C swapon --show 2>/dev/null)" ]; then
        if [ "$disable_swap" -eq 1 ]; then
            disable_swap_permanent
        else
            die "swap is ON - kubeadm refuses to run. Re-run with --disable-swap"
        fi
    fi

    # 内核前置（与 node-prep 同款 helper：overlay/br_netfilter + ip_forward 等）
    k8s_kernel_sysctl
    # CNI 插件二进制（同 node-prep；缺失会让所有非 hostNetwork Pod 卡 ContainerCreating）
    cni_binaries

    local extra=()
    [ -n "$advertise" ] && extra+=(--apiserver-advertise-address "$advertise")

    echo "Initializing control plane (images from $IMAGE_REPO, pod CIDR $cidr) ..."
    echo "This downloads ~300 MB of images - takes several minutes."
    kubeadm init --image-repository "$IMAGE_REPO" --pod-network-cidr "$cidr" "${extra[@]+${extra[@]}}"

    # kubeconfig: root 直接可用; 普通用户复制一份
    local home
    home=$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)
    mkdir -p "$HOME/.kube"
    cp -a /etc/kubernetes/admin.conf "$HOME/.kube/config"
    chown "$(id -u):$(id -g)" "$HOME/.kube/config"
    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER:-}" != "root" ] && [ -n "$home" ]; then
        sudo -u "${SUDO_USER}" mkdir -p "$home/.kube" 2>/dev/null || true
        cp -a /etc/kubernetes/admin.conf "$home/.kube/config"
        chown -R "${SUDO_USER}:${SUDO_USER}" "$home/.kube"
    fi

    echo ""
    echo "[ok] control plane initialized. Next:"
    echo "  1) sudo bash $0 cni        (install CNI: flannel | calico)"
    echo "  2) kubectl get nodes       (Ready after CNI is up)"
    echo "  3) workers: run docker + k8s + runtime on them, then: sudo bash $0 join"
}

# ---------- cni: 网络插件（flannel 默认 / calico 生产可选） ----------
# pod 网段来源: -c 显式 > 集群实际值(kubeadm-config CM / 节点 podCIDR) > 默认 10.244.0.0/16。
# 自动读集群是为了跟 init -c 对齐——让用户手填必然出现两边不一致的坑
cluster_pod_cidr() {
    local kcidr
    kcidr=$(kubectl -n kube-system get cm kubeadm-config \
        -o jsonpath='{.data.ClusterConfiguration}' 2>/dev/null \
        | grep -E '^[[:space:]]*podSubnet:' | awk '{print $2}' | head -n1) || true
    [ -n "$kcidr" ] \
        || kcidr=$(kubectl get nodes -o jsonpath='{.items[0].spec.podCIDR}' 2>/dev/null) || true
    printf '%s' "$kcidr"
}

do_cni() {
    need_root "$@"
    export_kube_noproxy
    command -v kubectl >/dev/null 2>&1 || die "kubectl not found - run: sudo bash $0 k8s"
    local plugin="flannel" cidr=""
    while [ $# -gt 0 ]; do
        case $1 in
            flannel|calico) plugin=$1 ;;
            -c) cidr=$2; shift ;;
            *) die "cni: unknown option $1 (usage: cni [flannel|calico] [-c CIDR])" ;;
        esac
        shift
    done

    local detected
    detected=$(cluster_pod_cidr)
    if [ -n "$cidr" ]; then
        if [ -n "$detected" ] && [ "$cidr" != "$detected" ]; then
            echo "[warn] -c $cidr differs from cluster pod CIDR $detected (init -c?)"
        fi
    elif [ -n "$detected" ]; then
        cidr="$detected"
    else
        cidr="10.244.0.0/16"
        echo "[warn] cannot read cluster pod CIDR (init done?); assuming $cidr"
    fi

    use_apt_proxy
    local f

    # 插件兜底：init 中途夭折后恢复的集群可能缺 CoreDNS/kube-proxy
    # （完整成功的 init 自带 addon 阶段；这里幂等补齐，确保 CNI 生效的基础在）
    if ! kubectl -n kube-system get ds kube-proxy >/dev/null 2>&1; then
        echo "[fix] kube-proxy 缺失 → kubeadm init phase addon all 补齐"
        command -v kubeadm >/dev/null 2>&1 && kubeadm init phase addon all >/dev/null 2>&1 || true
    fi

    if [ "$plugin" = "flannel" ]; then
        f=/tmp/kube-flannel.yml
        # 多源回退：企业代理对 raw.githubusercontent.com 常超时/白名单拦截，
        # 依次试 官方源(走代理) → gitee 镜像(直连) → ghproxy 加速(直连)
        local urls=(
            "https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml"
            "https://gitee.com/mirrors/flannel/raw/master/Documentation/kube-flannel.yml"
            "https://ghfast.top/https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml"
        )
        local ok="" u
        rm -f "$f"
        for u in "${urls[@]}"; do
            echo "download try: $u"
            if curl --connect-timeout 15 --max-time 120 -fsSL "$u" -o "$f" 2>/dev/null \
                && grep -q '"Network"' "$f"; then
                ok=1
                echo "[ok] downloaded from: $u"
                break
            fi
        done
        [ -n "$ok" ] || die "download failed: all flannel manifest sources unreachable (proxy? check apt proxy config)"
        sed -i "s|\"Network\": \"10\.244\.0\.0/16\"|\"Network\": \"${cidr}\"|" "$f"
        grep -Fq "\"Network\": \"${cidr}\"" "$f" \
            || die "flannel CIDR patch failed (manifest layout changed?)"
        # 镜像换国内源：官方清单的 flannel 镜像历经 docker hub(rancher/mirrored-*)
        # 与 ghcr.io/flannel-io 两代；flannelcn 是社区维护的国内同名 tag 镜像
        sed -i -e 's|docker.io/rancher/mirrored-flannelcni-flannel|docker.io/flannelcn/flannel|g' \
               -e 's|ghcr.io/flannel-io/flannel|docker.io/flannelcn/flannel|g' "$f"
        grep -Fq "docker.io/flannelcn/flannel" "$f" \
            || echo "[warn] flannel image mirror sed missed (manifest layout changed?)"
        kubectl apply -f "$f"
        echo ""
        echo "[ok] flannel applied (pod CIDR $cidr). Check readiness:"
        echo "  kubectl get nodes    # STATUS should become Ready in ~1 min"
        echo "  kubectl get pods -A  # kube-flannel pods should be Running"
    else
        f=/tmp/calico.yaml
        curl --connect-timeout 5 --max-time 60 -fsSL "$CALICO_URL" -o "$f" \
            || die "download failed: $CALICO_URL (raw.githubusercontent needs proxy; re-login after setup-proxy.sh)"
        # v3.2x 起清单里 CALICO_IPV4POOL_CIDR 整块默认注释（注释着就走内置 192.168.0.0/16
        # 池）——先放开注释（老版本本来就未注释，前两条 sed 不命中），再把 value 改成
        # 集群实际网段。该字符串在清单里全文唯一，sed 安全
        sed -i -E \
            -e 's|^([[:space:]]*)# (- name: CALICO_IPV4POOL_CIDR)$|\1\2|' \
            -e 's|^([[:space:]]*)#[[:space:]]+(value: "192\.168\.0\.0/16")$|\1  \2|' \
            -e "s|^([[:space:]]*)value: \"192\.168\.0\.0/16\"\$|\1value: \"${cidr}\"|" \
            "$f"
        grep -Fq "value: \"${cidr}\"" "$f" \
            || die "calico CALICO_IPV4POOL_CIDR patch failed (manifest layout changed?)"
        kubectl apply -f "$f"
        echo ""
        echo "[ok] calico applied (pod CIDR $cidr). Wait 3-5 min:"
        echo "  kubectl get pods -n calico-system   # calico-node all Running"
        echo "  kubectl get nodes                   # Ready"
    fi
}

# ---------- join: 打印 worker 加入命令 ----------
do_join() {
    need_root "$@"
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    echo "Run this ON EACH WORKER node (workers need: docker + k8s + runtime first):"
    kubeadm token create --print-join-command
}

# ---------- status ----------
do_status() {
    export_kube_noproxy
    command -v kubectl >/dev/null 2>&1 || die "kubectl not found - run: sudo bash $0 k8s"
    systemctl is-active --quiet kubelet && echo "kubelet: running" || echo "kubelet: NOT running"
    kubectl get nodes -o wide 2>/dev/null || echo "kubectl: cluster not reachable (init done?)"
}

# ---------- reset: 清空集群 ----------
do_reset() {
    need_root "$@"
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    local assume=0
    while [ $# -gt 0 ]; do
        case $1 in
            -y) assume=1 ;;
            *) die "reset: unknown option $1 (usage: reset [-y])" ;;
        esac
        shift
    done
    local reply
    echo "This will DESTROY the cluster on this node (all workloads, certs, etcd)."
    if [ "$assume" -eq 1 ]; then
        echo "Non-interactive run confirmed via -y."
    elif [[ -t 0 ]]; then
        read -r -p "Type 'reset' to confirm: " reply
        [ "$reply" = "reset" ] || die "Cancelled"
    else
        die "Non-interactive; add -y to confirm"
    fi
    kubeadm reset -f
    echo "[ok] cluster reset. Manual leftovers if needed:"
    echo "  rm -rf ~/.kube /etc/cni/net.d   ; flush iptables if rules linger"
}

# ---------- 主流程 ----------
usage() {
    echo "setup-deb.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-deb.sh <action> [options]

  mirror [1|2|3|4|host]  switch apt sources to a domestic mirror (or restore)
  docker [1|2|3|4|host] [--test]   install Docker CE (+containerd.io)
  k8s [-k 1.34]          install kubelet/kubeadm/kubectl (official pkgs.k8s.io)
  index-update           refresh apt index only (no upgrades; safe to run often)
  update                 refresh apt index and upgrade all packages (kernel excluded)
  kernel-update          upgrade the kernel meta packages (REBOOT required)
  docker-update          upgrade Docker CE packages to latest (no repo/config changes)
  k8s-update [-k 1.34]   upgrade kubelet/kubeadm/kubectl (in-series patch or new series)
  runtime                configure containerd (SystemdCgroup + China pause image)
  node-prep [-n NAME] [--disable-swap]  worker/次节点前置: set hostname (k8s Node name) + disable swap
  init [-a IP] [-c CIDR] [--hostname N] [--disable-swap]   initialize the control plane
  cni [flannel|calico]   apply CNI (default flannel; calico = NetworkPolicy)
  join                   print worker join command
  status                 show nodes and kubelet state
  reset [-y]             destroy the cluster on this node
  version | help

Supported: Ubuntu 18.04+ / Debian 11+ (apt family)
Typical single-node flow:
  mirror -> docker -> k8s -> runtime -> init -> cni -> status
EOF
}

main() {
    local action="${1:-help}"
    shift || true
    case "$action" in
        mirror)  do_mirror "$@" ;;
        docker)  do_docker "$@" ;;
        k8s)     do_k8s "$@" ;;
        update)  do_update "$@" ;;
        index-update)  do_index_update "$@" ;;
        kernel-update) do_kernel_update "$@" ;;
        docker-update) do_docker_update "$@" ;;
        k8s-update)    do_k8s_update "$@" ;;
        runtime) do_runtime "$@" ;;
        node-prep) do_node_prep "$@" ;;
        init)    do_init "$@" ;;
        cni)     do_cni ;;
        join)    do_join ;;
        status)  do_status ;;
        reset)   do_reset "$@" ;;
        version|-V|--version) echo "setup-deb.sh v$VERSION" ;;
        help|-h|--help) usage ;;
        *)       usage; die "unknown action: $action" ;;
    esac
}

main "$@"
