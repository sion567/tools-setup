#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# AUTO-GENERATED, DO NOT EDIT. Edit tools/script-src/ and run:
#   bash tools/gen-setup.sh
# ============================================================
# kvm-setup.sh —— Linux 宿主机的 KVM 装机与虚拟机管理工具
#
# 把一台新装好的 Linux 机器变成 KVM 宿主机，并负责后续虚拟机的
# 日常管理。与本内网工具链配套使用。
#
# 支持范围（v1.16 起）:
#   宿主机 = apt 系（Ubuntu/Debian 及衍生）或 dnf/yum 系（Fedora/RHEL/Rocky/
#   Alma/CentOS Stream 及 openEuler、麒麟 V10 等 RHEL 血统衍生版），x86_64 与
#   aarch64。除 install/uninstall 外的子命令只依赖 virsh，与发行版无关。
#   openSUSE/SLES(zypper)、Alpine、Arch 不在范围内：install 会明确报错并给出
#   手动安装指引。aarch64 宿主机上的 create --cloud 尚未在真机验证（缺测试机），
#   其余路径与 x86_64 相同。
#
# 用法:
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
#   * bridge/unbridge 会把宿主机 IP 在网卡与网桥之间挪，SSH 会话大概率断掉。
#     改网络带"确认或回滚"兜底（与 netplan/NetworkManager 后端无关）: 变更前登记一个
#     N 秒后自动还原的定时器（默认 180 秒），确认了才取消。交互终端默认开启
#     （回车确认 / Ctrl+C 立即回滚）；会话断了就从新地址另开一条 SSH 执行
#     `sudo bash kvm-setup.sh net-confirm`。没人确认就自动回滚，不用去捞物理控制台
#   * 兜底出现以前 netplan 路径靠 netplan try: 它只在本会话活着时才等得到确认，
#     而会话必断，于是它收到挂断信号就自己回滚（v1.17 起不再使用）
#   * create --cloud 通过代理环境下载云镜像（先跑 setup-proxy.sh 并重新登录）
#   * stop 是优雅关机（保留 VM）；destroy 是永久删除 VM+磁盘，两者别混
#   * 旧版脚本留下的 netplan try 残留仍可能挡住后续 netplan apply: 网络切换瞬间
#     旧会话冻住时，残留的 netplan try 进程会持有 /run/netplan/netplan-try.ready 锁。清理三步:
#       pkill -f "netplan try"
#       rm -f /run/netplan/netplan-try.ready
#       netplan apply
#     预防: 这类命令别带 | tee 管道；有条件就在物理控制台跑
#   * 本文件注释为中文说明；所有运行时输出保持英文，避免服务器终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.20"
# v1.19 destroy 新增 --snapshot：删除前先打内部快照（tag 自动 snap-<时间戳>，随磁盘走），
#       快照失败直接中止、原 VM 不动；清单行「销毁」按钮始终直接删，快照只在
#       GUI「永久删除 VM」卡片勾选时走（原 KVM 页全局复选框已移除）
# v1.18 emit_osids 兼容 virt-install 4.x 的别名格式: --osinfo list 每行是"id, 别名, 别名"
#       （没有 osinfo-tools 的宿主机就是这种输出），此前只取行首字段导致带别名的 ID
#       全部拖着尾逗号（如 "ubuntu25.10,"）——GUI 端校验不过，ubuntu 系列整族从候选里消失。
#       现在表格取 | 前、2.x 取 : 前、4.x 按逗号拆开逐个输出（别名也是合法 -o 值）
# v1.17 改网络带"确认或回滚"兜底: bridge/unbridge 变更前登记 N 秒后自动还原的定时器，
#       与 netplan/NetworkManager 后端无关，新增 net-confirm/net-rollback；
#       变更本体在独立于会话的子进程里跑，SSH 断了也做得完；nmcli 桥接的备份挪到变更之前
# v1.17 机器可读输出契约: 新增只读子命令 inventory（GUI 清单刷新改跑它，逻辑可单测），
#       oslist 末尾追加 ---OSIDS--- 短 ID 块；磁盘占用改为问 libvirt（domblklist），
#       不再只认默认目录的同名文件
# v1.16 多发行版: 按包管理器能力判定家族(detect_family)，install/uninstall 支持 deb/rhel；
#                libvirt 判活兼容模块化 daemon(Fedora)；探测/check/云镜像适配 aarch64；
#                新增 AlmaLinux/Rocky 云镜像；未知 os-variant 回落 generic；
#                nmcli 桥接在 DHCP 连接上不再直接失败
# v1.15 快照/克隆/按 os-variant 选云镜像/osinfo-db 更新

# 调试模式: sudo DEBUG=1 bash kvm-setup.sh <action> ... 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

