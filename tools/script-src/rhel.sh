
on_error() {
    local rc=$1 cmd=$2 line=$3
    log_fail_resolve "$cmd" "$line" "${FUNCNAME[1]:-main}"
    cmd="$LOG_FAIL_CMD"; line="$LOG_FAIL_LINE"
    log_on_error "$rc" "$cmd" "$line"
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

# 元数据新鲜度（跨操作持久）：pkg_refresh 成功后写 stamp；pkg_install 前 stamp 缺失/
# 过 TTL 就自动补刷。dnf/yum 有懒刷新（元数据缺失/过期时事务前自动拉取），固定补刷
# 覆盖「mirror 刚换/仓库刚加而未过期」的窗口，并与 deb 家族 apt_install 同一套心智模型。
# GUI 每个操作是一次独立脚本运行，进程内标记活不过单次运行——stamp 让 TTL 内的后续
# 操作（连跑队列、升级链）不再重付全量刷新；路径与 TTL 可环境变量覆盖，TTL=0 退化为
# 每次都刷。刷新失败不阻断安装（靠已有元数据装包），stamp 不写入、下一条 pkg_install 重试。
PKG_INDEX_STAMP="${PKG_INDEX_STAMP:-/var/tmp/.tools-pkg-index.stamp}"
PKG_INDEX_TTL="${PKG_INDEX_TTL:-600}"
pkg_index_fresh() {
    stamp_fresh "$PKG_INDEX_STAMP" "$PKG_INDEX_TTL"
}
pkg_refresh() {
    "$(PKG)" makecache && stamp_write "$PKG_INDEX_STAMP"
}
pkg_install() {
    if ! pkg_index_fresh; then
        pkg_refresh || log_warn "package metadata refresh failed - continuing with existing metadata"
    fi
    "$(PKG)" install -y "$@"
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

# precheck 的下载代理来源：/etc/environment 里的代理（与 use_env_proxy 同源）
precheck_load_proxy() {
# 跨片段变量：common.sh 的 precheck 读取
# shellcheck disable=SC2034
    PRECHECK_PROXY=$(env_proxy || true)
}

# ---------- 识别发行版 ----------
detect_distro() {
    local os_release="${OS_RELEASE_FILE:-/etc/os-release}"
    [ -r "$os_release" ] || die "$os_release not found"
    # shellcheck disable=SC1090
    . "$os_release"
    DIST="${ID:-}"
    # 能力/血统探测：ID_LIKE 含 rhel/fedora/centos 的衍生版（openEuler/Anolis/麒麟/UOS…）
    # 与白名单 ID 等价放行；ID 只用于显示与镜像站选择。
    # openEuler 25.09 起 os-release 没有 ID_LIKE，必须显式认 ID=openEuler。
    case " ${ID_LIKE:-} " in
        *" rhel "*|*" fedora "*|*" centos "*) ;;
        *)
            case $DIST in
                rocky|almalinux|rhel|centos|fedora|openEuler) ;;
                *) die "Rocky/AlmaLinux/RHEL/CentOS/Fedora/openEuler only, detected: $DIST ${VERSION_ID:-}" ;;
            esac
            ;;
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

# openEuler 的仓库映射：官方 repo.openeuler.org/<版本>/...，国内镜像站是 <mirror>/openeuler/<版本>/...
# 没有 ID_LIKE 的 25.09 也走这里；仓库里没有官方 docker-ce 源（③ 仓库映射表后置）。
openeuler_repo_rewrite() { # $1=repo 文件 $2=镜像站 host
    local f="$1" mirror="$2"
    [ -f "$f" ] || return 1
    sed -i -e "s|^baseurl=https\?://repo\.openeuler\.org/|baseurl=https://${mirror}/openeuler/|g" "$f"
    grep -q "^baseurl=https://${mirror}/openeuler/" "$f"
}

# openEuler 上装容器运行时的动作先拒绝（选型未拍板，见 docs/openEuler容器运行时选型调研.md）
openEuler_unsupported() { # $1=动作名
    case "${DIST:-}" in
        openEuler|openeuler)
            die "$1 is not supported yet on openEuler: container runtime choice is pending (see docs/openEuler容器运行时选型调研.md); install the runtime manually or use a supported distro" ;;
    esac
    return 0
}

