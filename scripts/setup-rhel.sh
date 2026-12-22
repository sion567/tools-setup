#!/usr/bin/env bash
# AUTO-GENERATED, DO NOT EDIT. Edit tools/script-src/ and run:
#   bash tools/gen-setup.sh
# ============================================================
# setup-rhel.sh —— RHEL 系(Rocky/AlmaLinux/Fedora) 工具链
#                 dnf/yum 换源 + Docker + Kubernetes
#
# 等价于 apt 系的 apt-mirror.sh + install-docker.sh + install-k8s.sh。
# 支持: Rocky Linux 8/9、AlmaLinux 8/9（CentOS Stream 部分兼容）、Fedora 39+。
# RHEL 本体需要订阅，不在支持范围。
# dnf 代际兼容: Fedora 41+/RHEL 10 是 dnf5（删了 --disableexcludes 旗标、
# update 别名不可靠），按 `dnf --version` 代际自动分派 setopt 写法与 upgrade 子命令。
#
# 用法:
#   sudo bash setup-rhel.sh mirror [1|2|3|域名]    # 基础仓库换国内镜像
#   sudo bash setup-rhel.sh docker [1|2|3|域名] [--test]   # 装 Docker CE
#   sudo bash setup-rhel.sh k8s [-k 1.34]          # 装 kubelet/kubeadm/kubectl
#   sudo bash setup-rhel.sh runtime                # containerd 配置(必做!)
#   sudo bash setup-rhel.sh init [-a IP] [-c CIDR] [--hostname NAME]
#                                  [--disable-swap] [--disable-firewall] [--selinux-permissive]
#   sudo bash setup-rhel.sh cni [flannel|calico] [-c CIDR]   # flannel 默认; 网段自动读集群
#   sudo bash setup-rhel.sh join | status
#   sudo bash setup-rhel.sh reset [-y] | version | help
#
# RHEL 系和 apt 系的三条通道对照:
#   apt 源          -> /etc/yum.repos.d/*.repo (dnf)
#   容器镜像仓库     -> containerd sandbox + --image-repository (同 apt 系)
#   出网代理         -> /etc/environment 的 http(s)_proxy (setup-proxy.sh 同款)
#
# 注意:
#   * firewalld/SELinux 是 RHEL 系默认开启的，init 时需要显式放行或关闭
#   * 本文件注释为中文；运行时输出保持英文，避免终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.2"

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
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"
}

# containerd 版本号（如 1.7.29 / 2.1.4），解析失败输出空
containerd_version() {
    command -v containerd >/dev/null 2>&1 || return 0
    containerd --version 2>/dev/null | awk '
        {
            for (i = 1; i <= NF; i++) {
                v = $i
                sub(/^v/, "", v)
                if (!found && v ~ /^[0-9]+\.[0-9]+/) { ver = v; found = 1 }
            }
        }
        END { if (found) print ver }
    '
}