# >>> LOG-MODULE-BEGIN (copied from tools/script-src/log.sh; keep in sync) >>>
# 统一日志模块（规范源：tools/script-src/log.sh；生成物由 gen-setup.sh 经模板占位符注入，独立脚本内嵌同一份并逐字校验）
# 注意：本文件会原样进入生成物，注释里不能出现生成器的占位符写法（gen-setup.sh 见到会判为残留）。
# 目的：出了 error 能快速定位。终端输出保持原样，文件里比终端多三样：
#   1) 全量抄送（.log）：终端看到的每一行（含命令自己的输出和报错）按原样落盘
#   2) 事件（.evt）：带墙上时钟和相对秒数的步骤起止、耗时、被吞命令的输出与退出码、变更
#   3) 失败现场：die / on_error 时自动采集本脚本登记的领域（log_diag_register）
# 红线：[STATUS] / ---…--- 等契约行原样经过，不加前缀、不打时间戳（时间戳只进文件）。
# 环境变量:
#   LOG_DIR              日志根目录（默认 /var/log/linux-setup）；设为空值 = 不落盘
#   LOG_TEE=1            全量抄送开关（0 = 只记事件；此时没有心跳）
#   LOG_SLOW_SECS=30     log_cmd 耗时达到它就在终端打 [warn] slow
#   LOG_KEEP=30          每个脚本保留最近多少次运行
#   LOG_MAX_CAPTURE=4000 被吞命令 / 现场的单条输出写进文件的最大字符数
#   HEARTBEAT_INTERVAL   log_cmd 包装的命令静默多久打一行 still running（默认 60；0 = 关）；
#                        行内秒数是「距上次输出的累计静默时长」（10s/20s/30s 递增）
#   LOG_HB_POLL=5        心跳检查的间隔秒
#   TRACE=0              1 = set -x 追踪只写事件文件，终端不变
LOG_DIR="${LOG_DIR-/var/log/linux-setup}"
LOG_NAME="" LOG_FILE="" LOG_EVT="" LOG_START=0 LOG_PID="" LOG_HB_PID=""
LOG_AT_EXIT=()
LOG_DIAG_DOMAIN="${LOG_DIAG_DOMAIN:-}"
# log_cmd 失败时记下真实命令与调用点：ERR trap 会落在模块内的 return "$rc" 上，
# on_error 用 log_fail_resolve 换回它们（trap 看到的只是 "return \"$rc\"" 与模块行号）
# shellcheck disable=SC2034  # 部分独立脚本没有 on_error，由调用方（on_error）读取
LOG_CMD_FAIL_PENDING=0 LOG_CMD_FAIL_CMD="" LOG_CMD_FAIL_SITE="" LOG_CMD_FAIL_TRAPFN="" LOG_CMD_FAIL_TRAPLINE=""
# shellcheck disable=SC2034
LOG_FAIL_CMD="" LOG_FAIL_LINE=""

_log_mask() { # 过滤器：URL 里的密码、--password/--token 的值打码；含 __SECRET__ 的整行只留占位
    #      用法：printf '%s\n' "$text" | _log_mask
    sed -E 's#(://[^:/@ ]+):[^@/ ]+@#\1:***@#g; s#(--?(password|passwd|pass|token|secret)[= ])[^ ]+#\1***#g; s#^.*__SECRET__.*$#[redacted: contains __SECRET__]#'
}

_log_ts() { date '+%F %T'; }

_log_num() { # $1=变量名 $2=默认值：取环境里给的值，不是非负整数就回退默认
    local v="${!1:-$2}"
    case "$v" in ''|*[!0-9]*) v="$2" ;; esac
    printf -v "$1" '%s' "$v"
}

_log_evt() { # 只进事件文件：墙上时钟 + 相对秒数 + 文本
    [ -n "$LOG_EVT" ] || return 0
    printf '%s [+%ds] %s\n' "$(_log_ts)" "$((SECONDS - LOG_START))" "$*" | _log_mask >> "$LOG_EVT" || true
}