# ---------- mirror: 基础仓库换源 ----------
do_mirror() {
    need_root
    detect_distro
    local arg="${1:-}"
    pick_mirror "$arg"
    if [ -z "$MIRROR" ]; then
        echo "Official repos kept, nothing to do."
        return 0
    fi

    local url_path repo_dir bdir
    repo_dir="${RHEL_REPO_DIR:-/etc/yum.repos.d}"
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
        openEuler|openeuler)
            url_path="openeuler"
            ;;
        *)
            die "mirror switching supports Rocky/AlmaLinux/Fedora/openEuler only (detected: $DIST)"
            ;;
    esac

    bdir="${RHEL_BACKUP_ROOT:-/var/backups/rhel-config}/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$bdir"
    cp -a "$repo_dir" "$bdir/" 2>/dev/null || true
    [ -d /usr/share/dnf5/repos.d ] && cp -a /usr/share/dnf5/repos.d "$bdir/" 2>/dev/null || true
    echo "Backed up repo configs -> $bdir"
    log_chg "backup" "$repo_dir" "$bdir"

    if [ "$DIST" = "fedora" ]; then
        # Fedora 默认用 metalink；国内镜像统一走 /fedora/...，标准 repo 里
        # 已注释的 #baseurl=http://download.example/pub/fedora/linux 正是模板。
        # 只替换前缀，保留 $releasever/$basearch 变量与 gpgkey 配置。
        # Fedora 45+ 的 .repo 迁到 /usr/share/dnf5/repos.d，两处都兼容。
        local fed_files=() f
        for f in "$repo_dir/fedora.repo" "$repo_dir/fedora-updates.repo" \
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
        for f in "$repo_dir/fedora-cisco-openh264.repo" \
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
            "$repo_dir"/Rocky-*.repo
    elif [ "$DIST" = "openEuler" ] || [ "$DIST" = "openeuler" ]; then
        # openEuler.repo 的 baseurl 指向 repo.openeuler.org/<版本>/...（不带 $releasever）；
        # 国内镜像站统一多一级 /openeuler/。没有命中任何行就当布局变了，明确报错
        openeuler_repo_rewrite "$repo_dir/openEuler.repo" "$MIRROR" \
            || die "openEuler repo rewrite failed ($repo_dir/openEuler.repo: no repo.openeuler.org baseurl found)"
        echo "[info] openEuler repos -> https://${MIRROR}/openeuler/"
    else
        sed -i -e 's|^mirrorlist=|#mirrorlist=|g' \
            -e "s|^baseurl=https://repo.almalinux.org/almalinux|baseurl=https://${MIRROR}/almalinux|g" \
            "$repo_dir"/almalinux*.repo
    fi

    echo "Switched base repos to https://${MIRROR}/${url_path}"
    "$(PKG)" clean all
    echo "Building cache ..."
    pkg_refresh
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
    need_root
    detect_distro
    openEuler_unsupported "docker"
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
    log_net "download docker-ce repo file" curl --connect-timeout 5 --max-time 60 -fsSL "$repo_url" \
        -o /etc/yum.repos.d/docker-ce.repo \
        || die "download failed (proxy needed? check /etc/environment)"
    # 镜像站的 repo 文件已自带指向镜像站的 baseurl，官方文件本来就指官方——无需改写

    pkg_refresh
    log_net "dnf install docker-ce" pkg_install docker-ce docker-ce-cli containerd.io \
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
# pkgs.k8s.io yum 源文件路径（测试可通过环境变量重定向到临时目录）
K8S_YUM_REPO="${K8S_YUM_REPO:-/etc/yum.repos.d/kubernetes.repo}"

k8s_repo() {
    local series="$1"
    local base="https://pkgs.k8s.io/core:/stable:/v${series}/rpm"
    echo "Kubernetes yum repo (official pkgs.k8s.io, series v$series):"
    echo "  $base"
    mkdir -p "$(dirname "$K8S_YUM_REPO")"
    log_chg "write" "$K8S_YUM_REPO" "base: $base"
    cat > "$K8S_YUM_REPO" <<EOF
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
    need_root
    detect_distro
    # openEuler：没有可选的容器运行时，装了 kubelet 也只能空转，到 init 才被拒。提前拒绝，别留半套配置
    openEuler_unsupported "k8s"
    local series="$K8S_SERIES_DEFAULT"
    while [ $# -gt 0 ]; do
        case $1 in
            -k) series=$2; shift ;;
            *) die "k8s: unknown option $1" ;;
        esac
        shift
    done

    k8s_repo "$series"

    pkg_refresh
    # exclude 已写在 repo 文件里，装卸都必须显式绕过（dnf5 走 setopt 等价配置）
    log_net "dnf install k8s packages" pkg_install kubelet kubeadm kubectl "$(excl_flags)"
    # cri-tools（crictl）：节点上排障第一工具（看 kubelet 管理的容器/静态 Pod）
    log_net "dnf install cri-tools" pkg_install cri-tools
    systemctl enable kubelet

    echo ""
    echo "[ok] kubelet/kubeadm/kubectl + cri-tools installed (versions held via repo exclude)"
    echo "Next: sudo bash $0 containerd-install && sudo bash $0 containerd-config"
}

