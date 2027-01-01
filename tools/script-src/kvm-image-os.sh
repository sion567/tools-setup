
# ---------- 默认参数 ----------
# GUI 上传脚本的远端目录（与 setup-gui/src/scripts.rs 的 APP_DIR 保持一致）
APP_DIR=".config/linux-setup-gui"
# 跨片段常量：kvm-actions.sh 读取
# shellcheck disable=SC2034
DEFAULT_OS_VARIANT="ubuntu24.04"
# os-variant 不决定装什么系统（装什么由 --iso/--cloud 镜像决定），
# 只影响 libvirt 为客户机选择的优化虚拟硬件。传错/传旧问题不大；
# 不认识的值用 osinfo-query os 或 virt-install --osinfo list 查询
# 云镜像默认走国内源(直连可达、速度快)，并按 os-variant 自动选择（见下方 cloud_img_pair）。
# 国内源分工（2026-12 实测 200）: Ubuntu=清华 TUNA，CentOS/Debian=南大 NJU，
# Fedora=中科大 USTC（文件名带点版本号，动态解析目录取最新，见 resolve_fedora_cloud），
# AlmaLinux=阿里云；Rocky 没有国内镜像（阿里云 rocky/9 为 404），只给官方源
# （TUNA 没有镜像 centos-cloud/debian-cdimage，且 ubuntu-cloud-images 目录已改版为
#  <代号>/current/，旧 releases/ 路径已 404——别再写回 releases 结构）
# 未来版本的自适应: CentOS Stream N 与 Fedora NN 无需改代码；Ubuntu/Debian 的
# 国内源路径按"代号"组织、代号没法从版本号推出，新版本在 ubuntu_codename/
# debian_codename 里加一行即可直连国内源，不加则 Ubuntu 落官方直链、Debian 警告回落
# 检测不可达时自动回退官方源(需代理)。--cloud 手动指定 URL 则不做回退。
# 注意: 装什么系统由镜像决定，os-variant 只影响 libvirt 的虚拟硬件优化
IMG_BASE_TUNA="https://mirrors.tuna.tsinghua.edu.cn"
IMG_BASE_NJU="https://mirrors.nju.edu.cn"
IMG_BASE_ALIYUN="https://mirrors.aliyun.com"
# 镜像下载的代理兜底来源：wget 认的是进程环境变量，而 GUI 长连接的会话变量是
# 连接建立那一刻的快照——「代理接入 apply」之后不会刷新（sudo -E 会把旧值原样
# 带进脚本）。会话里没有代理变量时从这里现读（KVM_ENV_PROXY_FILE 可覆盖，测试用）
KVM_ENV_PROXY_FILE="${KVM_ENV_PROXY_FILE:-/etc/environment}"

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
    local base url cn official rt pat
    # 云镜像目录和文件名都带架构: x86_64 / aarch64（按宿主机架构选，KVM 不能跨架构）
    rt=$(guest_arch_tag rpm) || return 0
    pat="Fedora-Cloud-Base-Generic-[0-9.-]+\\.${rt}\\.qcow2"
    # 三跳: USTC(国内直连) -> 官方 releases(需代理/重定向) -> 官方 archive(EOL 版本)
    base="https://mirrors.ustc.edu.cn/fedora/releases/$rel/Cloud/$rt/images"
    # 国内镜像必须直连：代理常对 mirrors.* 返回 403；--noproxy '*' 只影响这条 curl
    url=$(curl -s --noproxy '*' --max-time 15 "$base/" 2>/dev/null \
        | grep -oE "$pat" | LC_ALL=C sort -uV | tail -1 || true)
    if [ -n "$url" ]; then
        # 同时给官方候选：国内源真不可达时，create/img-url 有回退目标，不会卡在同一个 403 URL
        cn="$base/$url"
        official="https://download.fedoraproject.org/pub/fedora/linux/releases/$rel/Cloud/$rt/images/$url"
        echo "$cn $official"
        return 0
    fi
    # 国内源没有（多半是 EOL 或未发布）→ 官方目录结构相同，重定向到官方镜像
    base="https://download.fedoraproject.org/pub/fedora/linux/releases/$rel/Cloud/$rt/images"
    url=$(curl -sL --max-time 20 "$base/" 2>/dev/null \
        | grep -oE "$pat" | LC_ALL=C sort -uV | tail -1 || true)
    if [ -z "$url" ]; then
        # EOL 版本官方 releases/ 只剩空壳 → 归档库（国内无 fedora-archive 镜像，直连官方）
        base="https://archives.fedoraproject.org/pub/archive/fedora/linux/releases/$rel/Cloud/$rt/images"
        url=$(curl -s --max-time 20 "$base/" 2>/dev/null \
            | grep -oE "$pat" | LC_ALL=C sort -uV | tail -1 || true)
    fi
    if [ -n "$url" ]; then
        echo "$base/$url"
    fi
    return 0
}