_log_evt_block() { # $1=标题行 $2=多行文本（缩进后跟在标题后面，超过 LOG_MAX_CAPTURE 截断）
    [ -n "$LOG_EVT" ] || return 0
    local head="$1" body="$2" max="${LOG_MAX_CAPTURE:-4000}"
    [ "${#body}" -le "$max" ] || body="${body:0:$max}
... ($((${#body} - max)) more chars truncated)"
    _log_evt "$head"
    [ -n "$body" ] || return 0
    printf '%s\n' "$body" | _log_mask | sed 's/^/      | /' >> "$LOG_EVT" || true
}

log_header() { # 事件文件头：出问题时最先要看的环境
    echo "# name: $LOG_NAME   version: ${VERSION:-?}   bash: $BASH_VERSION"
    # 主机名取 bash 自带的 HOSTNAME，不调 hostname 命令：最小镜像（Fedora 45 WSL）里没有这个命令，
    # set -E 下命令替换里的 127 会触发 ERR trap，每次运行开头都多一行假的 "[ERROR] aborted"
    echo "# date: $(date '+%F %T %z')   host: ${HOSTNAME:-unknown}"
    echo "# os: $(grep -E '^(ID|VERSION_ID|PRETTY_NAME)=' /etc/os-release 2>/dev/null | tr '\n' ' ')   kernel: $(uname -r 2>/dev/null)"
    echo "# user: uid=$EUID sudo_user=${SUDO_USER:-}   cmdline: $(tr '\0' ' ' </proc/$$/cmdline 2>/dev/null)"
    echo "# proxy(session): http_proxy=${http_proxy:+set} https_proxy=${https_proxy:+set} no_proxy=${no_proxy:-${NO_PROXY:-}}"
}

log_init() { # log_init [名称]：放在 main() 的第一行。建本次的 .log/.evt，之后终端输出自动抄送
    LOG_NAME="${1:-${0##*/}}"; LOG_NAME="${LOG_NAME%.sh}"
    case "$LOG_NAME" in *[!A-Za-z0-9._-]*|'') LOG_NAME=setup ;; esac
    LOG_START=$SECONDS
    LOG_FILE=""; LOG_EVT=""; LOG_HB_PID=""
    LOG_PID=$BASHPID
    local dir="$LOG_DIR/$LOG_NAME" run
    [ -n "$LOG_DIR" ] || return 0                  # LOG_DIR 设为空值 = 不落盘
    _log_num LOG_SLOW_SECS 30; _log_num LOG_KEEP 30; _log_num LOG_MAX_CAPTURE 4000
    _log_num HEARTBEAT_INTERVAL 60; _log_num LOG_HB_POLL 5
    mkdir -p "$dir" 2>/dev/null || return 0        # 不是 root、目录只读：不落盘，也不打扰终端
    run="$(date +%Y%m%d-%H%M%S)-$$"
    LOG_EVT="$dir/$run.evt"
    : >> "$LOG_EVT" 2>/dev/null && chmod 600 "$LOG_EVT" 2>/dev/null || { LOG_EVT=""; return 0; }
    log_header >> "$LOG_EVT"
    if [ "${LOG_TEE:-1}" = "1" ]; then
        LOG_FILE="$dir/$run.log"
        : >> "$LOG_FILE" 2>/dev/null && chmod 600 "$LOG_FILE" 2>/dev/null || LOG_FILE=""
    fi
    if [ -n "$LOG_FILE" ]; then
        exec > >(tee -a "$LOG_FILE") 2>&1       # 之后 stdout / stderr 都原样经过 tee，终端不变
    fi
    trap '_log_exit' EXIT
    if [ "${TRACE:-0}" = "1" ]; then            # set -x 只进事件文件
        exec {LOG_XTRACE_FD}>>"$LOG_EVT"
        BASH_XTRACEFD=$LOG_XTRACE_FD
        PS4='+[${SECONDS}s] ${BASH_SOURCE##*/}:${LINENO}:${FUNCNAME[0]:-} '
        set -x
    fi
    local -a runs=()
    local f
    for f in "$dir"/[0-9]*-[0-9]*; do           # 轮转：同名脚本只留最近 LOG_KEEP 次
        [ -e "$f" ] || continue
        f="${f##*/}"; f="${f%.*}"
        case " ${runs[*]-} " in *" $f "*) ;; *) runs+=("$f") ;; esac
    done
    if [ "${#runs[@]}" -gt "$LOG_KEEP" ]; then
        for f in "${runs[@]:0:$(( ${#runs[@]} - LOG_KEEP ))}"; do rm -f "$dir/$f.log" "$dir/$f.evt"; done
    fi
}

log_at_exit() { # log_at_exit <函数名>…：退出时（结论行之后）依次调用。脚本原有的 EXIT trap 改成登记到这里，
    LOG_AT_EXIT+=("$@")   # 不要在 log_init 之后再挂 EXIT trap（会盖掉 _log_exit，结论行就没了）
}

_log_exit() { # EXIT trap。管道 / ( ) 子 shell 会继承本 trap：不是 log_init 所在的那个 shell 就直接返回
    local rc=$?
    [ "$BASHPID" = "$LOG_PID" ] || return "$rc"
    trap - EXIT
    _log_hb_stop
    [ -z "$LOG_EVT" ] || _log_evt "exit  rc=$rc ($((SECONDS - LOG_START))s)"
    [ -z "$LOG_FILE" ] || printf '[info] log: %s (events: %s)\n' "$LOG_FILE" "$LOG_EVT"
    local fn
    for fn in ${LOG_AT_EXIT[@]+"${LOG_AT_EXIT[@]}"}; do "$fn"; done
    exit "$rc"
}

log_info() { echo "[info] $*"; _log_evt "[info] $*"; }
log_ok() { echo "[ok] $*"; _log_evt "[ok] $*"; }
log_warn() { echo "[warn] $*" >&2; _log_evt "[warn] $*"; }
log_error() { echo "[ERROR] $*" >&2; _log_evt "[error] $*"; }

_log_hb_start() { # $1=标签：后台盯着抄送文件，HEARTBEAT_INTERVAL 秒没有新输出就打一行心跳
    LOG_HB_PID=""
    [ -n "$LOG_FILE" ] && [ "${HEARTBEAT_INTERVAL:-60}" -gt 0 ] 2>/dev/null || return 0
    local label="$1" parent=$BASHPID poll="${LOG_HB_POLL:-5}" every="${HEARTBEAT_INTERVAL:-60}"
    (
        local last idle=0 printed=0 now line=""
        last=$(wc -c <"$LOG_FILE" 2>/dev/null || echo 0)
        while :; do
            sleep "$poll" >/dev/null 2>&1 || break
            kill -0 "$parent" 2>/dev/null || exit 0     # 父进程没了（被 kill）就退出，不留孤儿
            now=$(wc -c <"$LOG_FILE" 2>/dev/null || echo 0)
            if [ "$now" != "$last" ]; then
                # 只落了上一行心跳自己的量 → 不算输出（tee 会把心跳写进 LOG_FILE，
                # 不排除的话自己的心跳会把 idle 归零，累计秒数永远涨不上去）
                if [ -n "$line" ] && [ "$now" -eq "$((last + ${#line} + 1))" ]; then
                    last=$now
                    continue
                fi
                last=$now; idle=0; printed=0; continue
            fi
            idle=$((idle + poll))
            # 心跳显示累计静默秒数（10s/20s/30s…一行比一行涨，肉眼可读进度）；
            # 打印节奏仍是每 every 秒一行（idle 与上次打印点的差值判断）
            if [ $((idle - printed)) -ge "$every" ]; then
                line="$(printf '[info] still running: %s (%ss without output)' "$label" "$idle")"
                printf '%s\n' "$line"
                last=$(( last + ${#line} + 1 ))   # 自己这行会经 tee 落盘，预记进基线
                printed=$idle
            fi
        done
    ) &
    LOG_HB_PID=$!
}

_log_hb_stop() {
    [ -n "$LOG_HB_PID" ] || return 0
    kill "$LOG_HB_PID" 2>/dev/null || true
    wait "$LOG_HB_PID" 2>/dev/null || true
    LOG_HB_PID=""
}

_log_call_site() { # log_cmd 内部调用：跳过日志模块自己的包装函数，输出真实调用点 file:line (func)
    local i=1 fn line src
    while [ "$i" -lt "${#FUNCNAME[@]}" ]; do
        fn="${FUNCNAME[$i]}"
        case "$fn" in
            log_cmd|log_net|log_try|log_probe|log_swallow|run_with_heartbeat) i=$((i + 1)); continue ;;
        esac
        line="${BASH_LINENO[$((i - 1))]}"
        src="${BASH_SOURCE[$i]:-}"
        printf '%s:%s (%s)' "${src##*/}" "$line" "${fn:-main}"
        return 0
    done
    printf 'unknown'
}

# shellcheck disable=SC2034  # 输出给调用方的 on_error 读取
log_fail_resolve() { # on_error 开头调用：$1=BASH_COMMAND $2=LINENO $3=出错 surfaced 的函数（on_error 里取 ${FUNCNAME[1]:-main}）。
    # ERR trap 是在 log_cmd 的栈帧弹出之后才跑的，届时看到的「函数 + 行号」= log_cmd 失败当下眼里的
    # FUNCNAME[1] + BASH_LINENO[0]（失败时记在 LOG_CMD_FAIL_TRAPFN/TRAPLINE）。三项全对上才换——
    # 被 || rc=$? 接住的 log_cmd 失败会留下 PENDING，之后同一函数或别的函数在字面相同的
    # return "$rc" 上失败（函数可能相同，行号一定不同），不能算到它头上
    LOG_FAIL_CMD="$1"
    LOG_FAIL_LINE="$2"
    if [ "${LOG_CMD_FAIL_PENDING:-0}" = "1" ] && [ "$1" = 'return "$rc"' ] \
        && [ "${LOG_CMD_FAIL_TRAPFN:-}" = "${3:-main}" ] && [ "${LOG_CMD_FAIL_TRAPLINE:-}" = "$2" ]; then
        LOG_FAIL_CMD="$LOG_CMD_FAIL_CMD"
        LOG_FAIL_LINE="$LOG_CMD_FAIL_SITE"
        LOG_CMD_FAIL_PENDING=0
    fi
    return 0
}

log_cmd() { # log_cmd <标签> <命令…>：命令照常前台直跑（输出原样、可 Ctrl-C）；外层记起止与耗时，
            # 静默过久打心跳，失败时终端 [warn] 并原样返回退出码（set -e 下与直跑一样中止脚本）
    local label="$1"; shift
    local t0=$SECONDS rc=0 took site
    LOG_CMD_FAIL_PENDING=0
    _log_evt "run   [$label] $*"
    _log_hb_start "$label"
    "$@" || rc=$?
    _log_hb_stop
    took=$((SECONDS - t0))
    _log_evt "done  [$label] rc=$rc ${took}s"
    if [ "$rc" -ne 0 ]; then
        site=$(_log_call_site)
        LOG_CMD_FAIL_CMD=$(printf '%s' "$*" | _log_mask)
        LOG_CMD_FAIL_SITE="$site"
        # trap 是在 log_cmd 的栈帧弹出后跑的：届时看到的「函数 + 行号」就是现在眼里的 FUNCNAME[1] / BASH_LINENO[0]
        LOG_CMD_FAIL_TRAPFN="${FUNCNAME[1]:-main}"
        LOG_CMD_FAIL_TRAPLINE="${BASH_LINENO[0]:-0}"
        LOG_CMD_FAIL_PENDING=1
        log_warn "$label failed (exit=$rc, ${took}s)"
    elif [ "$took" -ge "${LOG_SLOW_SECS:-30}" ]; then
        log_warn "$label slow: took ${took}s (threshold ${LOG_SLOW_SECS:-30}s)"
    fi
    return "$rc"
}

log_try() { # log_try <标签> <命令…>：替代「cmd || true」里失败会影响后续的写法——不中止，但终端 [warn]
    local label="$1"; shift
    local t0=$SECONDS rc=0
    _log_evt "try   [$label] $*"
    _log_hb_start "$label"   # log_try 也可能包长命令（如内核固件 664MB 下载）：与 log_cmd 同心率
    "$@" || rc=$?
    _log_hb_stop
    _log_evt "done  [$label] rc=$rc $((SECONDS - t0))s"
    [ "$rc" -eq 0 ] || log_warn "$label failed (exit=$rc, $((SECONDS - t0))s) - continuing"
    return 0
}

log_probe() { # log_probe <标签> <命令…>：替代条件里的「cmd >/dev/null 2>&1」——终端安静，命令 / 输出 / 退出码只进文件
    local label="$1"; shift
    local rc=0 out
    out=$("$@" 2>&1) || rc=$?
    _log_evt_block "probe [$label] rc=$rc :: $*" "$out"
    return "$rc"
}

log_swallow() { # log_swallow <标签> <命令…>：替代「cmd >/dev/null 2>&1 || true」——终端安静、退出码归零
    log_probe "$@" || true
    return 0
}

log_chg() { # log_chg <动作> <对象> [结果 / 备份路径]：终端一行 + 事件 + 跨次台账 LOG_DIR/changes.log
    local act="$1" obj="$2" res="${3:-}"
    if [ -n "$res" ]; then echo "[chg] $act $obj -> $res"; else echo "[chg] $act $obj"; fi
    [ -z "$LOG_EVT" ] || _log_evt "chg   $act $obj${res:+ -> $res}"
    [ -s "$LOG_EVT" ] || return 0
    printf '%s %s %s %s%s\n' "$(_log_ts)" "$LOG_NAME" "$act" "$obj" "${res:+ -> $res}" \
        | _log_mask >> "$LOG_DIR/changes.log" || true
}

log_env_proxy() { # log_env_proxy <用途>：出网前记一行「会话和环境文件各自的代理与豁免」（只进文件）
    local f="${ENV_PROXY_FILE:-${KVM_ENV_PROXY_FILE:-/etc/environment}}" sess file
    sess="session: http_proxy=${http_proxy:-${HTTP_PROXY:-}} https_proxy=${https_proxy:-${HTTPS_PROXY:-}} no_proxy=${no_proxy:-${NO_PROXY:-}}"
    # grep 无匹配返回 1：set -e + pipefail 下会让整条赋值失败、直接中止脚本
    # （没跑过代理接入的机器，环境文件里就没有代理行），必须兜成空串
    file="file($f): $( { grep -iE '^(export[[:space:]]+)?(http|https|no|all)_proxy=' "$f" 2>/dev/null || true; } | tr '\n' ' ')"
    _log_evt "proxy [$1] $sess | $file"
    return 0
}

log_net() { # log_net <标签> <命令…>：出网命令 = 记路线 + log_cmd（起止、耗时、心跳、慢告警）
    local label="$1"; shift
    log_env_proxy "$label"
    log_cmd "$label" "$@"
}

log_diag_register() { LOG_DIAG_DOMAIN="$*"; }   # 领域（可写多个）：network / kvm / containerd / k8s / docker / registry / time / net

_log_diag_cmds() { # 每个领域一份清单，一行一条命令；写进事件文件，逐条超时，失败不影响脚本
    case "$1" in
        network) cat <<'D'
ip -br addr
ip route
nmcli -t -f NAME,DEVICE,STATE con show
netplan status
ls -l /etc/netplan
journalctl -u NetworkManager -u systemd-networkd -n 30 --no-pager
cat /run/linux-setup-net-rollback/state 2>/dev/null
cat /run/linux-setup-net-rollback/apply.log 2>/dev/null
cat /run/linux-setup-net-rollback/last.log 2>/dev/null
D
            ;;
        kvm) cat <<'D'
virsh list --all
systemctl is-active libvirtd virtqemud
journalctl -u libvirtd -u virtqemud -n 30 --no-pager
df -h /var/lib/libvirt
cat /run/linux-setup-net-rollback/state 2>/dev/null
cat /run/linux-setup-net-rollback/apply.log 2>/dev/null
cat /run/linux-setup-net-rollback/last.log 2>/dev/null
D
            ;;
        containerd) cat <<'D'
containerd --version
crictl info
crictl images
systemctl show -p MainPID,ActiveEnterTimestamp containerd
journalctl -u containerd -n 40 --no-pager
D
            ;;
        k8s) cat <<'D'
