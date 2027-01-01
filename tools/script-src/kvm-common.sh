
# 跨片段常量：kvm-actions.sh / GUI 读取
# shellcheck disable=SC2034
VM_DIR="/var/lib/libvirt/images"

TS=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="/var/backups/kvm-config/$TS"

die() {
    echo "[ERROR] $*" >&2
    log_on_die "$@"
    exit 1
}

on_error() {
    local rc=$1 cmd=$2 line=$3
    log_fail_resolve "$cmd" "$line" "${FUNCNAME[1]:-main}"
    cmd="$LOG_FAIL_CMD"; line="$LOG_FAIL_LINE"
    log_on_error "$rc" "$cmd" "$line"
    echo "" >&2
    echo "[ERROR] kvm-setup.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    [ -d "$BACKUP_DIR" ] && echo "Configs backed up at: $BACKUP_DIR" >&2
    # 兜底已登记而变更做到一半失败了: 立即回滚，不等定时器——半套桥接比不桥接更糟
    if type net_guard_pending >/dev/null 2>&1 && net_guard_pending \
            && [ ! -f "$NET_GUARD_DIR/confirmed" ]; then
        echo "Rolling back the half-applied network change now..." >&2
        net_rollback_cmd >&2 || true
    fi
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

# ---------- 宿主机识别：架构 / 包管理家族 / libvirt 判活 ----------
# 只在"装/卸 KVM 本体"和选云镜像时用到；其余子命令只依赖 virsh。
# 判定一律看机器上真实存在的命令，不按 os-release 的 ID 查表: 国产衍生版
# （麒麟/openEuler/UOS…）的 ID 大小写、ID_LIKE 的分隔符写法都不统一，查表每漏
# 一个就要发版；能力检测天然覆盖所有衍生版。os-release 只用于日志显示和消歧。

OS_RELEASE_FILE="/etc/os-release"

# 宿主机 CPU 架构（x86_64 / aarch64 …）。KVM 只能跑与宿主机同架构的 guest
host_arch() { uname -m; }

# 发行版显示名（日志用），如 "Ubuntu 24.04.1 LTS (ubuntu)"；读不到时为 "unknown distro"
distro_label() {
    local pretty="" id=""
    if [ -r "$OS_RELEASE_FILE" ]; then
        # 不 source：os-release 由发行版控制，逐行取值更稳（ID 可能带大写，如 openEuler）
        pretty=$(sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "$OS_RELEASE_FILE" | head -1)
        id=$(sed -n 's/^ID="\{0,1\}\([^"]*\)"\{0,1\}[[:space:]]*$/\1/p' "$OS_RELEASE_FILE" | head -1)
    fi
    echo "${pretty:-unknown distro}${id:+ ($id)}"
}

# os-release 的 ID_LIKE + ID（小写、空格分隔；兼容 "rhel fedora" 与 "rhel,fedora" 两种写法）
os_release_like() {
    local out=""
    [ -r "$OS_RELEASE_FILE" ] \
        && out=$(sed -n -e 's/^ID_LIKE=//p' -e 's/^ID=//p' "$OS_RELEASE_FILE" \
                | tr -d '"' | tr ',\t' '  ' | tr 'A-Z' 'a-z' | tr -s ' \n' '  ')
    echo "${out% }"
}

# 包管理家族: deb | rhel | suse。按机器上实际存在的包管理器判定，
# 输出家族并返回 0；一个都不认识时输出空、返回 1。
# 极少见的混装机器可用 KVM_SETUP_FAMILY=deb|rhel 强制（sudo -E 会保留该变量）。
detect_family() {
    case "${KVM_SETUP_FAMILY:-}" in
        '') ;;
        deb|rhel|suse) echo "$KVM_SETUP_FAMILY"; return 0 ;;
        *) die "KVM_SETUP_FAMILY must be deb, rhel or suse (got '$KVM_SETUP_FAMILY')" ;;
    esac
    local has_apt=0 has_dnf=0 has_yum=0 has_zyp=0
    command -v apt-get >/dev/null 2>&1 && has_apt=1
    command -v dnf     >/dev/null 2>&1 && has_dnf=1
    command -v yum     >/dev/null 2>&1 && has_yum=1
    command -v zypper  >/dev/null 2>&1 && has_zyp=1
    if [ "$has_apt" = 1 ]; then
        # apt 与 dnf/yum 同时存在（有人在 rpm 系上装了 apt 工具）: 看 os-release 的倾向
        if [ $((has_dnf + has_yum)) -gt 0 ]; then
            case " $(os_release_like) " in
                *" rhel "*|*" fedora "*|*" centos "*) echo rhel ;;
                *) echo deb ;;
            esac
            return 0
        fi
        echo deb; return 0
    fi
    if [ $((has_dnf + has_yum)) -gt 0 ]; then echo rhel; return 0; fi
    if [ "$has_zyp" = 1 ]; then echo suse; return 0; fi
    return 1
}