# kubeadm 需要 CRI v1 runtime API（老发行版仓库里 containerd 1.4/1.5 只有 v1alpha2，
# 会报 unknown service runtime.v1.RuntimeService）；这里要求 >= 1.7 更稳。
containerd_version_ok() {
    local v major minor
    v=$(containerd_version)
    [ -n "$v" ] || return 1
    major=${v%%.*}
    minor=${v#*.}; minor=${minor%%.*}
    [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
    (( major > 1 || (major == 1 && minor >= 7) ))
}

# containerd 2.x（config version 3）的默认配置在 io.containerd.cri.v1.images.registry
# 里带 config_path；它与 do_runtime 追加的 registry.mirrors 互斥，会报
#   invalid cri image config: `mirrors` cannot be set when `config_path` is provided
# 使 images 插件 error，进而 io.containerd.grpc.v1.cri 也 error（runtime 插件却仍 ok），
# 表现为 unknown service runtime.v1.RuntimeService。这里把该段 config_path 清空。
fix_containerd_v3_mirror_conflict() {
    local cfg="$1"
    grep -q 'io.containerd.cri.v1.images' "$cfg" || return 0
    awk '
        /^[[:space:]]*\[.*io\.containerd\.cri\.v1\.images.*\.registry\][[:space:]]*$/ { in_reg = 1; print; next }
        in_reg && /^[[:space:]]*\[/ { in_reg = 0 }
        in_reg && /^[[:space:]]*config_path[[:space:]]*=/ {
            match($0, /^[[:space:]]*/)
            print substr($0, RSTART, RLENGTH) "config_path = \"\""
            next
        }
        { print }
    ' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
}

# Docker Hub（docker.io）在中国常被墙/代理拦截：flannel、冒烟测试的 nginx/busybox 都来自
# docker.io。探测可直连的国内镜像站，把前两个可用地址写入 registry.mirrors."docker.io"。
# 候选可用 DOCKER_HUB_MIRRORS（空格分隔）覆盖。
configure_docker_hub_mirror() {
    local cfg="$1" plugin_key="$2"
    grep -q 'registry.mirrors."docker.io"' "$cfg" && return 0
    local m code chosen=()
    for m in ${DOCKER_HUB_MIRRORS:-https://docker.xuanyuan.me https://docker.1ms.run https://docker.m.daocloud.io https://hub.rat.dev}; do
        code=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' \
            --connect-timeout 3 --max-time 6 "${m%/}/v2/" 2>/dev/null || true)
        case "$code" in
            200|401)
                chosen+=("$m")
                echo "[ok] docker.io mirror reachable: $m (HTTP $code)"
                ;;
            *)
                echo "[skip] docker.io mirror unreachable: $m (HTTP ${code:-none})"
                ;;
        esac
        [ "${#chosen[@]}" -ge 2 ] && break
    done
    if [ "${#chosen[@]}" -gt 0 ]; then
        {
            echo ""
            echo "[plugins.\"$plugin_key\".registry.mirrors.\"docker.io\"]"
            printf '  endpoint = ['
            local first=1
            for m in "${chosen[@]}"; do
                [ "$first" -eq 1 ] && first=0 || printf ', '
                printf '"%s"' "${m%/}"
            done
            printf ']\n'
        } >> "$cfg"
        echo "[ok] docker.io mirror -> ${chosen[*]}"
    else
        echo "[warn] no docker.io mirror reachable (flannel/nginx/busybox may fail to pull)" >&2
    fi
}

# 校验 CRI v1 runtime API 确实可用：kubeadm preflight 会通过 runtime.v1.RuntimeService
# 连接 containerd，版本过旧（<1.6 只有 v1alpha2）、插件被禁用或加载失败都会报
# "unknown service runtime.v1.RuntimeService"。优先用 crictl 直接打 CRI（与 kubeadm 同路径），
# 没装 cri-tools 时退回 ctr 插件表（且只认 runtime 插件，不能拿 images 插件当通过）。
verify_containerd_cri() {
    local endpoint="unix:///var/run/containerd/containerd.sock"
    local i out=""
    if command -v crictl >/dev/null 2>&1; then
        local cri_err=""
        for i in 1 2 3 4 5 6 7 8 9 10; do
            if cri_err=$(crictl --runtime-endpoint "$endpoint" info 2>&1 >/dev/null); then
                echo "[ok] containerd CRI plugin active ($(containerd_version))"
                return 0
            fi
            sleep 1
        done
        echo "[ERROR] CRI v1 API not usable at $endpoint (kubeadm would fail with unknown service runtime.v1.RuntimeService)" >&2
        printf '%s\n' "$cri_err" | tail -n 5 >&2 || true
    else
        command -v ctr >/dev/null 2>&1 || return 0
        for i in 1 2 3 4 5 6 7 8 9 10; do
            out=$(ctr plugins ls 2>/dev/null || true)
            if printf '%s\n' "$out" | awk '
                $1 == "io.containerd.cri.v1" && $2 == "runtime" && $NF == "ok" { ok = 1 }
                $1 == "io.containerd.grpc.v1" && $2 == "cri" && $NF == "ok" { ok = 1 }
                END { exit(ok ? 0 : 1) }
            '; then
                echo "[ok] containerd CRI plugin active ($(containerd_version))"
                return 0
            fi
            sleep 1
        done
        echo "[ERROR] containerd CRI runtime plugin is not active (kubeadm would fail with unknown service runtime.v1.RuntimeService)" >&2
    fi
    if command -v ctr >/dev/null 2>&1; then
        echo "--- ctr plugins ls (cri) ---" >&2
        ctr plugins ls 2>&1 | grep -i 'cri' >&2 || true
    fi
    if [ -f /etc/containerd/config.toml ]; then
        echo "--- /etc/containerd/config.toml (disabled_plugins/cri) ---" >&2
        grep -nE 'disabled_plugins|cri' /etc/containerd/config.toml >&2 | head -n 20 || true
    fi
    if command -v journalctl >/dev/null 2>&1; then
        echo "--- journalctl -u containerd (cri/errors) ---" >&2
        journalctl -u containerd -n 100 --no-pager 2>/dev/null \
            | grep -iE 'failed to load plugin|cri|level=(error|fatal)' | tail -n 10 >&2 || true
    fi
    return 1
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

# kubeadm init 失败时的现场诊断：静态 Pod 起不来最常见是 pause 镜像拉取失败，
# 表现为 wait-control-plane / create ClusterRoleBinding: context deadline exceeded
dump_kube_init_diag() {
    echo "--- crictl pods ---" >&2
    crictl pods 2>&1 | tail -n 10 >&2 || true
    echo "--- crictl ps -a ---" >&2
    crictl ps -a 2>&1 | tail -n 20 >&2 || true
    local pod cid
    for pod in kube-apiserver kube-controller-manager kube-scheduler etcd; do
        cid=$(crictl ps -a 2>/dev/null | awk -v p="$pod" '$0 ~ p { print $1; exit }') || true
        if [ -n "$cid" ]; then
            echo "--- crictl logs $pod (tail) ---" >&2
            crictl logs --tail 20 "$cid" 2>&1 >&2 || true
        fi
    done
    echo "--- pause images (crictl images) ---" >&2
    crictl images 2>/dev/null | grep -i pause >&2 || true
    echo "--- config.toml sandbox/registry ---" >&2
    grep -nE 'sandbox|pinned_images|config_path|registry\.mirrors' /etc/containerd/config.toml 2>/dev/null | head -n 20 >&2 || true
    echo "--- journalctl -u kubelet (tail) ---" >&2
    journalctl -u kubelet -n 30 --no-pager 2>/dev/null >&2 || true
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

on_error() {
    local rc=$1 cmd=$2 line=$3
    echo "" >&2
    echo "[ERROR] setup-rhel.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    echo "        debug: sudo DEBUG=1 bash $0 <action> ..." >&2
    exit "$rc"
}

# dnf 优先，老系统回退 yum
PKG() {
    if command -v dnf >/dev/null 2>&1; then echo dnf; else echo yum; fi
}

# dnf 代际（4=dnf4，5+=dnf5）：Fedora 41+/RHEL 10 是 dnf5，Rocky/Alma 8/9 是 dnf4
# dnf4 首行是裸版本号（4.20.0）；dnf5 首行是 "dnf5 version 5.4.3.0"。
# 不能只认行首数字——dnf5 首行以工具名开头，旧写法 grep '^[0-9]+' 会误判成 dnf4。
dnf_major() {
    local line major=4
    line=$(LC_ALL=C "$(PKG)" --version 2>/dev/null | head -n1) || true
    if [[ $line =~ [Vv]ersion[[:space:]]+([0-9]+) ]]; then
        major=${BASH_REMATCH[1]}
    elif [[ $line =~ ^[[:space:]]*([0-9]+) ]]; then
        major=${BASH_REMATCH[1]}
    fi
    echo "$major"
}

# 绕过 repo 文件里 exclude=kubelet kubeadm kubectl 的版本锁（装卸都要显式绕）：
# dnf5 删了 --disableexcludes 旗标，等价配置走 --setopt=disable_excludes=<repoid>
# （k8s 官方 Fedora/RHEL10 文档即此写法）
excl_flags() {
    if [ "$(dnf_major)" -ge 5 ]; then
        echo "--setopt=disable_excludes=kubernetes"
    else
        echo "--disableexcludes=kubernetes"
    fi
}

# 升级子命令：dnf5 用 upgrade（update 别名不可靠），dnf4 保持 update 原行为
pkg_upgrade() {
    if [ "$(dnf_major)" -ge 5 ]; then "$(PKG)" upgrade "$@"; else "$(PKG)" update "$@"; fi
}

# 从 /etc/environment 读代理（setup-proxy.sh 写入的；sudo 会丢 export）
env_proxy() {
    grep -m1 -E '^https_proxy=' /etc/environment 2>/dev/null \
        | sed -E 's/^[^=]+=?"?([^"]*)"?.*/\1/'
}

# curl/wget 只认环境变量，sudo 下会丢——从 /etc/environment 补回来。
# 与 apt 系的 use_apt_proxy 对应：下载通道（docker-ce.repo、flannel.yml 等）必须走代理
use_env_proxy() {
    local p
    p=$(env_proxy || true)
    if [ -n "$p" ]; then
        export http_proxy="$p" https_proxy="$p"
        echo "Using proxy from /etc/environment for downloads: $p"
    fi
}

# ---------- 识别发行版 ----------
detect_distro() {
    [ -r /etc/os-release ] || die "/etc/os-release not found"
    . /etc/os-release
    DIST="${ID:-}"
    case $DIST in
        rocky|almalinux|rhel|centos|fedora) ;;
        *) die "Rocky/AlmaLinux/RHEL/CentOS/Fedora only, detected: $DIST ${VERSION_ID:-}" ;;
    esac
    MAJOR="${VERSION_ID%%.*}"
    [[ "$MAJOR" =~ ^[0-9]+$ ]] || die "Cannot parse VERSION_ID"
    if [ "$DIST" = "fedora" ]; then
        (( MAJOR >= 39 )) || die "Only Fedora 39+ supported (metalink layout)"
    else
        (( MAJOR >= 8 )) || die "Only RHEL-family 8+ supported (dnf era)"
    fi
}

# ---------- 镜像选择（菜单或参数） ----------
pick_mirror() {
    local input="$1" choice
    case "$input" in
        "")
            if [[ -t 0 ]]; then
                echo "Select mirror:"
                echo "  1) mirrors.aliyun.com             (Aliyun, default)"
                echo "  2) mirrors.tuna.tsinghua.edu.cn   (Tsinghua TUNA)"
                echo "  3) mirrors.ustc.edu.cn            (USTC)"
                echo "  4) keep official                  (no change)"
                read -r -p "Choice [1]: " choice || choice=""
                case "${choice:-1}" in
                    1|"") MIRROR="mirrors.aliyun.com" ;;
                    2)    MIRROR="mirrors.tuna.tsinghua.edu.cn" ;;
                    3)    MIRROR="mirrors.ustc.edu.cn" ;;
                    4)    MIRROR="" ;;
                    *)    die "Invalid choice: $choice" ;;
                esac
            else
                MIRROR="mirrors.aliyun.com"
                echo "Non-interactive session, using default mirror: $MIRROR"
            fi
            ;;
        1) MIRROR="mirrors.aliyun.com" ;;
        2) MIRROR="mirrors.tuna.tsinghua.edu.cn" ;;
        3) MIRROR="mirrors.ustc.edu.cn" ;;
        *) MIRROR="$input" ;;
    esac
}