kubectl get node -o wide
kubectl get pod -A -o wide
crictl pods
crictl ps -a
journalctl -u kubelet -n 40 --no-pager
D
            ;;
        docker) cat <<'D'
docker info
docker ps -a
systemctl show -p MainPID,ActiveEnterTimestamp docker
journalctl -u docker -n 30 --no-pager
D
            ;;
        registry) cat <<'D'
docker ps -a --filter name=registry
docker logs --tail 30 registry
ss -ltnp
df -h /data
D
            ;;
        time) cat <<'D'
timedatectl
chronyc sources -v
chronyc tracking
systemctl status chrony systemd-timesyncd --no-pager
D
            ;;
        net) cat <<'D'
ip route
cat /etc/resolv.conf
grep -iE '^(export[[:space:]]+)?(http|https|no|all)_proxy=' /etc/environment
systemctl show -p MainPID,ActiveEnterTimestamp containerd docker
D
            ;;
        *)  printf '# unknown diag domain: %s\n' "$1" ;;
    esac
}

log_diag() { # log_diag <领域>：现场写进事件文件；die / on_error 自动调用，也可以手工调
    local domain="$1" cmd
    [ -n "$LOG_EVT" ] || return 0
    _log_evt "--- diag($domain) begin ---"
    local -a args
    while IFS= read -r cmd; do
        case "$cmd" in ''|'#'*) continue ;; esac
        read -r -a args <<< "$cmd"
        log_diag_run "${args[@]}"
    done <<< "$(_log_diag_cmds "$domain")"
    _log_evt "--- diag($domain) end ---"
    return 0
}

