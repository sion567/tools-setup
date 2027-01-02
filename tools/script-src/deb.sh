
on_error() {
    local rc=$1 cmd=$2 line=$3
    log_fail_resolve "$cmd" "$line" "${FUNCNAME[1]:-main}"
    cmd="$LOG_FAIL_CMD"; line="$LOG_FAIL_LINE"
    log_on_error "$rc" "$cmd" "$line"
    echo "" >&2
    echo "[ERROR] setup-deb.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    echo "        debug: sudo DEBUG=1 bash $0 <action> ..." >&2
    exit "$rc"
}

# ---------- 识别发行版（mirror/docker/k8s 三个动作都要用） ----------
detect_distro() {
    local os_release="${OS_RELEASE_FILE:-/etc/os-release}"
    [ -r "$os_release" ] || die "$os_release not found"
    # shellcheck disable=SC1090
    . "$os_release"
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

# 取 apt 已配置的代理（优先 Acquire::http::Proxy，其次 https）。
# 不能用 `awk ... exit` 提前关管道：apt-config dump 输出很大时上游会吃 SIGPIPE，
# pipefail 下整条管道返回 141，会把脚本直接打挂。
apt_proxy_url() {
    { apt-config dump 2>/dev/null || true; } | awk '
        $1 == "Acquire::http::Proxy" && http == "" {
            v = $2; gsub(/[";]/, "", v); http = v
        }
        $1 == "Acquire::https::Proxy" && https == "" {
            v = $2; gsub(/[";]/, "", v); https = v
        }
        END { print (http != "" ? http : https) }
    '
}

# 复用 apt 已配置的代理（95proxy）: curl/wget 只认环境变量，sudo 会丢 export
use_apt_proxy() {
    local p
    p=$(apt_proxy_url)
    if [ -n "$p" ]; then
        export http_proxy="$p" https_proxy="$p"
        echo "Using apt-configured proxy for downloads: $p"
    fi
}

# precheck 的下载代理来源：apt 配置里的代理（与 use_apt_proxy 同源）
precheck_load_proxy() {
# 跨片段变量：common.sh 的 precheck 读取
# shellcheck disable=SC2034
    PRECHECK_PROXY=$(apt_proxy_url || true)
}

# 可能耗时的命令（apt 下载/安装）：起止、耗时、静默过久的心跳、失败复述都由日志模块的
# log_cmd 接管（GUI 看门狗在长时间无输出时会误判卡死并杀任务）。函数名保留给既有调用点和用例。
HEARTBEAT_INTERVAL="${HEARTBEAT_INTERVAL:-6}"
# 索引新鲜度（跨操作持久）：apt_update 成功后写 stamp；apt_install 前 stamp 缺失/
# 过 TTL 就自动补刷。GUI 每个操作是一次独立脚本运行，进程内标记活不过单次运行——
# TTL 内的后续操作（连跑队列、管理页连续动作、升级链）不再重付全量刷新。
# 路径与 TTL 可环境变量覆盖；TTL=0 退化为每次都刷。
# 「刷新软件源索引」独立步骤已移除，装包自带刷新（见 apt_install）。
APT_INDEX_STAMP="${APT_INDEX_STAMP:-/var/tmp/.tools-apt-index.stamp}"
APT_INDEX_TTL="${APT_INDEX_TTL:-600}"
apt_index_fresh() {
    stamp_fresh "$APT_INDEX_STAMP" "$APT_INDEX_TTL"
}
run_with_heartbeat() { # $1=标签; 其余=命令
    local label="$1"; shift
    log_cmd "$label" "$@"
}

# 等包管理器空闲：新装机开机后 apt-daily / unattended-upgrades 会连续持有 dpkg/lists/archives 锁，
# 而 apt 自己的 DPkg::Lock::Timeout 对 lists/archives 锁无效（实测仍立即 exit 100）。调 apt 前先等这些
# 进程退出；每 30s 打一行进度喂 GUI 无输出看门狗；超过 APT_IDLE_WAIT 秒打 [warn] 后继续，交给 apt 的锁超时兜底。
# 各脚本各带一份（单文件分发），逐字一致由 apt-lock.bats 的 t_apt_helpers_parity 把关——改这里就六处一起改。
#   * 进程名读 /proc/<pid>/comm（截断到 15 字符）：unattended-upgrade 显示为 unattended-upgr；
#     不用 pgrep（部分发行版 pgrep 没有 -q，且每条要 fork 一次）
#   * 名单只列「装包时才存在」的进程：packagekitd 是常驻守护进程，列进来会让装了 PackageKit 的机器
#     每次调 apt 都白等满上限
#   * 进度行一律打到 stderr：apt_wait_idle 会在命令替换里被间接调用（k8s-ops 的
#     resolve_series_version → apt_get），stdout 只能留给真正的结果
apt_busy_procs() {
    local dir="${APT_PROC_DIR:-/proc}" f comm found=""
    for f in "$dir"/[0-9]*/comm; do
        [ -r "$f" ] || continue
        read -r comm < "$f" || continue
        case "$comm" in
            unattended-upgr|apt-get|apt|dpkg)
                case " $found " in
                    *" $comm "*) ;;
                    *) found="$found $comm" ;;
                esac ;;
        esac
    done
    printf '%s' "${found# }"
}
apt_wait_idle() { # 默认最多等 600s（APT_IDLE_WAIT / APT_IDLE_POLL 可覆盖，测试用）
    local limit="${APT_IDLE_WAIT:-600}" poll="${APT_IDLE_POLL:-2}"
    local waited=0 next=30 busy
    case "$limit" in ''|*[!0-9]*) limit=600 ;; esac
    case "$poll" in ''|*[!0-9]*|0) poll=2 ;; esac
    [ "$limit" -gt 0 ] || return 0
    busy=$(apt_busy_procs)
    [ -n "$busy" ] || return 0
    echo "[info] waiting for package manager to become idle ($busy) ..." >&2
    while [ -n "$busy" ]; do
        if [ "$waited" -ge "$limit" ]; then
            log_warn "package manager still busy after ${waited}s ($busy) - continuing (apt lock timeout applies)"
            return 0
        fi
        sleep "$poll" || :
        waited=$((waited + poll))
        busy=$(apt_busy_procs)
        [ -n "$busy" ] || break
        if [ "$waited" -ge "$next" ]; then
            echo "[info] still waiting for package manager ($busy, ${waited}s) ..." >&2
            next=$((next + 30))
        fi
    done
    echo "[info] package manager idle after ${waited}s" >&2
    return 0
}