# ---------- index-update: 只刷新软件源索引（高频轻操作，不做升级） ----------
do_index_update() {
    need_root
    detect_distro
    echo "Refreshing package index (dnf makecache) ..."
    pkg_refresh

    echo ""
    echo "[ok] package index refreshed (no packages upgraded)"
}

# ---------- update: 系统软件包更新（不含内核） ----------
do_update() {
    need_root
    detect_distro
    echo "Upgrading installed packages (kernel excluded; use 'kernel-update' for kernels) ..."
    log_net "dnf upgrade" "$(PKG)" -y --exclude='kernel*' --exclude='linux-firmware' upgrade

    echo ""
    echo "[ok] system packages upgraded (kernel untouched; run 'kernel-update' for kernels)"
}

# ---------- kernel-update: 更新内核（单独、计划内；需重启生效） ----------
do_kernel_update() {
    need_root
    detect_distro
    echo "Updating kernel packages ..."
    # 内核+固件几百 MB：走 log_net（心跳喂 GUI 无输出看门狗），与 sys-update 同口径
    log_net "dnf upgrade kernel" pkg_upgrade -y 'kernel*'

    echo ""
    echo "[ok] kernel updated. REBOOT REQUIRED to boot into it."
    echo "     Old kernels are kept (grub fallback available); reboot via the ops page."
}

# ---------- docker-update: 更新 Docker CE 到最新 ----------
do_docker_update() {
    need_root
    detect_distro
    openEuler_unsupported "docker-update"
    echo "Upgrading Docker CE packages to latest ..."
    log_net "dnf upgrade docker-ce" pkg_upgrade -y docker-ce docker-ce-cli containerd.io \
        || die "docker update failed (if Docker was not installed via this script, run 'docker' first)"

    echo ""
    docker -v
    echo "[ok] Docker updated (daemon restarts automatically; containers recover per restart policy)"
}

# ---------- k8s-update: kubelet/kubeadm/kubectl 系列内补丁升级 ----------
do_k8s_update() {
    need_root
    detect_distro
    openEuler_unsupported "k8s-update"
    local series="$K8S_SERIES_DEFAULT"
    while [ $# -gt 0 ]; do
        case $1 in
            -k) series=$2; shift ;;
            *) die "k8s-update: unknown option $1" ;;
        esac
        shift
    done

    # 跨 minor 闸（手册 9.3 禁区 / 改进文档 §7.3-3）：与 deb 家族对称。本机已装 kubeadm
    # 且其系列 != 目标系列就拒绝——先装新系列包会让 kubelet 越过 apiserver（违反版本偏差）。
    # 跨 minor 必须走 k8s-ops.sh 的升级链（repo-switch -> upgrade-precheck -> upgrade-control
    # -> upgrade-node）；本机还没装 kubeadm（首次装机）不拦。
    if command -v kubeadm >/dev/null 2>&1; then
        local cur_series
        cur_series=$(kubeadm version -o short 2>/dev/null | awk -F. '{print $1"."$2}')
        if [ -n "$cur_series" ] && [ "$cur_series" != "v$series" ]; then
            die "k8s-update refuses to cross minors: installed kubeadm is $cur_series, -k targets v$series. \
Use the k8s-ops.sh upgrade flow instead (repo-switch -> upgrade-precheck -> upgrade-control -> upgrade-node); \
k8s-update only installs patch updates within the installed series"
        fi
    fi

    k8s_repo "$series"

    pkg_refresh
    # exclude 同安装：升级必须显式绕过（dnf5 走 setopt + upgrade 子命令）
    pkg_upgrade -y kubelet kubeadm kubectl "$(excl_flags)"
    systemctl enable kubelet

    echo ""
    kubelet --version
    echo "[ok] k8s binaries updated"
    echo "Note: binaries only. Control-plane cluster upgrade still needs 'kubeadm upgrade apply' (controlled flow)"
}