log_diag_run() { # $@=一条命令：10 秒超时，输出（截断）与退出码写进事件文件
    local rc=0 out
    out=$(timeout 10 "$@" 2>&1) || rc=$?
    _log_evt_block "diag  rc=$rc :: $*" "$out"
    return 0
}

_log_diag_all() { # 登记了哪些领域就采哪些。采集期间终端各打一行，不让 GUI 看门狗误判
    local d
    [ -n "$LOG_EVT" ] || return 0
    for d in $LOG_DIAG_DOMAIN; do
        printf '[info] diag: collecting %s ...\n' "$d"
        log_diag "$d"
    done
    printf '[info] diag: saved to %s\n' "$LOG_EVT"
    return 0
}

log_on_die() { # die() 里 exit 1 之前调用（die 自己的终端文案先出完）：记「谁在哪一行 die」并采现场
    local src="${BASH_SOURCE[2]:-${BASH_SOURCE[1]:-}}"
    _log_evt "die  $* (at ${FUNCNAME[2]:-}-${src##*/}:${BASH_LINENO[1]:-0})"
    _log_diag_all
    return 0
}

log_on_error() { # on_error() 里 local 那行之后调用：$1=rc $2=失败的命令 $3=行号
    _log_evt "abort rc=$1 at line $3 :: $2"
    _log_diag_all
    return 0
}
# <<< LOG-MODULE-END <<<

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