# apt 非交互加固入口：等管理器空闲 + 锁超时 600s + 失败重试 + 网络超时 + 防 needrestart/debconf/配置文件
# 冲突弹窗卡住。裸 apt-get 一律走这里（apt-lock.bats 的静态守卫会拦）
apt_get() {
    apt_wait_idle
    env DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a \
        apt-get -o Dpkg::Options::="--force-confdef" \
                -o Dpkg::Options::="--force-confold" \
                -o DPkg::Lock::Timeout=600 \
                -o Acquire::Retries=3 \
                -o Acquire::http::Timeout=60 \
                -o Acquire::https::Timeout=60 \
                "$@"
}

# apt 安装：装包前自动刷新索引：新装机/清过 lists 的机器不刷就装会 no installation candidate
# （chrony/k8s prereq 都踩过）。不新鲜才刷（stamp TTL 内的后续操作跳过）；
# 刷新失败不阻断安装——离线机器可能靠本地已有索引装包，装不上时 apt 自报缺包，
# 且 stamp 不写入，下一条 apt_install 会重试刷新。
apt_install() {
    if ! apt_index_fresh; then
        apt_update || log_warn "apt index refresh failed - continuing with existing index"
    fi
    apt_get install -y "$@"
}

apt_remove() {
    apt_get remove -y "$@"
}

apt_upgrade() {
    apt_get upgrade "$@"
}

# apt 刷新索引：等 apt 列表锁（可能有另一个 apt 进程仍在跑）而不是立即 exit 100，
# 网络卡死时按超时重试；与 apt_install 同口径。成功写 stamp（含显式调用：
# 换镜像/加仓库后刷一次，后续装包在 TTL 内直接复用）。
# shellcheck disable=SC2120
apt_update() {
    apt_wait_idle
    apt-get -o DPkg::Lock::Timeout=600 \
            -o Acquire::Retries=3 \
            -o Acquire::http::Timeout=60 \
            -o Acquire::https::Timeout=60 \
            update "$@" && stamp_write "$APT_INDEX_STAMP"
}