# ---------- mirror: 基础仓库换源 ----------
do_mirror() {
    need_root "$@"
    detect_distro
    local arg="${1:-}"
    pick_mirror "$arg"
    if [ -z "$MIRROR" ]; then
        echo "Official repos kept, nothing to do."
        return 0
    fi

    local url_path
    case $DIST in
        rocky)
            url_path="rockylinux"
            ;;
        almalinux)
            url_path="almalinux"
            ;;
        fedora)
            url_path="fedora"
            ;;
        *)
            die "mirror switching supports Rocky/AlmaLinux/Fedora only (detected: $DIST)"
            ;;
    esac

    local bdir="/var/backups/rhel-config/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$bdir"
    cp -a /etc/yum.repos.d "$bdir/" 2>/dev/null || true
    [ -d /usr/share/dnf5/repos.d ] && cp -a /usr/share/dnf5/repos.d "$bdir/" 2>/dev/null || true
    echo "Backed up repo configs -> $bdir"

    if [ "$DIST" = "fedora" ]; then
        # Fedora 默认用 metalink；国内镜像统一走 /fedora/...，标准 repo 里
        # 已注释的 #baseurl=http://download.example/pub/fedora/linux 正是模板。
        # 只替换前缀，保留 $releasever/$basearch 变量与 gpgkey 配置。
        # Fedora 45+ 的 .repo 迁到 /usr/share/dnf5/repos.d，两处都兼容。
        local fed_files=() f
        for f in /etc/yum.repos.d/fedora.repo /etc/yum.repos.d/fedora-updates.repo \
                 /usr/share/dnf5/repos.d/fedora.repo /usr/share/dnf5/repos.d/fedora-updates.repo; do
            [ -f "$f" ] && fed_files+=("$f")
        done
        [ "${#fed_files[@]}" -gt 0 ] \
            || die "Fedora repo files not found (/etc/yum.repos.d or /usr/share/dnf5/repos.d)"
        sed -i.bak \
            -e 's|^metalink=|#metalink=|g' \
            -e "s|^#baseurl=http://download.example/pub/fedora/linux|baseurl=https://${MIRROR}/fedora|g" \
            "${fed_files[@]}"
        grep -q "^baseurl=https://${MIRROR}/fedora" "${fed_files[@]}" 2>/dev/null \
            || die "Fedora baseurl template not found in repo files (repo layout changed?)"
        # fedora-cisco-openh264 国内无镜像（阿里云/USTC/南大/TUNA 均不收录，2026-12 实测 404），
        # 留着启用时每次 dnf 都要等官方源超时 2-3 分钟——禁用（需要 H.264 解码且能出
        # 官方网的自行改回 enabled=1；换源前的配置在备份目录里有底）
        for f in /etc/yum.repos.d/fedora-cisco-openh264.repo \
                 /usr/share/dnf5/repos.d/fedora-cisco-openh264.repo; do
            if [ -f "$f" ]; then
                sed -i 's/^enabled=.*/enabled=0/' "$f"
                echo "[info] disabled fedora-cisco-openh264 (no domestic mirror; re-enable manually if needed)"
            fi
        done
    elif [ "$DIST" = "rocky" ]; then
        # 官方标准改法: 注释掉 mirrorlist，把 baseurl 指向国内镜像
        sed -i -e 's|^mirrorlist=|#mirrorlist=|g' \
            -e "s|^#baseurl=http://dl.rockylinux.org/\\\$contentdir|baseurl=https://${MIRROR}/rockylinux|g" \
            /etc/yum.repos.d/Rocky-*.repo
    else
        sed -i -e 's|^mirrorlist=|#mirrorlist=|g' \
            -e "s|^baseurl=https://repo.almalinux.org/almalinux|baseurl=https://${MIRROR}/almalinux|g" \
            /etc/yum.repos.d/almalinux*.repo
    fi

    echo "Switched base repos to https://${MIRROR}/${url_path}"
    "$(PKG)" clean all
    echo "Building cache ..."
    "$(PKG)" makecache
    echo "[ok] mirror applied. Test with: $(PKG) repolist"
}