# 变更台账一行：net_guard_apply 的独立子进程里没有日志模块，此时只打 [chg] 到 apply.log
chg_note() { # $1=动作 $2=对象 [结果]
    (( ${DRY_RUN:-0} )) && return 0
    if [ "$(declare -F log_chg)" = "log_chg" ]; then
        log_chg "$@"
    else
        local res="${3:-}"
        if [ -n "$res" ]; then echo "[chg] $1 $2 -> $res"; else echo "[chg] $1 $2"; fi
    fi
}

# 真跑：执行并记台账（dry-run 打印「将要做」，真跑打印「做了」）。
# 自包含：导出给 net_guard_apply 的独立子进程，那里没有日志模块
# （与 setup-ip.sh 的 run_chg 保持同一形态：DRY_RUN 放行 + 有 log_cmd 走 log_cmd）
run_chg() { # $1=对象说明；其余=命令
    local what="$1"; shift
    if (( ${DRY_RUN:-0} )); then
        echo "[dry-run] $*"
        return 0
    fi
    local rc=0
    if [ "$(declare -F log_cmd)" = "log_cmd" ]; then
        log_cmd "$what" "$@" || rc=$?
    else
        "$@" || rc=$?
    fi
    chg_note "$what" "-> rc=$rc"
    return "$rc"
}

# ---------- 改网络的"确认或回滚"兜底（dead man's switch） ----------
# bridge / unbridge 会把宿主机 IP 在网卡与网桥之间挪，当前 SSH 会话大概率断掉。
# 这一套兜底与网络后端无关:
#   1) 变更前 net_guard_arm: 把一份自包含的还原脚本写到 /run（tmpfs，重启即清），
#      登记 N 秒后执行它的 systemd 临时定时器——不依赖会话，SSH 断了照样跑
#   2) 变更全部落地后 net_guard_finish: 这之后才接受确认（做到一半时的"确认"
#      等于把半成品配置留下），然后原地等
#   3) 确认来自哪里都行: 交互终端按回车，或另一条 SSH 连接执行
#      `kvm-setup.sh net-confirm`（GUI 会话断了就走这条）
#   4) 到点没人确认 -> 还原脚本把变更前的配置原样写回并重载 -> 自动回滚
# 同一块代码在 setup-ip.sh 里也有一份（脚本按单文件分发，不引共享库），改动请两边同步。
# 以前 netplan 路径靠 netplan try: 它只在本会话活着时才等得到确认，而会话必断，
# 于是它收到挂断信号就自己回滚——且 nmcli 路径完全没有回滚。
NET_GUARD_UNIT="linux-setup-net-rollback"
NET_GUARD_DIR="/run/linux-setup-net-rollback"
# 兜底开关: 1=开 0=关 -1=未指定（交互终端默认开，见 net_guard_resolve_default）
NET_GUARD=-1
NET_GUARD_SECS=180
# 变更本体在子进程里跑（见 net_guard_apply）: 这些函数与变量要原样带过去
# （bridge/unbridge 的变更函数参数全部显式传入，所以只需要备份目录）
NET_GUARD_EXPORT_FNS="run_chg chg_note"
NET_GUARD_EXPORT_VARS="BACKUP_DIR"

# 兜底是否开着。只认 1: 未指定时 NET_GUARD 是 -1，(( NET_GUARD )) 会把它当成真
net_guard_on() { [ "$NET_GUARD" -eq 1 ]; }

# 按运行留档：apply.log / last.log 每次运行前先改名保存，避免上一次的现场被覆盖（§6-12）
net_guard_rotate_log() { # $1=基础名（apply.log / last.log）
    local old="$NET_GUARD_DIR/$1" base="${1%.log}" f n=0
    [ -s "$old" ] || return 0
    mv "$old" "$NET_GUARD_DIR/$base-$(date +%Y%m%d-%H%M%S)-$$-$RANDOM.log" || log_warn "cannot rotate $old"
    for f in "$NET_GUARD_DIR/$base"-[0-9]*-[0-9]*.log; do
        [ -e "$f" ] || continue
        n=$((n + 1))
        [ "$n" -le 10 ] || rm -f "$f"
    done
}