# ---------- mirror: apt 源换国内镜像 ----------
# deb822 源文件中的所有 URIs 是否都已指向指定镜像，且没有遗留启用的一行式 deb 源
apt_sources_point_to_mirror() { # $1=deb822 文件 $2=legacy 文件 $3=镜像 host
    local deb822="$1" legacy="$2" mirror="$3"
    [ -f "$deb822" ] || return 1
    if [ -f "$legacy" ] && grep -Eq '^[[:space:]]*deb(-src)?[[:space:]]' "$legacy"; then
        return 1
    fi
    awk -v m="$mirror" '
        /^[[:space:]]*URIs:/ {
            found = 1
            for (i = 2; i <= NF; i++) {
                u = $i
                if (index(u, "https://" m "/") != 1 && index(u, "http://" m "/") != 1) bad = 1
            }
        }
        END { exit (found && !bad) ? 0 : 1 }
    ' "$deb822"
}
do_mirror() {
    need_root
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

    local apt_dir="${APT_DIR:-/etc/apt}"
    local deb822="$apt_dir/sources.list.d/${DIST}.sources" legacy="$apt_dir/sources.list"

    # 幂等：已是目标源就直接跳过，不再备份/重写/刷新索引（重跑不再因 apt 锁变红失败）
    if apt_sources_point_to_mirror "$deb822" "$legacy" "$MIRROR"; then
        echo "[ok] apt sources already use https://${MIRROR}${repo_path}/; skip mirror switch"
        echo "[STATUS] skipped"
        return 0
    fi

    use_apt_proxy

    # 备份（带时间戳，重复运行不覆盖旧备份）
    local ts backup_dir
    ts=$(date +%Y%m%d-%H%M%S)
    backup_dir="$apt_dir/sources-backup-$ts"
    mkdir -p "$backup_dir"
    [ -f "$deb822" ] && cp -a "$deb822" "$backup_dir/" || true
    [ -f "$legacy" ] && cp -a "$legacy" "$backup_dir/" || true
    echo "Backed up to $backup_dir"
    log_chg "backup" "$apt_dir" "$backup_dir"

    # 停用遗留的一行式源，避免新旧两套并存导致源重复
    if [ -f "$legacy" ] && grep -Eq '^[[:space:]]*deb(-src)?[[:space:]]' "$legacy"; then
        mv "$legacy" "$legacy.disabled"
        echo "Renamed $legacy -> $legacy.disabled"
        log_chg "move" "$legacy" "$legacy.disabled"
    fi

    mkdir -p "$apt_dir/sources.list.d"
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
    # 写成功才记台账；写失败时 ERR trap 已带出失败的命令，台账不再留假记录
    log_chg "write" "$deb822" "mirror: $MIRROR ($CODENAME)"
    echo "New sources written -> $deb822"

    echo "Running apt-get update ..."
    run_with_heartbeat "apt-get update" apt_update \
        || die "apt-get update failed (another apt process may hold the lock; retry after it finishes or check 'ps aux | grep apt')"
}

# docker-ce apt 源路径（测试可通过环境变量重定向到临时目录）
DOCKER_APT_KEYRING="${DOCKER_APT_KEYRING:-/etc/apt/keyrings/docker.asc}"
DOCKER_APT_SOURCES="${DOCKER_APT_SOURCES:-/etc/apt/sources.list.d/docker.sources}"
# pkgs.k8s.io apt 源路径（测试同样可重定向；repo-switch / k8s_repo 用）
K8S_APT_KEYRING="${K8S_APT_KEYRING:-/etc/apt/keyrings/kubernetes-apt-keyring.gpg}"
K8S_APT_SOURCES="${K8S_APT_SOURCES:-/etc/apt/sources.list.d/kubernetes.sources}"