# docker-ce.repo 的 URL：官方 /linux/<dir>/，镜像站 /docker-ce/linux/<dir>/。
# RHEL 系统一挂 centos 路径（Rocky/Alma 二进制兼容）；Fedora 走 fedora 路径——
# centos 路径下没有 fedora 的 $releasever 目录（44 等），直接套会 404。
# GUI 的"官方源"选项(4)会把 download.docker.com 当自定义域名传过来，特判回官方布局。
docker_ce_repo_url() {
    local dl_dir="centos"
    [ "${DIST:-}" = "fedora" ] && dl_dir="fedora"
    case ${MIRROR:-} in
        ""|download.docker.com)
            echo "https://download.docker.com/linux/${dl_dir}/docker-ce.repo" ;;
        *)
            echo "https://${MIRROR}/docker-ce/linux/${dl_dir}/docker-ce.repo" ;;
    esac
}

# ---------- docker ----------
do_docker() {
    need_root "$@"
    detect_distro
    local arg="" test=0
    while [ $# -gt 0 ]; do
        case $1 in
            --test) test=1 ;;
            *) arg=$1 ;;
        esac
        shift
    done
    pick_mirror "$arg"

    local repo_url
    repo_url=$(docker_ce_repo_url)

    echo "Fetching docker-ce repo: $repo_url"
    use_env_proxy
    curl --connect-timeout 5 --max-time 60 -fsSL "$repo_url" \
        -o /etc/yum.repos.d/docker-ce.repo \
        || die "download failed (proxy needed? check /etc/environment)"
    # 镜像站的 repo 文件已自带指向镜像站的 baseurl，官方文件本来就指官方——无需改写

    "$(PKG)" makecache
    "$(PKG)" install -y docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin

    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER:-}" != "root" ]; then
        usermod -aG docker "${SUDO_USER}" 2>/dev/null || true
        echo "Added ${SUDO_USER} to docker group - re-login to take effect"
    fi

    # 守护进程代理: 从 /etc/environment 读（有就配，没有跳过）
    local p
    p=$(env_proxy || true)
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

    if [ "$test" -eq 1 ]; then
        echo "== final test: docker run --rm hello-world =="
        if docker run --rm hello-world; then
            echo "[ok] full chain works"
        else
            echo "[warn] hello-world failed; check daemon proxy / registry reachability"
        fi
    fi
    echo ""
    echo "Docker $(docker --version | awk '{print $3}' | tr -d ,) installed."
    echo "Next: sudo bash $0 k8s   (if building a k8s node)"
}