# install/uninstall 用: 取家族；不支持时给出可执行的手动指引后退出
require_family() { # $1=动作名（错误信息用）
    local family
    family=$(detect_family) || true
    case "$family" in
        deb|rhel) echo "$family" ;;
        suse) die "openSUSE/SLES hosts are not supported by '$1' yet. Install manually:
    zypper install -t pattern kvm_server kvm_tools
The other kvm-setup.sh subcommands only need virsh and will work afterwards." ;;
        *) die "cannot tell the package family of this host ($(distro_label)):
no apt-get / dnf / yum / zypper in PATH. Install qemu-kvm + libvirt + virt-install
manually, or force a family: sudo -E KVM_SETUP_FAMILY=deb|rhel bash $0 $1" ;;
    esac
}

# 家族对应的包管理命令（rhel 优先 dnf，老系统回落 yum）
pkg_manager() { # $1=family
    case $1 in
        deb)  echo apt-get ;;
        rhel) if command -v dnf >/dev/null 2>&1; then echo dnf; else echo yum; fi ;;
        suse) echo zypper ;;
    esac
}

# KVM 本体的包名: install 与 uninstall 共用同一份清单，按家族 + 宿主机架构选。
# $1=family(deb|rhel)  $2=是否带图形界面(0|1)  输出空格分隔的包名
kvm_pkgs() {
    local pkgs
    case "$1" in
        deb)
            case "$(host_arch)" in
                aarch64)
                    # Debian/Ubuntu 把 aarch64 的 qemu 放在 qemu-system-arm 包里；
                    # qemu-efi-aarch64 是 UEFI 固件，ARM guest 只能 UEFI 启动
                    pkgs="qemu-system-arm qemu-efi-aarch64 libvirt-daemon-system libvirt-clients virtinst qemu-utils" ;;
                *)
                    # 用 qemu-system-x86 而不是 qemu-kvm：新版 Ubuntu(26.04+) 上
                    # "qemu-kvm" 变成了虚拟包，必须显式选实现；
                    # qemu-system-x86 在所有版本上都是具体存在的包
                    pkgs="qemu-system-x86 libvirt-daemon-system libvirt-clients virtinst qemu-utils" ;;
            esac ;;
        rhel)
            # qemu-kvm 是具体包: 只含本架构的 qemu-system-*（RHEL 系不带跨架构的 TCG 模拟）
            pkgs="qemu-kvm libvirt virt-install" ;;
        *) die "unsupported package family: $1" ;;
    esac
    [ "$2" -eq 1 ] && pkgs="$pkgs virt-manager"
    echo "$pkgs"
}