# 云镜像文件名/目录里的架构标识。Debian/Ubuntu 习惯叫 amd64/arm64，rpm 系
# （CentOS/Fedora/Alma/Rocky）叫 x86_64/aarch64。$1=deb|rpm。
# 只内置这两种架构；其他架构（ppc64le/s390x/riscv64/loongarch64）输出空并返回 1，
# 由调用方提示手填 --cloud URL——绝不拿别的架构的镜像顶包。
guest_arch_tag() { # $1=deb|rpm
    case "$(host_arch):$1" in
        x86_64:deb)  echo amd64 ;;
        aarch64:deb) echo arm64 ;;
        x86_64:rpm)  echo x86_64 ;;
        aarch64:rpm) echo aarch64 ;;
        *) return 1 ;;
    esac
}

warn_no_arch_image() {
    echo "WARNING: no built-in cloud image for host arch '$(host_arch)' (only x86_64 and aarch64 are mapped)." >&2
    echo "         Pass --cloud <URL> pointing at an image built for this arch." >&2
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
# （没有国内镜像的发行版只输出官方 URL 一条）。镜像按宿主机架构选。
cloud_img_pair() { # $1=osvar
    local rel codename v at rt
    at=$(guest_arch_tag deb) || { warn_no_arch_image; echo ""; return 0; }
    rt=$(guest_arch_tag rpm) || { warn_no_arch_image; echo ""; return 0; }
    case "$1" in
        ubuntu*)
            v=${1#ubuntu}; v=${v#-}; v=${v%%-*}
            if codename=$(ubuntu_codename "$v"); then
                echo "$IMG_BASE_TUNA/ubuntu-cloud-images/$codename/current/$codename-server-cloudimg-$at.img \
https://cloud-images.ubuntu.com/releases/$v/release/ubuntu-$v-server-cloudimg-$at.img"
            else
                echo "WARNING: no TUNA codename mapped for '$1' (EOL or not-yet-mirrored)." >&2
                echo "         Trying official cloud-images.ubuntu.com (proxy needed; " >&2
                echo "         NOTE: official purges <=16.04 too). To use TUNA, add '$v' to ubuntu_codename()." >&2
                echo "https://cloud-images.ubuntu.com/releases/$v/release/ubuntu-$v-server-cloudimg-$at.img \
https://cloud-images.ubuntu.com/releases/$v/release/ubuntu-$v-server-cloudimg-$at.img"
            fi ;;
        centos*)
            rel=$(printf '%s' "$1" | tr -d '-')
            rel=${rel#centos}; rel=${rel#stream}; rel=${rel%%[!0-9]*}
            if [ "$rel" -ge 9 ] 2>/dev/null; then
                echo "$IMG_BASE_NJU/centos-cloud/centos/${rel}-stream/$rt/images/CentOS-Stream-GenericCloud-${rel}-latest.$rt.qcow2 \
https://cloud.centos.org/centos/${rel}-stream/$rt/images/CentOS-Stream-GenericCloud-${rel}-latest.$rt.qcow2"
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
        almalinux*)
            # 官方与阿里云目录结构相同（2026-12 实测 8/9/10 的 x86_64 与 aarch64 均 200）
            rel=$(printf '%s' "$1" | tr -d '-')
            rel=${rel#almalinux}; rel=${rel%%[!0-9]*}
            if [ -n "$rel" ]; then
                echo "$IMG_BASE_ALIYUN/almalinux/$rel/cloud/$rt/images/AlmaLinux-$rel-GenericCloud-latest.$rt.qcow2 \
https://repo.almalinux.org/almalinux/$rel/cloud/$rt/images/AlmaLinux-$rel-GenericCloud-latest.$rt.qcow2"
            else
                echo "WARNING: cannot tell the AlmaLinux release from '$1' (use e.g. almalinux9)." >&2
                echo ""
            fi ;;
        rocky*)
            # 没有国内镜像（阿里云 rocky/9 为 404），只有官方源——内网需要代理
            rel=$(printf '%s' "$1" | tr -d '-')
            rel=${rel#rocky}; rel=${rel%%[!0-9]*}
            if [ -n "$rel" ]; then
                echo "https://download.rockylinux.org/pub/rocky/$rel/images/$rt/Rocky-$rel-GenericCloud-Base.latest.$rt.qcow2"
            else
                echo "WARNING: cannot tell the Rocky Linux release from '$1' (use e.g. rocky9)." >&2
                echo ""
            fi ;;
        debian*)
            rel=$(printf '%s' "$1" | tr -d '-')
            rel=${rel#debian}; rel=${rel%%[!0-9]*}
            if codename=$(debian_codename "$rel"); then
                echo "$IMG_BASE_NJU/debian-cdimage/cloud/$codename/latest/debian-$rel-generic-$at.qcow2 \
https://cloud.debian.org/images/cloud/$codename/latest/debian-$rel-generic-$at.qcow2"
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

# 会话里是否有可用的代理环境变量；会话没有时看 /etc/environment（apply 写入的）——
# GUI 长连接的会话变量是连接建立时的旧快照，apply 之后不会刷新
has_proxy_env() {
    [ -n "${http_proxy:-}${https_proxy:-}${HTTP_PROXY:-}${HTTPS_PROXY:-}${all_proxy:-}${ALL_PROXY:-}" ] && return 0
    grep -qE '^(http_proxy|https_proxy|HTTP_PROXY|HTTPS_PROXY|all_proxy)=' \
        "${KVM_ENV_PROXY_FILE:-/etc/environment}" 2>/dev/null
}

# 从 KVM_ENV_PROXY_FILE 读第一个代理 URL（剥引号）；没有则返回 1
file_proxy_url() {
    local f="${KVM_ENV_PROXY_FILE:-/etc/environment}" line
    [ -r "$f" ] || return 1
    line=$(grep -m1 -E '^https_proxy=' "$f" || true)
    [ -n "$line" ] || line=$(grep -m1 -E '^http_proxy=' "$f" || true)
    [ -n "$line" ] || return 1
    line="${line#*=}"
    line="${line%\"}"; line="${line#\"}"
    line="${line%\'}"; line="${line#\'}"
    [ -n "$line" ] || return 1
    printf '%s' "$line"
}

# 代理路线的 wget：优先会话变量；会话没有（旧快照）就从 /etc/environment 现读注入
proxy_route_wget() { # 其余参数原样传给 wget（URL 由调用者放在最后）
    if [ -n "${http_proxy:-}${https_proxy:-}${HTTP_PROXY:-}${HTTPS_PROXY:-}" ]; then
        command wget "$@"
        return $?
    fi
    local p
    p=$(file_proxy_url) || { command wget "$@"; return $?; }
    http_proxy="$p" https_proxy="$p" command wget "$@"
}

# 探测云镜像 URL 实际可达的抓取路线，结果写到 URL_FETCH_ROUTE（direct|proxy|env）:
# * mirrors.* 先直连（能直连时最快，也避开"代理对部分国内源返回 403"的坑）；
#   直连不通且会话里有代理环境变量，再走代理试一次——纯代理内网没有直接出口，
#   旧实现只试直连，国内源永远失败、每次都回退到慢的官方源（91-log）
# * 其他 URL（官方源）按环境默认：有代理环境变量 wget 自己就会走代理；
#   会话没有代理变量（旧快照）但 /etc/environment 有时，现读注入再试一次
# 返回 0=可达；1=不可达（两条路都不通）
probe_url_route() { # $1=URL
    local url=$1
    case "$url" in
        http://mirrors.*|https://mirrors.*) ;;
        *)
            URL_FETCH_ROUTE="env"
            command wget --quiet --spider --tries=1 --timeout=8 "$url" && return 0
            if proxy_route_wget --quiet --spider --tries=1 --timeout=10 "$url" 2>/dev/null; then
                URL_FETCH_ROUTE="proxy"
                return 0
            fi
            return 1
            ;;
    esac
    if command wget --no-proxy --quiet --spider --tries=1 --timeout=8 "$url" 2>/dev/null; then
        URL_FETCH_ROUTE="direct"
        return 0
    fi
    if has_proxy_env && proxy_route_wget --quiet --spider --tries=1 --timeout=10 "$url" 2>/dev/null; then
        URL_FETCH_ROUTE="proxy"
        return 0
    fi
    URL_FETCH_ROUTE=""
    return 1
}

# 按选定的抓取路线执行 wget（探测由 probe_url_route 负责）:
# * URL_FETCH_ROUTE=direct -> 强制直连（--no-proxy）
# * URL_FETCH_ROUTE=proxy  -> 代理路线（会话没有代理变量时从 /etc/environment 现读注入）
# * 未指定 -> mirrors.* 默认直连、其余走代理路线（会话代理优先，旧快照时读文件）
# $1=URL，其余参数原样传给 wget。
wget_for_url() {
    local url=$1
    shift
    case "${URL_FETCH_ROUTE:-}" in
        direct) command wget --no-proxy "$@" "$url" ;;
        proxy)  proxy_route_wget "$@" "$url" ;;
        *)
            case "$url" in
                http://mirrors.*|https://mirrors.*) command wget --no-proxy "$@" "$url" ;;
                *)                                   proxy_route_wget "$@" "$url" ;;
            esac ;;
    esac
}