# ---------- k8s: kubelet/kubeadm/kubectl ----------
# pkgs.k8s.io 官方 yum 源（幂等；install 与 k8s-update 共用）。
# exclude= 写在 repo 文件里 = 版本锁，装卸都须显式绕过（excl_flags 按 dnf 代际分派）
k8s_repo() {
    local series="$1"
    local base="https://pkgs.k8s.io/core:/stable:/v${series}/rpm"
    echo "Kubernetes yum repo (official pkgs.k8s.io, series v$series):"
    echo "  $base"
    cat > /etc/yum.repos.d/kubernetes.repo <<EOF
[kubernetes]
name=Kubernetes
baseurl=$base/
enabled=1
gpgcheck=1
gpgkey=$base/repodata/repomd.xml.key
exclude=kubelet kubeadm kubectl cri-tools
EOF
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

    "$(PKG)" makecache
    # exclude 已写在 repo 文件里，装卸都必须显式绕过（dnf5 走 setopt 等价配置）
    "$(PKG)" install -y kubelet kubeadm kubectl $(excl_flags)
    # cri-tools（crictl）：节点上排障第一工具（看 kubelet 管理的容器/静态 Pod）
    "$(PKG)" install -y cri-tools
    systemctl enable kubelet

    echo ""
    echo "[ok] kubelet/kubeadm/kubectl + cri-tools installed (versions held via repo exclude)"
    echo "Next: sudo bash $0 runtime   (configure containerd for kubeadm)"
}

# ---------- index-update: 只刷新软件源索引（高频轻操作，不做升级） ----------
do_index_update() {
    need_root "$@"
    detect_distro
    echo "Refreshing package index (dnf makecache) ..."
    "$(PKG)" makecache

    echo ""
    echo "[ok] package index refreshed (no packages upgraded)"
}

# ---------- update: 系统软件包更新（不含内核） ----------
do_update() {
    need_root "$@"
    detect_distro
    echo "Upgrading installed packages (kernel excluded; use 'kernel-update' for kernels) ..."
    "$(PKG)" -y --exclude='kernel*' --exclude='linux-firmware' upgrade

    echo ""
    echo "[ok] system packages upgraded (kernel untouched; run 'kernel-update' for kernels)"
}

# ---------- kernel-update: 更新内核（单独、计划内；需重启生效） ----------
do_kernel_update() {
    need_root "$@"
    detect_distro
    echo "Updating kernel packages ..."
    pkg_upgrade -y 'kernel*'

    echo ""
    echo "[ok] kernel updated. REBOOT REQUIRED to boot into it."
    echo "     Old kernels are kept (grub fallback available); reboot via the ops page."
}

# ---------- docker-update: 更新 Docker CE 到最新 ----------
do_docker_update() {
    need_root "$@"
    detect_distro
    echo "Upgrading Docker CE packages to latest ..."
    pkg_upgrade -y docker-ce docker-ce-cli containerd.io \
        || die "docker update failed (if Docker was not installed via this script, run 'docker' first)"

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

    "$(PKG)" makecache
    # exclude 同安装：升级必须显式绕过（dnf5 走 setopt + upgrade 子命令）
    pkg_upgrade -y kubelet kubeadm kubectl $(excl_flags)
    systemctl enable kubelet

    echo ""
    kubelet --version
    echo "[ok] k8s binaries updated"
    echo "Note: binaries only. Control-plane cluster upgrade still needs 'kubeadm upgrade apply' (controlled flow)"
}