# libvirt 判活: 单体 libvirtd 或模块化 virtqemud.socket 任一 active 即可用。
# Fedora 35+ / openSUSE Leap 16 默认用模块化 daemon: virtqemud.service 由 socket
# 按需拉起，平时 inactive 是正常的，不能拿它判"libvirtd 没运行"。
libvirt_state() {
    local s
    s=$(systemctl is-active libvirtd 2>/dev/null || true)
    [ "$s" = "active" ] && { echo active; return 0; }
    s=$(systemctl is-active virtqemud.socket 2>/dev/null || true)
    [ "$s" = "active" ] && { echo active; return 0; }
    echo "${s:-inactive}"
}

# 启用 libvirt，但"启用哪一套"跟随发行版的默认选择，不替发行版做决定:
#   * 单体 libvirtd（Ubuntu/Debian、RHEL/Rocky/Alma 8/9）: 包装完就是 enabled
#   * 模块化 virtqemud/virtnetworkd…（Fedora 35+、Leap 16）: 包的安装脚本已把各
#     .socket 设为 enabled；两套同时启用会在同一个 socket 路径上冲突
# 所以只看"装完后谁被设成了 enabled"；都没启用时，有 virtqemud.socket 单元就走
# 模块化，否则兜底启用单体。
enable_libvirt() {
    local monolithic=1
    if [ "$(systemctl is-enabled libvirtd 2>/dev/null || true)" != "enabled" ] \
       && [ -n "$(systemctl list-unit-files virtqemud.socket --no-legend 2>/dev/null || true)" ]; then
        monolithic=0
    fi
    if [ "$monolithic" -eq 1 ]; then
        systemctl enable --now libvirtd
        return 0
    fi
    local u
    for u in virtqemud virtnetworkd virtstoraged virtsecretd virtnodedevd virtnwfilterd; do
        systemctl enable --now "$u.socket" 2>/dev/null || true
    done
    echo "[info] libvirt runs as modular daemons here (virtqemud.socket etc., started on demand)"
}

# 本机 osinfo-db 是否认识这个 os-variant。稳定版发行版的 osinfo-db 普遍偏旧
# （RHEL/Rocky 8/9 的库里没有 ubuntu24.04），virt-install 4.x 遇到不认识的值会
# 直接报错退出。认识返回 0；不认识返回 1；拿不到清单（没装 osinfo 且 virt-install
# 太旧）返回 2，调用方此时不要改动 os-variant。
osvar_known() { # $1=osvar
    local list=""
    if command -v osinfo-query >/dev/null 2>&1; then
        list=$(osinfo-query os --fields short-id 2>/dev/null || true)
    fi
    if [ -z "$list" ]; then
        list=$(virt-install --osinfo list 2>/dev/null || true)
        [ -n "$list" ] || list=$(virt-install --os-variant list 2>/dev/null || true)
    fi
    [ -n "$list" ] || return 2
    # 三种输出统一取首字段: osinfo-query 表格 "  ubuntu24.04 |"、--osinfo list 的
    # "ubuntu24.04"、旧 --os-variant list 的 "ubuntu20.04 : Ubuntu 20.04 LTS"。
    # virt-install 4.x 没装 osinfo-tools 时每行是 "id, 别名"（ubuntu24.04, ubuntunoble），
    # 别名也是合法 -o 值，按逗号拆开逐个匹配——旧实现只取行首字段，ubuntu 系列全拖着
    # 尾逗号，真机被误判成 unknown 并回落 generic（91-log）。
    # 不用 grep -q: 它一命中就退出，上游 awk 可能吃 SIGPIPE 被 pipefail 判成失败
    printf '%s\n' "$list" | awk '
        {
            line = $0
            sub(/^[ \t]+/, "", line)
            if (line == "") next
            if (index(line, "|") > 0) {
                sub(/\|.*/, "", line)
                sub(/[ \t]+$/, "", line)
                if (line != "") print line
                next
            }
            if (index(line, ":") > 0) {
                sub(/:.*/, "", line)
                sub(/[ \t]+$/, "", line)
                if (line != "") print line
                next
            }
            n = split(line, tok, ",")
            for (i = 1; i <= n; i++) {
                t = tok[i]
                gsub(/^[ \t]+|[ \t]+$/, "", t)
                if (t != "") print t
            }
        }' | grep -x -- "$1" >/dev/null
}