# 本地文件当前字节数（文件还没出现时输出 0）
file_bytes() { # $1=path
    [ -f "$1" ] || { echo 0; return 0; }
    stat -c %s "$1" || echo 0
}

# 日志尽量少：wget 输出写临时文件，不进 GUI 日志；只在开始/结束与每 N 秒打一行；
# 下载中不刷 wget 进度，避免 GUI 日志缓冲被高频输出拖垮。
# 但大镜像（350MB+）下载常要几分钟，全程静默会被 GUI 的"无输出超时"（默认 180s）
# 误判成卡住——所以后台跑 wget + 定时心跳：既重置看门狗，也能一眼区分"慢"和"卡死"。
# 心跳读到 wget 的进度百分比（临时日志，不进 GUI）与本机文件字节数算速度。
# --continue: 中断（总超时/断网）后保留 .part，下次重跑从断点续传，不从 0 重下；
# 失败也不删 .part（缓存只认无 .part 后缀的正式文件，半截文件不会被误用）。
# 心跳间隔可用 KVM_DOWNLOAD_HEARTBEAT_SECS 覆盖（测试用）。
wget_quiet_progress() { # $1=URL $2=输出文件
    local url=$1 out=$2 pid rc=0 hb=${KVM_DOWNLOAD_HEARTBEAT_SECS:-10}
    local bytes pct rate elapsed size_h speed_h msg start now log
    log="${TMPDIR:-/tmp}/kvm-dl-$$.log"
    echo "[info] downloading cloud image..."
    start=$(date +%s)
    wget_for_url "$url" --progress=dot:giga --continue --tries=2 --timeout=30 -O "$out" 2>"$log" &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        sleep "$hb"
        kill -0 "$pid" 2>/dev/null || break
        bytes=$(file_bytes "$out")
        # wget 进度用 \r 刷新：取日志里最后一次出现的 NN%
        pct=$(awk 'BEGIN { RS = "\r" }
            { s = $0; while (match(s, /[0-9]+%/)) { p = substr(s, RSTART, RLENGTH - 1); s = substr(s, RSTART + RLENGTH) } }
            END { if (p != "") print p }' "$log") || pct=""
        size_h=$(human_size "$bytes")
        now=$(date +%s)
        elapsed=$(( now - start ))
        [ "$elapsed" -gt 0 ] || elapsed=1
        rate=$(( bytes / elapsed ))
        speed_h=$(human_size "$rate")
        if [ -n "$pct" ]; then
            msg="[info] still downloading... ${size_h} so far (${pct}%, ${speed_h}/s)"
        else
            msg="[info] still downloading... ${size_h} so far (${speed_h}/s)"
        fi
        echo "$msg"
    done
    wait "$pid" || rc=$?
    rm -f "$log"
    if [ "$rc" -ne 0 ]; then
        if [ -s "$out" ]; then
            die "download failed: $url (partial kept at $out; rerun to resume)"
        fi
        rm -f "$out"
        die "download failed: $url"
    fi
    echo "[ok] download complete: $(basename "$out")"
}

# 尽力下载（无校验文件时 404/超时都算正常）：退出码恒 0，是否成功由调用方看输出文件是否非空。
# 走 log_try 调用，失败不告警；--quiet 避免 404 噪声进 GUI 日志。
wget_try_best_effort() { # $1=URL $2=输出文件
    if ! wget_for_url "$1" --quiet --tries=1 --timeout=20 -O "$2"; then
        :
    fi
    return 0
}

# 下载云镜像的校验文件（可选）：<镜像URL>.CHECKSUM 与 <镜像URL>.CHECKSUM.asc，
# 与缓存镜像放一起（<cache>.CHECKSUM / <cache>.CHECKSUM.asc），供 cache-list 列表校验。
# 源站没有该文件时只打印 skipped，不影响创建流程；已下载过的不重复拉。
fetch_image_checksum_sidecars() { # $1=URL $2=缓存镜像路径
    local url=$1 cache=$2 s target tmp
    for s in .CHECKSUM .CHECKSUM.asc; do
        target="$cache$s"
        if [ -s "$target" ]; then
            continue
        fi
        tmp="$target.part"
        log_try "download $(basename "$target")" wget_try_best_effort "$url$s" "$tmp"
        if [ -s "$tmp" ]; then
            mv -f "$tmp" "$target"
            echo "[info] checksum file downloaded: $(basename "$target")"
        else
            rm -f "$tmp"
            echo "[info] no $(basename "$target") on server (skipped)"
        fi
    done
}

# 按 os-variant 找已下载过的云镜像缓存：联网解析目录失败时直接用它，
# 不必因为镜像站目录临时不可达就否定本地已有镜像。只匹配同版本/同架构，避免旧版顶包。
cached_cloud_image_for() { # $1=osvar -> 缓存路径或空（总是返回 0）
    local osvar=$1 rel pair u b
    case "$osvar" in
        fedora*)
            rel=$(printf '%s' "$osvar" | tr -d '-')
            rel=${rel#fedora}
            rel=${rel%%[!0-9]*}
            [ -n "$rel" ] || return 0
            ls -1 "$VM_DIR"/.cache-Fedora-Cloud-Base-Generic-"${rel}"-*.qcow2 2>/dev/null \
                | LC_ALL=C sort -V | tail -1 || true
            return 0
            ;;
    esac
    # 非 Fedora 的默认镜像可由 cloud_img_pair 离线推出（不联网）。国内源与官方源
    # 的文件名可能不同（如 Ubuntu: noble-server-cloudimg-amd64.img 对
    # ubuntu-24.04-server-cloudimg-amd64.img），而缓存按 URL basename 命名；
    # 所以两种来源的缓存名都要查，否则换源/换路线后就会把已下好的镜像重下 580MB。
    pair=$(cloud_img_pair "$osvar" 2>/dev/null) || pair=""
    [ -n "$pair" ] || return 0
    for u in $pair; do
        case "$u" in
            http://*|https://*) ;;
            *) continue ;;
        esac
        b="$VM_DIR/.cache-$(basename "$u")"
        if [ -s "$b" ]; then
            printf '%s\n' "$b"
            return 0
        fi
    done
    return 0
}