# containerd 缺失或版本过旧时自动补齐：K8s 组按设计不强制依赖 Docker 组，
# 先试发行版自带的 containerd 包（要求版本达标），缺包/过旧再退到 docker-ce 源的 containerd.io。
ensure_containerd() {
    if command -v containerd >/dev/null 2>&1; then
        if containerd_version_ok; then
            return 0
        fi
        echo "containerd $(containerd_version) is too old for CRI v1 (need >= 1.7); upgrading to containerd.io ..."
    else
        echo "containerd not found; installing it ..."
        if "$(PKG)" install -y containerd >/dev/null 2>&1 \
            && command -v containerd >/dev/null 2>&1 \
            && containerd_version_ok; then
            echo "[ok] installed containerd from distro repo ($(containerd_version))"
            return 0
        fi
        if command -v containerd >/dev/null 2>&1; then
            echo "distro containerd $(containerd_version) is too old for CRI v1 (need >= 1.7)"
        fi
    fi

    MIRROR="${MIRROR:-mirrors.aliyun.com}"
    local repo_url
    repo_url=$(docker_ce_repo_url)
    echo "Fetching docker-ce repo for containerd.io: $repo_url"
    use_env_proxy
    curl --connect-timeout 5 --max-time 60 -fsSL "$repo_url" \
        -o /etc/yum.repos.d/docker-ce.repo \
        || die "download failed (proxy needed? check /etc/environment)"
    "$(PKG)" makecache
    if command -v containerd >/dev/null 2>&1 && ! containerd_version_ok; then
        echo "Removing old distro containerd before installing containerd.io ..."
        "$(PKG)" remove -y containerd >/dev/null 2>&1 || true
    fi
    "$(PKG)" install -y containerd.io
    command -v containerd >/dev/null 2>&1 \
        || die "containerd still not found after installing containerd.io"
    containerd_version_ok \
        || die "containerd $(containerd_version) is still too old for CRI v1 (need >= 1.7)"
    echo "[ok] installed containerd.io from docker-ce repo ($(containerd_version))"
}

# ---------- runtime: containerd 配置 ----------
do_runtime() {
    need_root "$@"
    detect_distro
    ensure_containerd

    mkdir -p /etc/containerd

    # 确定 kubeadm 该版本要求的 pause 镜像（如 registry.k8s.io/pause:3.10.2）：
    # containerd 2.x 用 pinned_images.sandbox、1.x 用 sandbox_image；若配置里还是
    # 模板默认版本，kubelet 起静态 Pod 时会去拉 registry.k8s.io（国内不可达），
    # 控制面起不来，kubeadm init 会报 create ClusterRoleBinding: context deadline exceeded
    local pause_ref="$PAUSE_IMAGE" pause_src pause_from_kubeadm=""
    if command -v kubeadm >/dev/null 2>&1; then
        pause_from_kubeadm=$(kubeadm config images list --image-repository registry.k8s.io 2>/dev/null \
            | grep -m1 '/pause:') || true
        [ -n "$pause_from_kubeadm" ] && pause_ref="$pause_from_kubeadm"
    fi
    pause_src=$(printf '%s' "$pause_ref" | sed 's#^registry.k8s.io#registry.aliyuncs.com/google_containers#')

    containerd config default > /etc/containerd/config.toml
    # 某些发行版/旧模板会显式禁用 CRI 插件（disabled_plugins = ["cri"]），
    # 会让 kubeadm 报 unknown service runtime.v1.RuntimeService；强制清空禁用列表
    sed -i -E 's/^[[:space:]]*disabled_plugins[[:space:]]*=.*/disabled_plugins = []/' /etc/containerd/config.toml
    sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' /etc/containerd/config.toml
    sed -i -E "s#^([[:space:]]*sandbox_image[[:space:]]*=[[:space:]]*).*#\1\"$pause_ref\"#" /etc/containerd/config.toml
    sed -i -E "s#^([[:space:]]*sandbox[[:space:]]*=[[:space:]]*).*#\1'$pause_ref'#" /etc/containerd/config.toml

    # kubeadm init/join 会把 sandbox/pinned sandbox 改写成 registry.k8s.io/<pause>（Google 制品库，
    # 内网代理到不了）——给 registry.k8s.io 配 aliyun 映射，改写后的拉取也落到可达仓库
    plugin_key='io.containerd.grpc.v1.cri'
    grep -q 'io.containerd.cri.v1.images' /etc/containerd/config.toml && plugin_key='io.containerd.cri.v1.images'
    fix_containerd_v3_mirror_conflict /etc/containerd/config.toml
    grep -q 'registry.mirrors."registry.k8s.io"' /etc/containerd/config.toml || cat >> /etc/containerd/config.toml <<EOF

[plugins."$plugin_key".registry.mirrors."registry.k8s.io"]
  endpoint = ["https://registry.aliyuncs.com/google_containers"]
EOF
    configure_docker_hub_mirror /etc/containerd/config.toml "$plugin_key"

    # 预拉 kubeadm 版本对应的 pause 并打上配置里用到的名字（及 kubeadm 可能改写的
    # registry.k8s.io 名）：本地命中后启动静态 Pod 完全不碰网络。
    # ctr 的拉取需要代理环境变量（containerd 进程有 drop-in，但 ctr 是独立进程）
    if command -v ctr >/dev/null 2>&1 && [ -n "$pause_src" ]; then
        local pp
        pp=$(env_proxy || true)
        [ -n "$pp" ] && export http_proxy="$pp" https_proxy="$pp"
        ctr -n k8s.io images inspect "$pause_src" >/dev/null 2>&1 || \
            ctr -n k8s.io images pull "$pause_src" >/dev/null 2>&1 || true
        if ctr -n k8s.io images tag "$pause_src" "$pause_ref" 2>/dev/null; then
            [ "$pause_ref" != "$PAUSE_IMAGE" ] && \
                ctr -n k8s.io images tag "$pause_src" "$PAUSE_IMAGE" >/dev/null 2>&1 || true
            echo "[ok] pause pre-pulled and tagged: $pause_ref"
        else
            echo "[warn] pause pre-pull failed (tag $pause_ref); kubelet may fail to start control-plane pods" >&2
        fi
    fi

    # 容器镜像拉取走 containerd(CRI)，不认 /etc/environment 的代理——有代理时注入
    # systemd drop-in（与 docker.service.d/proxy.conf 同源同款），否则 kubeadm init
    # 拉控制面镜像会 i/o timeout。NO_PROXY 带内网段（Go 系支持 CIDR），
    # 避免集群内部地址被代理劫持
    local p
    p=$(env_proxy || true)
    if [ -n "$p" ]; then
        mkdir -p /etc/systemd/system/containerd.service.d
        # EnvironmentFile 直接引用 /etc/environment（KEY=VALUE 格式天然兼容）：
        # http(s)_proxy/no_proxy 大小写 Go 系都认；且避开 systemd Environment=
        # 对 % 的 specifier 展开（代理密码 URL 编码里的 %21 会被吞）
        cat > /etc/systemd/system/containerd.service.d/proxy.conf <<EOF
[Service]
EnvironmentFile=-/etc/environment
EOF
        systemctl daemon-reload
        echo "[ok] containerd proxy -> /etc/systemd/system/containerd.service.d/proxy.conf (from /etc/environment)"
    fi

    systemctl daemon-reload || true
    systemctl enable containerd >/dev/null 2>&1 || true
    systemctl restart containerd
    if systemctl is-active --quiet docker; then
        systemctl restart docker
        echo "(docker restarted to re-attach to containerd)"
    fi
    verify_containerd_cri || exit 1
    echo "[ok] containerd configured: SystemdCgroup=true, sandbox=$pause_ref"
    echo "Next: sudo bash $0 init"
}