# ---------- repo-switch: 只把 pkgs.k8s.io 源切到目标系列并刷新索引，不动任何包 ----------
# 手册 5.0.1：跨 minor 升级的第一步是【每个节点】切本机源。本脚本只在自己所在的节点上运行，
# 其余节点的源靠 GUI 逐台下发或照手册手工。装包不在这里：跨 minor 走 k8s-ops.sh 升级链
# （k8s-update 的闸会拦），系列内补丁走 k8s-update。源文件写法复用 k8s_repo，不另抄一份。
do_repo_switch() {
    need_root
    detect_distro
    local series="$K8S_SERIES_DEFAULT"
    while [ $# -gt 0 ]; do
        case $1 in
            -k) series=$2; shift ;;
            *) die "repo-switch: unknown option $1" ;;
        esac
        shift
    done

    k8s_repo "$series"
    pkg_refresh

    # 提示源与已装二进制的偏差（跨 minor 升级中间态属于预期，不算失败）
    if command -v kubeadm >/dev/null 2>&1; then
        local cur_series
        cur_series=$(kubeadm version -o short 2>/dev/null | awk -F. '{print $1"."$2}')
        if [ -n "$cur_series" ] && [ "$cur_series" != "v$series" ]; then
            echo "[warn] repo now points to v$series but installed binaries are $cur_series \
(expected while staging a minor upgrade; packages move only via the k8s-ops.sh upgrade flow)"
        fi
    fi
    echo "[ok] kubernetes repo switched to v$series (no packages installed or removed)"
    echo "[STATUS] changed"
}

# containerd 缺失或版本过旧时自动补齐：K8s 组按设计不强制依赖 Docker 组，
# 先试发行版自带的 containerd 包（要求版本达标），缺包/过旧再退到 docker-ce 源的 containerd.io。
ensure_containerd() {
    if command -v containerd >/dev/null 2>&1; then
        if containerd_version_ok; then
            [ -n "${CONTAINERD_EOL_WARN:-}" ] && echo "[warn] $CONTAINERD_EOL_WARN"
            return 0
        fi
        echo "containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC); upgrading to containerd.io ..."
    else
        # 发行版仓库里的 containerd 在 openEuler 上是 1.6.x，装了也达标不了：别先装再拒
        openEuler_unsupported "containerd"
        echo "containerd not found; installing it ..."
        if log_net "dnf install containerd" pkg_install containerd \
            && command -v containerd >/dev/null 2>&1 \
            && containerd_version_ok; then
            echo "[ok] installed containerd from distro repo ($(containerd_version))"
            return 0
        fi
        if command -v containerd >/dev/null 2>&1; then
            echo "distro containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC)"
        fi
    fi

    # 走到这里说明本机要装/升级 containerd 才能达标。已有达标的 containerd（手工装的也算）在上面就返回了，
    # 所以 openEuler 上的拒绝只拦「我们要动手装」这一步，和提示语「install the runtime manually」一致
    openEuler_unsupported "containerd"
    MIRROR="${MIRROR:-mirrors.aliyun.com}"
    local repo_url
    repo_url=$(docker_ce_repo_url)
    echo "Fetching docker-ce repo for containerd.io: $repo_url"
    use_env_proxy
    log_net "download docker-ce repo file" curl --connect-timeout 5 --max-time 60 -fsSL "$repo_url" \
        -o /etc/yum.repos.d/docker-ce.repo \
        || die "download failed (proxy needed? check /etc/environment)"
    pkg_refresh
    if command -v containerd >/dev/null 2>&1 && ! containerd_version_ok; then
        echo "Removing old distro containerd before installing containerd.io ..."
        log_try "dnf remove containerd" "$(PKG)" remove -y containerd
    fi
    log_net "dnf install containerd.io" pkg_install containerd.io
    command -v containerd >/dev/null 2>&1 \
        || die "containerd still not found after installing containerd.io"
    containerd_version_ok \
        || die "containerd $(containerd_version) is still too old (need $CONTAINERD_REQ_DESC)"
    echo "[ok] installed containerd.io from docker-ce repo ($(containerd_version))"
}