# ---------- oslist：列出本机可用的 os-variant（create 的 -o 值） ----------
# 来源是宿主机的 osinfo-db；列不出来的系统照样能装，用最接近的代号即可。
# 人读列表之外，末尾追加一个 ---OSIDS--- 块（每行一个短 ID）给 GUI 读:
# 创建虚拟机的 os-variant 下拉候选来自这里，GUI 不必再去猜三种工具的输出格式
OSLIST_FILTER='ubuntu|debian|rocky|almalinux|centos|fedora|opensuse|suse|win|freebsd'

# 把筛选后的清单行变成给机器读的短 ID 块。三种工具输出都认:
# * osinfo-query 表格 "  ubuntu24.04 | Ubuntu 24.04 LTS | 24.04" → 取 | 前第一列
# * virt-install 2.x "ubuntu20.04 : Ubuntu 20.04"               → 取 : 前
# * virt-install 4.x "ubuntu24.04, ubuntunoble"（id + 别名，没有 osinfo-tools
#   时的输出）→ 按逗号拆开逐个输出；别名也是合法的 create -o 值
emit_osids() { # $1=筛选后的清单行（可空）
    echo "$OSIDS_BEGIN"
    printf '%s\n' "$1" | awk 'NF {
        line = $0
        sub(/[|:].*/, "", line)
        n = split(line, tok, ",")
        for (i = 1; i <= n; i++) {
            t = tok[i]
            gsub(/^[ \t]+|[ \t]+$/, "", t)
            if (t != "") print t
        }
    }'
    echo "$SECTIONS_END"
}