# ---------- docker: 安装 Docker CE ----------
# 写入 docker-ce apt 源（keyring + sources），do_docker 与 ensure_containerd 共用。
# 幂等：每次都重写同内容；缺发行版代号对应目录时回退 noble/bookworm。
setup_docker_apt_repo() {
    local mirror="${1:-${MIRROR:-mirrors.aliyun.com}}"
    local repo_os="$DIST"
    use_apt_proxy

    echo "Installing prerequisites (ca-certificates curl gnupg) ..."
    log_net "apt install prerequisites" apt_install ca-certificates curl gnupg

    mkdir -p "$(dirname "$DOCKER_APT_KEYRING")" "$(dirname "$DOCKER_APT_SOURCES")"

    # 代号新旧回退: Ubuntu 回 noble、Debian 回 bookworm（镜像站同步滞后的通行做法）
    local suite="$CODENAME" fallback="noble"
    [ "$DIST" = "debian" ] && fallback="bookworm"
    if command -v wget >/dev/null 2>&1; then
        if ! wget -q --spider --tries=1 --timeout=8 \
            "https://${mirror}/docker-ce/linux/${repo_os}/dists/${suite}/Release"; then
            if [ "$suite" != "$fallback" ]; then
                echo "WARNING: dists/${suite} not found on ${mirror}; falling back to ${fallback}"
                suite="$fallback"
            fi
        fi
    fi

    log_net "download docker-ce keyring" curl --connect-timeout 5 --max-time 60 -fsSL \
        "https://${mirror}/docker-ce/linux/${repo_os}/gpg" -o "$DOCKER_APT_KEYRING" \
        || die "download failed: https://${mirror}/docker-ce/linux/${repo_os}/gpg (proxy? check apt proxy config)"
    chmod a+r "$DOCKER_APT_KEYRING"

    cat > "$DOCKER_APT_SOURCES" <<EOF
Types: deb
URIs: https://${mirror}/docker-ce/linux/${repo_os}
Suites: ${suite}
Components: stable
Signed-By: ${DOCKER_APT_KEYRING}
EOF
    chmod 644 "$DOCKER_APT_SOURCES"
    log_chg "write" "$DOCKER_APT_SOURCES" "repo_os: $repo_os suite: $suite"
    echo "Repo written: ${mirror} (suite: ${suite})"
}

do_docker() {
    need_root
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

    local backup_dir
    backup_dir="/var/backups/docker-config/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup_dir"
    [ -f "$DOCKER_APT_SOURCES" ] \
        && cp -a "$DOCKER_APT_SOURCES" "$backup_dir/" || true

    setup_docker_apt_repo "$MIRROR"

    apt_update
    log_net "apt install docker-ce" apt_install docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin

    if [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER:-}" != "root" ]; then
        usermod -aG docker "${SUDO_USER}" 2>/dev/null || true
        echo "Added ${SUDO_USER} to docker group - re-login to use docker without sudo"
    fi

    # 守护进程代理: docker pull 不走 apt 也不走 shell 环境变量，必须单独配
    local p
    p=$(apt_proxy_url)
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

    log_net "apt install gnupg" apt_install gnupg
    mkdir -p "$(dirname "$K8S_APT_KEYRING")" "$(dirname "$K8S_APT_SOURCES")"
    log_net "download k8s Release.key" curl --connect-timeout 5 --max-time 60 -fsSL "$base/Release.key" \
        | gpg --dearmor --yes -o "$K8S_APT_KEYRING"
    chmod a+r "$K8S_APT_KEYRING"

    cat > "$K8S_APT_SOURCES" <<EOF
Types: deb
URIs: $base/
Suites: /
Signed-By: $K8S_APT_KEYRING
EOF
    chmod 644 "$K8S_APT_SOURCES"
    log_chg "write" "$K8S_APT_SOURCES" "series: $series"
}

do_k8s() {
    need_root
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

    apt_update
    log_net "apt install kubelet/kubeadm/kubectl" apt_install kubelet kubeadm kubectl cri-tools
    # 锁版本: k8s 升级必须走受控流程，apt upgrade 不能自动动它
    apt-mark hold kubelet kubeadm kubectl cri-tools
    systemctl enable kubelet

    echo ""
    echo "[ok] kubelet/kubeadm/kubectl + cri-tools installed (versions held)"
    echo "Next: sudo bash $0 containerd-install && sudo bash $0 containerd-config"
}

# ---------- index-update: 只刷新软件源索引（高频轻操作，不做升级） ----------
do_index_update() {
    need_root
    detect_distro
    use_apt_proxy

    echo "Refreshing apt index ..."
    apt_update

    echo ""
    echo "[ok] apt index refreshed (no packages upgraded)"
}