# ---------- containerd-install: 只负责安装/升级 containerd（门槛见 containerd_version_ok） ----------
do_containerd_install() {
    need_root
    detect_distro
    openEuler_unsupported "containerd-install"
    if command -v containerd >/dev/null 2>&1 && ! containerd_version_ok; then
        echo "[ERROR] containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC); upgrading to containerd.io ..."
    fi
    ensure_containerd
    echo "[ok] containerd $(containerd_version) ready ($CONTAINERD_REQ_DESC)"
}

# ---------- containerd-config: containerd 配置（certs.d 机制；不负责安装、代理 drop-in、镜像源） ----------
do_containerd_config() {
    need_root
    detect_distro
    openEuler_unsupported "containerd-config"
    command -v containerd >/dev/null 2>&1 \
        || die "containerd not found - run 'containerd-install' first"
    containerd_version_ok \
        || die "containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC) - run 'containerd-install' first"

    local cfg="/etc/containerd/config.toml"
    local certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
    local backup_dir
    backup_dir="/var/backups/rhel-config/$(date +%Y%m%d-%H%M%S)"
    mkdir -p /etc/containerd "$certs_dir" "$backup_dir"
    [ -f "$cfg" ] && cp -a "$cfg" "$backup_dir/" || true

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

    # 增量配置：已有 config.toml 只修必要字段，不整份覆盖；旧式 registry.mirrors
    # 先迁移到 certs.d 再移除，并启用 config_path（2.x 中两者互斥）
    if [ ! -f "$cfg" ]; then
        containerd config default > "$cfg"
        log_chg "write" "$cfg" "generated default"
    fi
    sed -i -E 's/^[[:space:]]*disabled_plugins[[:space:]]*=.*/disabled_plugins = []/' "$cfg"
    sed -i 's/SystemdCgroup = false/SystemdCgroup = true/g' "$cfg"
    sed -i -E "s#^([[:space:]]*sandbox_image[[:space:]]*=[[:space:]]*).*#\1\"$pause_ref\"#" "$cfg"
    sed -i -E "s#^([[:space:]]*sandbox[[:space:]]*=[[:space:]]*).*#\1'$pause_ref'#" "$cfg"
    migrate_containerd_mirrors "$cfg" "$certs_dir"
    enable_containerd_certs_d "$cfg" "$certs_dir"

    # 镜像源（certs.d/docker.io、certs.d/registry.k8s.io）全部由「设置公共加速器」写，
    # 这里只负责把 config_path 开关和基础参数配好；仅旧式 registry.mirrors 迁移时会写缺失的
    # hosts.toml。CRI 拉镜像（kubelet）走 containerd daemon——daemon 不读当前 shell 的
    # export，代理 drop-in 由 K8s 组「容器代理配置」卡（setup-proxy.sh containerd）显式写入；
    # 而 pause 预拉走 ctr 客户端（prepull_pause_image 自己从 /etc/environment 注入代理），
    # 两条出网通道不同、依赖也不同。

    # 先让新配置重启生效，再预拉 pause：预拉由 ctr 客户端出网（见 prepull_pause_image），
    # 不依赖 daemon 的 drop-in；drop-in 是给 CRI（kubelet）后续拉镜像用的
    systemctl daemon-reload || true
    systemctl enable containerd >/dev/null 2>&1 || true
    systemctl restart containerd
    verify_containerd_cri || exit 1

    # 预拉 kubeadm 版本对应的 pause 并打上配置里用到的名字（及 kubeadm 可能改写的
    # registry.k8s.io 名）：本地命中后启动静态 Pod 完全不碰网络。
    # 核心 sandbox 镜像拉不到必须让本步骤失败，否则批量会显示成功、worker join 后全是 NotReady。
    prepull_pause_image "$pause_ref" "$pause_src" \
        || die "pause image pre-pull failed ($pause_ref): kubelet on this node cannot create pod sandboxes; fix network/proxy and re-run containerd-config"

    if systemctl is-active --quiet docker; then
        systemctl restart docker
        echo "(docker restarted to re-attach to containerd)"
    fi
    echo "[ok] containerd configured: SystemdCgroup=true, sandbox=$pause_ref, certs.d=$certs_dir"
    echo "Next: '设置公共加速器' (必做, 配 docker.io mirror) / '设置私服接入' (按需),"
    echo "      proxy apply + 'bash setup-proxy.sh containerd' (only if containers need outbound net), then: sudo bash $0 init"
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
    need_root
    detect_distro
    # openEuler：init 之前就给准确的原因，而不是走到 verify_containerd_cri 才说 CRI 没就绪
    openEuler_unsupported "k8s"
    local k8s_etc="${K8S_ETC_DIR:-/etc/kubernetes}"
    if [ -e "$k8s_etc/admin.conf" ] || [ -e "$k8s_etc/manifests/kube-apiserver.yaml" ]; then
        die "existing control-plane state found in $k8s_etc - refusing to init (if a cluster is already running, skip init; only run 'sudo bash $0 reset -y' if you intend to destroy and re-init)"
    fi
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found - run: sudo bash $0 k8s"
    verify_containerd_cri || die "containerd CRI is not ready - run: sudo bash $0 containerd-config first"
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
    if ! log_net "kubeadm init" kubeadm init --image-repository "$IMAGE_REPO" --pod-network-cidr "$cidr" "${extra[@]+${extra[@]}}"; then
        echo "[ERROR] kubeadm init failed - diagnostics below" >&2
        dump_kube_init_diag || true
        die "kubeadm init failed; fix the cause above, then run 'sudo bash $0 reset -y' before retrying init"
    fi

    local home
    home=$(getent passwd "${SUDO_USER:-root}" | cut -d: -f6)
    mkdir -p "$HOME/.kube"
    cp -a "$k8s_etc/admin.conf" "$HOME/.kube/config"
    chown "$(id -u):$(id -g)" "$HOME/.kube/config"
    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER:-}" != "root" ] && [ -n "$home" ]; then
        sudo -u "${SUDO_USER}" mkdir -p "$home/.kube" 2>/dev/null || true
        cp -a "$k8s_etc/admin.conf" "$home/.kube/config"
        chown -R "${SUDO_USER}:${SUDO_USER}" "$home/.kube"
    fi

    echo ""
    # 安全基线（S1）：apiserver 审计日志 + kubelet readOnlyPort=0（--anonymous-auth 不动，见 apply_k8s_hardening）
    if apply_k8s_hardening; then
        if [ "${K8S_HARDEN_CHANGED:-0}" = "1" ]; then
            echo "[ok] security baseline applied (apiserver audit log, kubelet readOnlyPort=0)"
        fi
    else
        log_warn "post-init hardening incomplete - check [warn] lines above"
    fi
    echo "[ok] control plane initialized. Next:"
    echo "  1) sudo bash $0 cni      (flannel | calico)"
    echo "  2) kubectl get nodes     (Ready after CNI)"
    echo "  3) workers: mirror + k8s + containerd-install + containerd-config (docker optional), then: sudo bash $0 join"
}