# 登记一次延时回滚: $1=秒数，stdin=还原脚本正文（bash 片段；自包含，不能引用本脚本的
# 函数与变量）。还原脚本的输出追加到 $NET_GUARD_DIR/last.log，跑完留 done 标记。
# 返回 1 只有一种情况: 还原脚本没写成——此时调用方必须中止变更，不能裸奔
net_guard_schedule() {
    local secs=$1
    mkdir -p "$NET_GUARD_DIR" 2>/dev/null || true
    chmod 700 "$NET_GUARD_DIR" 2>/dev/null || true
    net_guard_rotate_log last.log
    rm -f "$NET_GUARD_DIR/confirmed" "$NET_GUARD_DIR/done" "$NET_GUARD_DIR/pid" \
        "$NET_GUARD_DIR/mode" "$NET_GUARD_DIR/last.log"
    {
        echo '#!/usr/bin/env bash'
        echo "# written by $(basename "$0") v$VERSION at $(date '+%F %T')"
        echo "# An unconfirmed network change is being reverted."
        echo "set -u"
        echo "exec >>'$NET_GUARD_DIR/last.log' 2>&1"
        echo "echo \"== \$(date '+%F %T') rolling back an unconfirmed network change\""
        cat
        echo "touch '$NET_GUARD_DIR/done'"
        echo "echo \"== rollback finished\""
    } > "$NET_GUARD_DIR/restore.sh" || return 1
    chmod 700 "$NET_GUARD_DIR/restore.sh" 2>/dev/null || true
    echo scheduled > "$NET_GUARD_DIR/state" || true
    # 上一次的单元若还挂着，先清掉，否则 systemd-run 会报 "unit already exists"
    systemctl stop "$NET_GUARD_UNIT.timer" "$NET_GUARD_UNIT.service" >/dev/null 2>&1 || true
    systemctl reset-failed "$NET_GUARD_UNIT.service" >/dev/null 2>&1 || true
    if systemd-run --unit="$NET_GUARD_UNIT" --on-active="$secs" \
            bash "$NET_GUARD_DIR/restore.sh" >/dev/null 2>&1; then
        echo systemd > "$NET_GUARD_DIR/mode"
    else
        # 没有 systemd（容器等）: 退到脱离会话的后台进程。不如定时器可靠（随系统关机消失），
        # 但对"SSH 会话断了没人确认"这个主要场景足够了
        setsid bash -c "sleep $secs; exec bash '$NET_GUARD_DIR/restore.sh'" \
            </dev/null >/dev/null 2>&1 &
        echo $! > "$NET_GUARD_DIR/pid"
        echo pid > "$NET_GUARD_DIR/mode"
        sleep 1
        net_guard_pending || return 1
    fi
    echo "[info] rollback armed: unless confirmed within ${secs}s the previous network config is restored"
}

# 是否还有待执行的回滚: 0=有 1=没有
net_guard_pending() {
    local mode=""
    [ -f "$NET_GUARD_DIR/mode" ] && mode=$(cat "$NET_GUARD_DIR/mode" 2>/dev/null)
    case "$mode" in
        systemd) [ "$(systemctl is-active "$NET_GUARD_UNIT.timer" 2>/dev/null || true)" = active ] ;;
        pid)
            [ -f "$NET_GUARD_DIR/pid" ] || return 1
            kill -0 "$(cat "$NET_GUARD_DIR/pid")" 2>/dev/null ;;
        *) return 1 ;;
    esac
}

# 取消待执行的回滚
net_guard_cancel() {
    local mode=""
    [ -f "$NET_GUARD_DIR/mode" ] && mode=$(cat "$NET_GUARD_DIR/mode" 2>/dev/null)
    case "$mode" in
        systemd) systemctl stop "$NET_GUARD_UNIT.timer" >/dev/null 2>&1 || true ;;
        pid) [ -f "$NET_GUARD_DIR/pid" ] && kill "$(cat "$NET_GUARD_DIR/pid")" 2>/dev/null || true ;;
    esac
    rm -f "$NET_GUARD_DIR/pid" "$NET_GUARD_DIR/mode"
    log_chg "cancel rollback" "$NET_GUARD_DIR" "mode=${mode:-none}"
}

# 登记回滚并打一行标记给 GUI: 看到 ---NET-GUARD--- 就知道有一次待确认的网络变更，
# target = 变更之后用来连这台机器的地址（$1），iface = 被改的网卡（$2，仅显示）。
# stdin=还原脚本正文。兜底开着却登记不上时直接 die: 要了安全网就不能裸奔
net_guard_arm() { # $1=target 地址 $2=网卡
    local target=$1 iface=$2
    printf '%s\n' "$(cat)" | net_guard_schedule "$NET_GUARD_SECS" \
        || die "cannot arm the automatic rollback ($NET_GUARD_DIR not writable?) - nothing was changed"
    echo "---NET-GUARD--- target=$target iface=$iface seconds=$NET_GUARD_SECS"
}

# 变更已全部落地: 此后才接受确认
net_guard_applied() { echo applied > "$NET_GUARD_DIR/state" 2>/dev/null || true; log_chg "change applied" "$NET_GUARD_DIR/state"; }

# 把"变更本体"放进不受会话影响的子进程里执行（$1=函数名，其余参数原样传给它）。
# 桥接把 IP 从网卡挪到网桥的那一刻 SSH 会话就废了，sshd 随后挂断终端，挂断信号会打断
# 还在跑的变更命令和脚本本身: 变更做到一半被打断，或者做完了却来不及记下"已落地"——
# 后者会让兜底把一次成功的变更回滚掉（netplan try 的病根就在这）。所以变更本体由一个
# 独立于会话的子进程跑: 成功它自己记下"已落地"，无论如何都留下退出码。
# 父进程等它结束，原样返回它的退出码。
net_guard_apply() {
    local fn=$1; shift
    local f="$NET_GUARD_DIR/apply.sh" rc="$NET_GUARD_DIR/apply.rc" log="$NET_GUARD_DIR/apply.log" waited=0
    rm -f "$rc"
    net_guard_rotate_log apply.log
    {
        echo '#!/usr/bin/env bash'
        echo 'set -Eeuo pipefail'
        echo "trap 'x=\$?; [ \"\$x\" -eq 0 ] && echo applied > \"$NET_GUARD_DIR/state\"; echo \"\$x\" > \"$rc\"' EXIT"
        # 名单按词拆开
        # shellcheck disable=SC2086
        declare -f $NET_GUARD_EXPORT_FNS "$fn" 2>/dev/null
        declare -p $NET_GUARD_EXPORT_VARS 2>/dev/null
        printf '%q ' "$fn" "$@"
        echo
    } > "$f" || die "cannot write $f - nothing was changed"
    systemctl stop "$NET_GUARD_UNIT-apply.service" >/dev/null 2>&1 || true
    systemctl reset-failed "$NET_GUARD_UNIT-apply.service" >/dev/null 2>&1 || true
    # 优先 systemd 临时服务（完全独立于会话）；没有 systemd 时用脱离会话的后台进程
    if ! systemd-run --unit="$NET_GUARD_UNIT-apply" bash "$f" >"$log" 2>&1; then
        setsid bash "$f" </dev/null >>"$log" 2>&1 &
    fi
    while [ ! -s "$rc" ]; do
        sleep 1
        waited=$((waited + 1))
        [ "$waited" -lt 900 ] || die "the network change did not finish within 15 minutes (log: $log)"
    done
    cat "$log" 2>/dev/null || true
    return "$(cat "$rc")"
}