# ---------- update: 系统软件包更新（索引 + 全量升级，不含内核） ----------
do_update() {
    need_root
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
    apt_update
    echo "Upgrading installed packages (kernel excluded; use 'kernel-update' for kernels) ..."
    if log_net "apt upgrade" apt_upgrade; then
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
    need_root
    detect_distro
    use_apt_proxy

    apt_update

    # 找已安装的内核元包：Ubuntu generic/virtual/云变体（含 hwe-XX.XX）；Debian 用 linux-image-<arch> 元包。
    # 两条管道都要兜无匹配：pipefail 下 grep 无匹配（rc=1）会中止脚本，
    # Debian 的回退分支此前就因此不可达（实测暴露）
    local metas
    metas=$(dpkg -l 2>/dev/null | awk '/^ii/{print $2}' \
        | grep -E '^linux-(generic|virtual|lowlatency|kvm|aws|gcp|azure|oem)(-hwe-[0-9]{2}\.[0-9]{2})?$' \
        | LC_ALL=C sort -u) || true
    if [ -z "$metas" ]; then
        metas=$(dpkg -l 2>/dev/null | awk '/^ii/{print $2}' \
            | grep -E '^linux-image-(amd64|arm64|armhf|i386)$' | LC_ALL=C sort -u) || true
    fi
    [ -n "$metas" ] || die "no kernel meta package found (unknown kernel variant)"

    echo "Upgrading kernel meta package(s): $metas"
    log_net "apt install kernel meta packages" apt_install $metas
    # 固件随内核一起更新——仅物理变体（generic/hwe/lowlatency/oem）。
    # virtual/kvm/aws/gcp/azure 等虚拟/云变体不需要厂商固件（virtio 驱动在内核里），
    # 强装 linux-firmware 会白拉几百 MB 全厂商 blob（实测 noble 上 664MB，VM 纯浪费）。
    # Debian 的 linux-image-* 元包无变体信号，按物理机处理照装（个别系统没有该包，失败忽略）
    case "$metas" in
        *virtual*|*kvm*|*aws*|*gcp*|*azure*)
            echo "[skip] firmware not needed for virtual/cloud kernel variants ($metas)"
            ;;
        *)
            log_try "apt install linux-firmware" apt_install linux-firmware
            ;;
    esac

    echo ""
    echo "[ok] kernel updated. REBOOT REQUIRED to boot into it."
    echo "     Old kernels are kept (grub fallback available); reboot via the ops page."
}

# ---------- docker-update: 更新 Docker CE 到最新 ----------
do_docker_update() {
    need_root
    detect_distro
    use_apt_proxy

    apt_update
    echo "Upgrading Docker CE packages to latest ..."
    log_net "apt upgrade docker-ce" apt_install --only-upgrade \
        docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin \
        || die "docker update failed (if Docker was not installed via apt, run 'docker' first)"

    echo ""
    docker -v
    echo "[ok] Docker updated (daemon restarts automatically; containers recover per restart policy)"
}