do_oslist() {
    need_cmd virt-install
    echo "== OS variants (-o) known to this host, common families =="
    echo "   (full power: any OS can be installed; the id only tunes virtual hardware)"
    echo ""

    local rows="" matched rich=0
    if command -v osinfo-query >/dev/null 2>&1; then
        # osinfo-tools 提供: 带名称和版本号的详细信息
        rich=1
        rows=$(osinfo-query os --fields short-id,name,version 2>/dev/null || true)
    else
        # 只装了 virt-install 时的兜底: --osinfo list(4.x) / --os-variant list(2.x)
        rows=$(virt-install --osinfo list 2>/dev/null || true)
        [ -n "$rows" ] || rows=$(virt-install --os-variant list 2>/dev/null || true)
    fi
    # 常用系统筛选: 人读列表与末尾的短 ID 块用同一份正则、同一批行，两边不会各列各的
    matched=$(printf '%s\n' "$rows" | grep -iE "$OSLIST_FILTER" || true)
    if [ "$rich" = 1 ]; then
        if [ -n "$matched" ]; then
            printf '%s\n' "$matched"
        else
            echo "   (none matched; update osinfo-db with your package manager, or run: kvm-setup.sh osdb-update)"
        fi
        echo ""
        echo "Full list: osinfo-query os"
    else
        if [ -z "$rows" ]; then
            echo "   (virt-install could not list variants; install osinfo-tools with your package manager)"
        elif [ -n "$matched" ]; then
            printf '%s\n' "$matched"
        else
            echo "   (none matched in: $rows)"
        fi
        echo ""
        echo "Richer list: install osinfo-tools with your package manager, then: osinfo-query os"
    fi

    echo ""
    echo "Example: sudo bash $0 create -n vm1 --cloud -o ubuntu24.04 -p 'YourPass123'"
    emit_osids "$matched"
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
        | grep -oE 'fedora[0-9]+' | grep -oE '[0-9]+' | LC_ALL=C sort -n | tail -1 || true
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
            log_try "apt-get update" apt_get update -qq
            log_cmd "apt install osinfo-db-tools" apt_get install -y osinfo-db-tools \
                || die "apt-get install osinfo-db-tools failed"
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
        log_try "apt-get update" apt_get update -qq
        log_cmd "apt upgrade osinfo-db" apt_get install --only-upgrade -y osinfo-db \
            || echo "[info] apt osinfo-db: skipped (already newest in repo)"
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
        from=$(ls -1 "$uh/$APP_DIR"/osinfo-db-*.tar.xz 2>/dev/null | LC_ALL=C sort -V | tail -1 || true)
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