# 关 swap：本次 swapoff + fstab 注释；Fedora 等默认用 zram-generator 造 /dev/zram0
# （不在 fstab 里），swapoff 只管本次开机，清空生成器配置 + 关它的 unit，重启后 swap 才不复活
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
    echo "[ok] swap disabled (backup: /etc/fstab.k8s-bak)"
}

# ---------- init: 初始化控制平面 ----------
do_init() {
    need_root "$@"
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found - run: sudo bash $0 k8s"
    verify_containerd_cri || die "containerd CRI is not ready - run: sudo bash $0 runtime first"
    local advertise="" cidr="10.244.0.0/16" hostname=""
    local disable_swap=0 disable_fw=0 selinux=0
    while [ $# -gt 0 ]; do
        case $1 in
            -a) advertise=$2; shift ;;
            -c) cidr=$2; shift ;;
            --hostname) hostname=$2; shift ;;
            --disable-swap) disable_swap=1 ;;
            --disable-firewall) disable_fw=1 ;;
            --selinux-permissive) selinux=1 ;;
            *) die "init: unknown option $1" ;;
        esac
        shift
    done

    # 节点名即 k8s Node 名（幂等，见 set_hostname）
    set_hostname "$hostname"

    # RHEL 系特有: firewalld 默认开启，会拦 6443/10250 等端口
    if systemctl is-active --quiet firewalld 2>/dev/null; then
        if [ "$disable_fw" -eq 1 ]; then
            systemctl disable --now firewalld
            echo "[ok] firewalld disabled"
        else
            die "firewalld is ACTIVE and would block k8s ports (6443/10250/...). Re-run with --disable-firewall (lab) or open the ports yourself"
        fi
    fi

    # RHEL 系特有: SELinux 默认 Enforcing，kubeadm 官方建议 permissive
    if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce)" = "Enforcing" ]; then
        if [ "$selinux" -eq 1 ]; then
            setenforce 0
            sed -i.bak -E 's/^SELINUX=enforcing/SELINUX=permissive/' /etc/selinux/config 2>/dev/null || true
            echo "[ok] SELinux set to permissive (runtime + config)"
        else
            die "SELinux is Enforcing. Re-run with --selinux-permissive (lab) or configure policies yourself"
        fi
    fi

    # swap: 复用公共函数（swapoff + fstab + zram-generator）
    if [ -n "$(LC_ALL=C swapon --show 2>/dev/null)" ]; then
        if [ "$disable_swap" -eq 1 ]; then
            disable_swap_permanent
        else
            die "swap is ON. Re-run with --disable-swap"
        fi
    fi

    # 内核前置（与 node-prep 同款 helper：overlay/br_netfilter + ip_forward 等）
    k8s_kernel_sysctl

    local extra=()
    [ -n "$advertise" ] && extra+=(--apiserver-advertise-address "$advertise")

    echo "Initializing control plane (images from $IMAGE_REPO, pod CIDR $cidr) ..."
    echo "This downloads ~300 MB of images - takes several minutes."
    if ! kubeadm init --image-repository "$IMAGE_REPO" --pod-network-cidr "$cidr" "${extra[@]+${extra[@]}}"; then
        echo "[ERROR] kubeadm init failed - diagnostics below" >&2
        dump_kube_init_diag || true
        die "kubeadm init failed; fix the cause above, then run 'sudo bash $0 reset -y' before retrying init"
    fi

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
    echo "  1) sudo bash $0 cni      (flannel | calico)"
    echo "  2) kubectl get nodes     (Ready after CNI)"
    echo "  3) workers: mirror + k8s + runtime (docker optional), then: sudo bash $0 join"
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
    "$(PKG)" install -y containernetworking-plugins >/dev/null
    # Fedora 的包把插件放在 /usr/libexec/cni，kubelet 默认目录是 /opt/cni/bin
    if [ -d /usr/libexec/cni ]; then
        cp -a /usr/libexec/cni/* "$dir/" 2>/dev/null || true
    fi
    if [ -e "$dir/loopback" ]; then
        echo "[ok] cni binaries installed -> $dir"
    else
        echo "[warn] cni binaries not found in $dir (loopback missing)"
    fi
    return 0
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

    use_env_proxy
    local f

    # CNI 插件二进制（同 node-prep；缺失会让所有非 hostNetwork Pod 卡 ContainerCreating）
    cni_binaries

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
        [ -n "$ok" ] || die "download failed: all flannel manifest sources unreachable (proxy? check /etc/environment)"
        sed -i "s|\"Network\": \"10\.244\.0\.0/16\"|\"Network\": \"${cidr}\"|" "$f"
        grep -Fq "\"Network\": \"${cidr}\"" "$f" \
            || die "flannel CIDR patch failed (manifest layout changed?)"
        # 镜像换 Docker Hub 官方仓库：官方清单的 flannel 镜像历经
        # docker.io/rancher/mirrored-* 与 ghcr.io/flannel-io 两代；
        # ghcr.io 在 Docker Hub 上的官方镜像名是 flannel/flannel 与
        # flannel/flannel-cni-plugin（tag 一致），注意 cni-plugin 规则要先匹配，
        # 否则会被通用的 flannel 前缀规则截断
        sed -i \
            -e 's|docker.io/rancher/mirrored-flannelcni-flannel-cni-plugin|docker.io/flannel/flannel-cni-plugin|g' \
            -e 's|docker.io/rancher/mirrored-flannelcni-flannel|docker.io/flannel/flannel|g' \
            -e 's|ghcr.io/flannel-io/flannel-cni-plugin|docker.io/flannel/flannel-cni-plugin|g' \
            -e 's|ghcr.io/flannel-io/flannel|docker.io/flannel/flannel|g' \
            "$f"
        grep -Fq "docker.io/flannel/flannel" "$f" \
            || echo "[warn] flannel image mirror sed missed (manifest layout changed?)"
        kubectl apply -f "$f"
        echo ""
        echo "[ok] flannel applied (pod CIDR $cidr). Verify: kubectl get nodes"
    else
        f=/tmp/calico.yaml
        curl --connect-timeout 5 --max-time 60 -fsSL "$CALICO_URL" -o "$f" \
            || die "download failed: $CALICO_URL (needs proxy; check /etc/environment)"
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

# ---------- join / status / reset ----------
do_join() {
    need_root "$@"
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    echo "Run this ON EACH WORKER node (workers need: mirror + k8s + runtime; docker optional):"
    kubeadm token create --print-join-command
}

do_status() {
    export_kube_noproxy
    command -v kubectl >/dev/null 2>&1 || die "kubectl not found"
    systemctl is-active --quiet kubelet && echo "kubelet: running" || echo "kubelet: NOT running"
    kubectl get nodes -o wide 2>/dev/null || echo "kubectl: cluster not reachable (init done?)"
}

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
    echo "This will DESTROY the cluster on this node."
    if [ "$assume" -eq 1 ]; then
        echo "Non-interactive run confirmed via -y."
    elif [[ -t 0 ]]; then
        read -r -p "Type 'reset' to confirm: " reply
        [ "$reply" = "reset" ] || die "Cancelled"
    else
        die "Non-interactive; add -y to confirm"
    fi
    kubeadm reset -f
    echo "[ok] cluster reset. Leftovers: rm -rf ~/.kube /etc/cni/net.d ; iptables flush if needed"
}

# ---------- 主流程 ----------
usage() {
    echo "setup-rhel.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-rhel.sh <action> [options]

  mirror [1|2|3|host]  switch base repos to a domestic mirror (Rocky/Alma/Fedora)
  docker [1|2|3|host] [--test]   install Docker CE (+containerd.io)
  k8s [-k 1.34]        install kubelet/kubeadm/kubectl (pkgs.k8s.io repo; dnf4/dnf5 auto)
  index-update         refresh package index only (no upgrades; safe to run often)
  update               upgrade all packages (kernel excluded)
  kernel-update        upgrade the kernel packages (REBOOT required)
  docker-update        upgrade Docker CE packages to latest
  k8s-update [-k 1.34] upgrade kubelet/kubeadm/kubectl (in-series patch or new series)
  runtime              configure containerd (installs it if missing; SystemdCgroup + China pause image)
  node-prep [-n NAME] [--disable-swap]  worker/次节点前置: set hostname (k8s Node name) + disable swap
  init [-a IP] [-c CIDR] [--hostname N] [--disable-swap] [--disable-firewall] [--selinux-permissive]
  cni [flannel|calico]  apply CNI (default flannel; calico = NetworkPolicy; pod CIDR auto-read)
  join                 print worker join command
  status               show nodes and kubelet state
  reset [-y]           destroy the cluster on this node
  version | help

Typical flow: mirror -> k8s -> runtime -> init -> cni -> status   (add docker only if you need Docker)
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
        version|-V|--version) echo "setup-rhel.sh v$VERSION" ;;
        help|-h|--help) usage ;;
        *)       usage; die "unknown action: $action" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