# ---------- GUI ↔ 脚本约定：密钥走 stdin，结果走结果块 ----------
# 其他脚本需要传密码或回传机器可读的结果时可以照用这两条约定。

# 1) 密钥经 stdin 传入，不放在命令行上——命令行在远端 ps 和 GUI 的诊断日志里都可见。
#    每个密钥占一行 "__SECRET__<key>=<值>"。只认带前缀的行，其余行读出来就丢：
#    sudo -S 的密码也在 stdin 上，sudo 凭据还在缓存期时它不会读走那一行，
#    "读第一行当密码"会把 sudo 密码误当成密钥。
STDIN_SECRET_PREFIX="__SECRET__"
# 2) 给机器读的结果放在 ---RESULT-BEGIN--- / ---RESULT-END--- 之间（KEY=VALUE 行），
#    GUI 解析后整块不进日志面板与任务历史。密码这类值只走这里。
RESULT_BEGIN="---RESULT-BEGIN---"
RESULT_END="---RESULT-END---"
# 3) 给机器读的"小节"用 ---名字--- 标记切段，内容不敏感、可以进日志（密码只走结果块）。
#    解析方在 setup-gui/src/ui/kvm.rs，标记改动需两边同步:
#      ---VMINV---    每台 VM 一行 名称|状态|IP|MAC|磁盘占用（inventory）
#      ---STORAGE---  宿主镜像目录的 df 行（inventory）
#      ---BRIDGES---  每行一个宿主机网桥名（inventory）
#      ---OSIDS---    每行一个常用 os-variant 短 ID（oslist）
#      ---END---      收尾标记: 缺了它说明输出被截断（SSH 半路断开等），解析方应丢弃整份
# 结果块分隔符常量：GUI 侧按名解析
# shellcheck disable=SC2034
INV_BEGIN="---VMINV---"
# 结果块分隔符常量：GUI 侧按名解析
# shellcheck disable=SC2034
STORAGE_BEGIN="---STORAGE---"
# 结果块分隔符常量：GUI 侧按名解析
# shellcheck disable=SC2034
BRIDGES_BEGIN="---BRIDGES---"
# 结果块分隔符常量：GUI 侧按名解析
# shellcheck disable=SC2034
OSIDS_BEGIN="---OSIDS---"
# 结果块分隔符常量：GUI 侧按名解析
# shellcheck disable=SC2034
SECTIONS_END="---END---"
# 网桥从 sysfs 直读（/sys/class/net/<名>/bridge 存在即网桥），不依赖 virsh；
# 测试里会把它指到临时目录
SYSFS_NET="${SYSFS_NET:-/sys/class/net}"

# 从 stdin 取一个密钥: $1=key，密钥写到 stdout。
# 交互终端下提示输入；否则逐行找 "__SECRET__<key>=" 行，
# 遇到 EOF 或 30 秒没有新输入仍未找到则返回 1（不会无限等）。
secret_from_stdin() { # $1=key
    local key=$1 line secret=""
    if [[ -t 0 ]]; then
        read -r -s -p "$key: " secret
        echo >&2
        printf '%s\n' "$secret"
        return 0
    fi
    while IFS= read -r -t 30 line; do
        case "$line" in
            "${STDIN_SECRET_PREFIX}${key}="*)
                printf '%s\n' "${line#"${STDIN_SECRET_PREFIX}${key}="}"
                return 0 ;;
        esac
    done
    return 1
}

# 输出机器可读的结果块: 各参数为 KEY=VALUE（值里不能有换行）
emit_result() {
    echo "$RESULT_BEGIN"
    printf '%s\n' "$@"
    echo "$RESULT_END"
}