# ---------- k8s-update: kubelet/kubeadm/kubectl 系列内补丁升级 ----------
do_k8s_update() {
    need_root
    detect_distro
    local series="$K8S_SERIES_DEFAULT"
    while [ $# -gt 0 ]; do
        case $1 in
            -k) series=$2; shift ;;
            *) die "k8s-update: unknown option $1" ;;
        esac
        shift
    done

    # 跨 minor 闸（手册 9.3 禁区 / 改进文档 §7.3-3）：本机已装 kubeadm 且其系列 != 目标系列，
    # 就拒绝——先装新系列包会让 kubelet 越过 apiserver（违反版本偏差）。跨 minor 必须走
    # k8s-ops.sh 的升级链（repo-switch -> upgrade-precheck -> upgrade-control -> upgrade-node）；
    # 本机还没装 kubeadm（首次装机）不拦。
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

    apt_update
    # 安装时锁了版本：升级前解锁（解锁面=安装面），装完锁回去；不带
    # --allow-change-held-packages——unhold 没生效时让 apt 显式报 held 错
    apt-mark unhold kubelet kubeadm kubectl cri-tools 2>/dev/null || true
    log_net "apt upgrade k8s packages" apt_install \
        kubelet kubeadm kubectl cri-tools
    apt-mark hold kubelet kubeadm kubectl cri-tools
    systemctl enable kubelet

    echo ""
    kubelet --version
    echo "[ok] k8s binaries updated (versions held again)"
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
    apt_update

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
# 先试发行版自带的 containerd 包（要求版本达标），缺包/过旧再退到 docker-ce 源的
# containerd.io（只装 containerd，不装 Docker）。
ensure_containerd() {
    if command -v containerd >/dev/null 2>&1; then
        if containerd_version_ok; then
            [ -n "${CONTAINERD_EOL_WARN:-}" ] && echo "[warn] $CONTAINERD_EOL_WARN"
            return 0
        fi
        echo "containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC); upgrading to containerd.io ..."
    else
        echo "containerd not found; installing it ..."
        use_apt_proxy
        if run_with_heartbeat "containerd (distro repo)" apt_install containerd \
            && command -v containerd >/dev/null 2>&1 \
            && containerd_version_ok; then
            echo "[ok] installed containerd from distro repo ($(containerd_version))"
            return 0
        fi
        if command -v containerd >/dev/null 2>&1; then
            echo "distro containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC)"
        fi
        echo "distro containerd unavailable; trying containerd.io from docker-ce repo ..."
    fi

    # 回退/升级 docker-ce 源：do_containerd_install 不负责探测发行版，缺 DIST/CODENAME 时这里补一次
    if [ -z "${DIST:-}" ] || [ -z "${CODENAME:-}" ]; then
        detect_distro
    fi
    setup_docker_apt_repo "${MIRROR:-mirrors.aliyun.com}"
    run_with_heartbeat "apt-get update" apt_update \
        || die "apt-get update failed (proxy? check apt proxy config)"
    # 老发行版的 containerd/runc 包与 containerd.io 冲突：先移除旧包
    if command -v containerd >/dev/null 2>&1 && ! containerd_version_ok; then
        echo "Removing old distro containerd/runc before installing containerd.io ..."
        log_try "apt remove old containerd/runc" apt_remove containerd runc
    fi
    run_with_heartbeat "containerd.io (docker-ce repo)" apt_install containerd.io \
        || die "failed to install containerd.io from docker-ce repo (proxy? check apt proxy config)"
    command -v containerd >/dev/null 2>&1 \
        || die "containerd still not found after installing containerd.io"
    containerd_version_ok \
        || die "containerd $(containerd_version) is still too old (need $CONTAINERD_REQ_DESC)"
    echo "[ok] installed containerd.io from docker-ce repo ($(containerd_version))"
}

# ---------- containerd-install: 只负责安装/升级 containerd（门槛见 containerd_version_ok） ----------
do_containerd_install() {
    need_root
    if command -v containerd >/dev/null 2>&1 && ! containerd_version_ok; then
        echo "[ERROR] containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC); upgrading to containerd.io ..."
    fi
    ensure_containerd
    echo "[ok] containerd $(containerd_version) ready ($CONTAINERD_REQ_DESC)"
}