# 确认保留新配置: 取消回滚。给 GUI/另一条 SSH 会话用（`kvm-setup.sh net-confirm`）。
# 第一行 guard=... 给机器读: confirmed / not-ready / rolled-back / none
net_confirm_cmd() {
    need_root
    local state=""
    [ -f "$NET_GUARD_DIR/state" ] && state=$(cat "$NET_GUARD_DIR/state" 2>/dev/null)
    if [ -f "$NET_GUARD_DIR/done" ]; then
        echo "guard=rolled-back"
        echo "[ERROR] too late: the change was already rolled back (log: $NET_GUARD_DIR/last.log)" >&2
        return 1
    fi
    if ! net_guard_pending; then
        echo "guard=none"
        echo "[ok] no rollback is pending on this host"
        return 0
    fi
    if [ "$state" != applied ]; then
        echo "guard=not-ready"
        echo "[info] the change is still being applied (state: ${state:-unknown}) - try again shortly"
        return 3
    fi
    net_guard_cancel
    touch "$NET_GUARD_DIR/confirmed"
    echo "guard=confirmed"
    echo "[ok] network change confirmed - rollback cancelled"
}

# 立即回滚，不等定时器: 变更明确失败了、而会话还在的时候用
net_rollback_cmd() {
    need_root
    if [ -f "$NET_GUARD_DIR/done" ]; then
        echo "guard=rolled-back"
        return 0
    fi
    if [ ! -f "$NET_GUARD_DIR/restore.sh" ]; then
        echo "guard=none"
        echo "[warn] no rollback is armed on this host"
        return 0
    fi
    net_guard_cancel
    echo "[info] rolling back the unconfirmed network change now"
    bash "$NET_GUARD_DIR/restore.sh" || true
    echo "guard=rolled-back"
    cat "$NET_GUARD_DIR/last.log" 2>/dev/null || true
}

# Ctrl+C = 立即回滚（兜底等待期间的 INT 处理）
_net_guard_int() {
    trap - INT
    echo "" >&2
    echo "Rolling back now..." >&2
    net_rollback_cmd >&2 || true
    exit 130
}

# 变更落地后原地等待确认。交互终端: 回车确认，Ctrl+C 立即回滚；也可以来自
# 另一条连接的 net-confirm。返回 0=已确认，1=已回滚或到点没人确认
net_guard_wait() { # $1=最多等几秒
    local secs=$1 waited=0 key
    trap '_net_guard_int' INT
    if [[ -t 0 ]]; then
        echo ">>> Press ENTER to keep the new config (Ctrl+C rolls back now)."
    fi
    while [ "$waited" -lt "$secs" ]; do
        [ -f "$NET_GUARD_DIR/confirmed" ] && { trap - INT; echo "[ok] confirmed"; return 0; }
        if [ -f "$NET_GUARD_DIR/done" ] || ! net_guard_pending; then
            trap - INT
            return 1
        fi
        if [[ -t 0 ]]; then
            if IFS= read -r -t 1 -n 1 key 2>/dev/null; then
                # 只认回车；其他按键忽略（key 非空即忽略）
                if [ -z "$key" ]; then
                    net_guard_cancel
                    touch "$NET_GUARD_DIR/confirmed"
                    trap - INT
                    echo "[ok] confirmed"
                    return 0
                fi
            fi
        else
            sleep 1
        fi
        waited=$((waited + 1))
        if [ $((waited % 15)) -eq 0 ] && [ "$waited" -lt "$secs" ]; then
            echo "[info] waiting for confirmation: $((secs - waited))s left before automatic rollback"
        fi
    done
    trap - INT
    return 1
}

# 没显式指定 --rollback/--no-rollback 时: 交互终端开着（有人在，确认得了），非交互关着
net_guard_resolve_default() {
    if [ "$NET_GUARD" -lt 0 ]; then
        if [[ -t 0 ]]; then NET_GUARD=1; else NET_GUARD=0; fi
    fi
    if [ "$NET_GUARD" -eq 1 ] && [ "$NET_GUARD_SECS" -lt 10 ]; then
        die "--rollback: give at least 10 seconds (got $NET_GUARD_SECS)"
    fi
}

# 变更全部落地后的收尾: 此后才接受确认，然后原地等确认；回滚了就以失败退出。
# $1=这次变更的名字（错误信息用）
net_guard_finish() {
    net_guard_applied
    if net_guard_wait "$NET_GUARD_SECS"; then
        echo "[ok] network change confirmed - rollback cancelled"
        return 0
    fi
    echo "[STATUS] failed"
    die "not confirmed within ${NET_GUARD_SECS}s: '$1' was rolled back to the previous config (log: $NET_GUARD_DIR/last.log)"
}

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

# 直接执行才跑 main；被 source（scripts/__tests__/ 的脚本测试）时只加载函数。
# 注意脚本顶部的 set -Eeuo pipefail 与 ERR trap 在 source 时同样生效，测试侧自行接手。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