# CNI 插件二进制（loopback/bridge/portmap/host-local...）部署到 /opt/cni/bin：
# 新版 flannel 清单移除了 install-cni 头容器，缺失会让所有非 hostNetwork Pod
# 卡在 ContainerCreating（loopback plugin not found）
cni_binaries() {
    local dir="${CNI_BIN_DIR:-/opt/cni/bin}"
    mkdir -p "$dir"
    if [ -e "$dir/loopback" ]; then
        echo "[ok] cni binaries already in $dir"
    else
        log_net "dnf install containernetworking-plugins" pkg_install containernetworking-plugins
        # Fedora 的包把插件放在 /usr/libexec/cni，kubelet 默认目录是 /opt/cni/bin
        local src="${CNI_SRC_DIR:-/usr/libexec/cni}"
        if [ -d "$src" ]; then
            cp -a "$src"/* "$dir/" 2>/dev/null || true
        fi
        if [ -e "$dir/loopback" ]; then
            echo "[ok] cni binaries installed -> $dir"
        else
            echo "[warn] cni binaries not found in $dir (loopback missing)"
        fi
    fi
    # /opt/cni/bin 就绪不代表 containerd 找得到：CRI 读 config.toml 的 bin_dir
    # （Fedora 默认 /usr/libexec/cni），按生效路径镜像一份
    mirror_cni_to_bin_dir
    return 0
}

# 支持可选的 flannel|calico 与 -c CIDR 参数（GUI/手动调用可覆盖默认）
# shellcheck disable=SC2120
do_cni() {
    need_root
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
        f="${K8S_MANIFEST_TMP:-/tmp}/kube-flannel.yml"
        # 多源回退：企业代理对 raw.githubusercontent.com 常超时/白名单拦截，
        # 依次试 官方源(走代理) → gitee 镜像(直连) → ghproxy 加速(直连)
        # 三个源都钉 CNI_FLANNEL_TAG（S4：不跟 master；字节经 SHA256 校验）
        local urls=(
            "https://raw.githubusercontent.com/flannel-io/flannel/${CNI_FLANNEL_TAG}/Documentation/kube-flannel.yml"
            "https://gitee.com/mirrors/flannel/raw/${CNI_FLANNEL_TAG}/Documentation/kube-flannel.yml"
            "https://ghfast.top/https://raw.githubusercontent.com/flannel-io/flannel/${CNI_FLANNEL_TAG}/Documentation/kube-flannel.yml"
        )
        local ok="" u
        rm -f "$f"
        for u in "${urls[@]}"; do
            echo "download try: $u"
            if log_net "download flannel manifest from $u" curl --connect-timeout 15 --max-time 120 -fsSL "$u" -o "$f" \
                && grep -q '"Network"' "$f"; then
                ok=1
                echo "[ok] downloaded from: $u"
                break
            fi
        done
        [ -n "$ok" ] || die "download failed: all flannel manifest sources unreachable (proxy? check /etc/environment)"
        # S4 供应链：先验哈希再改写（sed 会动字节，校验必须在前）
        verify_manifest_sha256 "$f" flannel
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
            -e 's|docker.io/rancher/mirrored-flannel|docker.io/flannel/flannel|g' \
            -e 's|ghcr.io/flannel-io/flannel-cni-plugin|docker.io/flannel/flannel-cni-plugin|g' \
            -e 's|ghcr.io/flannel-io/flannel|docker.io/flannel/flannel|g' \
            "$f"
        grep -Fq "docker.io/flannel/flannel" "$f" \
            || echo "[warn] flannel image mirror sed missed (manifest layout changed?)"
        kubectl apply -f "$f"
        echo ""
        echo "[ok] flannel applied (pod CIDR $cidr). Verify: kubectl get nodes"
    else
        f="${K8S_MANIFEST_TMP:-/tmp}/calico.yaml"
        log_net "download calico manifest" curl --connect-timeout 5 --max-time 60 -fsSL "$CALICO_URL" -o "$f" \
            || die "download failed: $CALICO_URL (needs proxy; check /etc/environment)"
        verify_manifest_sha256 "$f" calico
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
    need_root
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    echo "Run this ON EACH WORKER node (workers need: mirror + k8s + containerd-install + containerd-config; docker optional):"
    kubeadm token create --print-join-command
}

do_status() {
    export_kube_noproxy
    command -v kubectl >/dev/null 2>&1 || die "kubectl not found"
    systemctl is-active --quiet kubelet && echo "kubelet: running" || echo "kubelet: NOT running"
    kubectl get nodes -o wide 2>/dev/null || echo "kubectl: cluster not reachable (init done?)"
}

do_reset() {
    need_root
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
  k8s-update [-k 1.34] patch updates within the installed series (refuses to cross minors)
  repo-switch [-k 1.34] switch the kubernetes repo to a series, refresh index, install nothing
  containerd-install   install/upgrade containerd >= 1.7 (CRI v1; no config change)
  containerd-config    configure containerd (config_path + SystemdCgroup + China pause; hosts.toml only on legacy migration)
  node-prep [-n NAME] [--disable-swap]  worker/次节点前置: set hostname (k8s Node name) + disable swap
  hosts-add 'IP NAME' ...  sync cluster node mappings into /etc/hosts (idempotent)
  precheck             read-only environment check before init (CRI/pause/registry/proxy/swap)
  init [-a IP] [-c CIDR] [--hostname N] [--disable-swap] [--disable-firewall] [--selinux-permissive]
  cni [flannel|calico]  apply CNI (default flannel; calico = NetworkPolicy; pod CIDR auto-read)
  join                 print worker join command
  status               show nodes and kubelet state
  reset [-y]           destroy the cluster on this node
  version | help

Typical flow: mirror -> k8s -> containerd-install -> containerd-config -> (mirrors/proxy) -> init -> cni -> status
EOF
}

main() {
    log_init setup-rhel
    log_diag_register containerd k8s net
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
        repo-switch)   do_repo_switch "$@" ;;
        containerd-install) do_containerd_install "$@" ;;
        containerd-config) do_containerd_config "$@" ;;
        node-prep) do_node_prep "$@" ;;
        hosts-add) do_hosts_add "$@" ;;
        precheck) do_precheck ;;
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