# ---------- containerd-config: containerd 配置（certs.d 机制；不负责安装、代理 drop-in、镜像源） ----------
do_containerd_config() {
    need_root
    command -v containerd >/dev/null 2>&1 \
        || die "containerd not found - run 'containerd-install' first"
    containerd_version_ok \
        || die "containerd $(containerd_version) is too old for CRI v1 (need >= 1.7) - run 'containerd-install' first"

    local cfg="/etc/containerd/config.toml"
    local certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
    local backup_dir
    backup_dir="/var/backups/k8s-config/$(date +%Y%m%d-%H%M%S)"
    mkdir -p /etc/containerd "$certs_dir" "$backup_dir"
    [ -f "$cfg" ] && cp -a "$cfg" "$backup_dir/" || true
    log_chg "backup" "$cfg" "$backup_dir/"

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

    # 增量配置：已有 config.toml 只修必要字段，不整份覆盖（保护用户自定义项）。
    # 没有则先生成默认模板；旧式 registry.mirrors 先迁移到 certs.d 再移除，
    # 并启用 config_path（2.x 中两者互斥，否则 CRI 插件报错）。
    if [ ! -f "$cfg" ]; then
        containerd config default > "$cfg"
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

# CNI 插件二进制（loopback/bridge/portmap/host-local...）部署到 /opt/cni/bin：
# 新版 flannel 清单移除了 install-cni 头容器，缺失会让所有非 hostNetwork Pod
# 卡在 ContainerCreating（loopback plugin not found）
cni_binaries() {
    local dir="${CNI_BIN_DIR:-/opt/cni/bin}"
    mkdir -p "$dir"
    if [ -e "$dir/loopback" ]; then
        echo "[ok] cni binaries already in $dir"
    else
        log_net "apt install kubernetes-cni" apt_install kubernetes-cni
        if [ -e "$dir/loopback" ]; then
            echo "[ok] cni binaries installed -> $dir"
        else
            echo "[warn] cni binaries not found in $dir (loopback missing)"
        fi
    fi
    # /opt/cni/bin 就绪不代表 containerd 找得到：CRI 读 config.toml 的 bin_dir，
    # 发行版配置可能指向别处，按生效路径镜像一份
    mirror_cni_to_bin_dir
    return 0
}

# ---------- init: 初始化控制平面 ----------
do_init() {
    need_root
    local k8s_etc="${K8S_ETC_DIR:-/etc/kubernetes}"
    if [ -e "$k8s_etc/admin.conf" ] || [ -e "$k8s_etc/manifests/kube-apiserver.yaml" ]; then
        die "existing control-plane state found in $k8s_etc - refusing to init (if a cluster is already running, skip init; only run 'sudo bash $0 reset -y' if you intend to destroy and re-init)"
    fi
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found - run: sudo bash $0 k8s"
    verify_containerd_cri || die "containerd CRI is not ready - run: sudo bash $0 containerd-config first"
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
    if ! log_net "kubeadm init" kubeadm init --image-repository "$IMAGE_REPO" --pod-network-cidr "$cidr" "${extra[@]+${extra[@]}}"; then
        echo "[ERROR] kubeadm init failed - diagnostics below" >&2
        dump_kube_init_diag || true
        die "kubeadm init failed; fix the cause above, then run 'sudo bash $0 reset -y' before retrying init"
    fi

    # kubeconfig: root 直接可用; 普通用户复制一份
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
    echo "  1) sudo bash $0 cni        (install CNI: flannel | calico)"
    echo "  2) kubectl get nodes       (Ready after CNI is up)"
    echo "  3) workers: run k8s + containerd-install + containerd-config on them (docker optional), then: sudo bash $0 join"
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

    use_apt_proxy
    local f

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
        [ -n "$ok" ] || die "download failed: all flannel manifest sources unreachable (proxy? check apt proxy config)"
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
        echo "[ok] flannel applied (pod CIDR $cidr). Check readiness:"
        echo "  kubectl get nodes    # STATUS should become Ready in ~1 min"
        echo "  kubectl get pods -A  # kube-flannel pods should be Running"
    else
        f="${K8S_MANIFEST_TMP:-/tmp}/calico.yaml"
        log_net "download calico manifest" curl --connect-timeout 5 --max-time 60 -fsSL "$CALICO_URL" -o "$f" \
            || die "download failed: $CALICO_URL (raw.githubusercontent needs proxy; re-login after setup-proxy.sh)"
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

# ---------- join: 打印 worker 加入命令 ----------
do_join() {
    need_root
    export_kube_noproxy
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    echo "Run this ON EACH WORKER node (workers need: k8s + containerd-install + containerd-config first; docker optional):"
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
  k8s-update [-k 1.34]   patch updates within the installed series (refuses to cross minors)
  repo-switch [-k 1.34]  switch the kubernetes repo to a series, refresh index, install nothing
  containerd-install     install/upgrade containerd >= 1.7 (CRI v1; no config change)
  containerd-config      configure containerd (config_path + SystemdCgroup + China pause; hosts.toml only on legacy migration)
  node-prep [-n NAME] [--disable-swap]  worker/次节点前置: set hostname (k8s Node name) + disable swap
  hosts-add 'IP NAME' ...  sync cluster node mappings into /etc/hosts (idempotent)
  precheck               read-only environment check before init (CRI/pause/registry/proxy/swap)
  init [-a IP] [-c CIDR] [--hostname N] [--disable-swap]   initialize the control plane
  cni [flannel|calico]   apply CNI (default flannel; calico = NetworkPolicy)
  join                   print worker join command
  status                 show nodes and kubelet state
  reset [-y]             destroy the cluster on this node
  version | help

Supported: Ubuntu 18.04+ / Debian 11+ (apt family)
Typical single-node flow:
  mirror -> k8s -> containerd-install -> containerd-config -> (mirrors/proxy) -> init -> cni -> status
EOF
}

main() {
    log_init setup-deb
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
        version|-V|--version) echo "setup-deb.sh v$VERSION" ;;
        help|-h|--help) usage ;;
        *)       usage; die "unknown action: $action" ;;
    esac
}
