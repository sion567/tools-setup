#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# setup-ip.sh —— 跨发行版静态 IP 配置工具
#
# 自动探测网络管理后端，按系统选择配置方式:
#   Ubuntu 18.04+          -> netplan
#   RHEL/Rocky/Alma/Fedora -> NetworkManager (nmcli)
#   openSUSE / Arch        -> NetworkManager (nmcli)
#   Debian 传统系统        -> ifupdown (/etc/network/interfaces)
#   兜底                   -> systemd-networkd
#
# 用法:
#   sudo bash setup-ip.sh [-i 网卡] <IP[/前缀]> <网关> [DNS(逗号或空格分隔)]
#   -i ens33  指定网卡（默认自动探测默认路由所在网卡）
#   -y        跳过交互确认（自动化场景用，注意风险）
#   -n        试运行：只打印将写入的配置，不实际修改
#
# 示例:
#   sudo bash setup-ip.sh 192.168.1.100/24 192.168.1.1 223.5.5.5,114.114.114.114
#   sudo bash setup-ip.sh -i ens33 192.168.1.100 192.168.1.1
#
# 注意:
#   * 第三个参数(DNS)不传时默认 223.5.5.5 + 114.114.114.114
#   * 静态 IP 要等网卡链路 up（插好网线）后才会出现在 ip addr 里；
#     没接线的网卡保持 DOWN（NO-CARRIER）状态，属正常现象
#   * 改网络带"确认或回滚"兜底，四种后端一视同仁（见下方 NET_GUARD 一段）:
#     变更前登记一个 N 秒后自动还原的定时器，确认了才取消。交互终端默认开启
#     （回车确认 / Ctrl+C 立即回滚），自动化场景要显式 --rollback [秒] 才开。
#     改的正是当前 SSH 会话所走网卡、IP 又变了的时候会话必断——这时靠 GUI 另开
#     一条连接执行 `setup-ip.sh net-confirm` 来确认；没人确认就自动回滚，
#     不用再去捞物理控制台
# ============================================================
set -Eeuo pipefail

VERSION="1.2"
# v1.2 改网络带"确认或回滚"兜底(net-confirm/net-rollback)，四种后端通用，
#     取代只对 netplan 有效、且一断线就自己回滚的 netplan try
# v1.1 跨发行版(netplan/nmcli/ifupdown/networkd)

# 调试模式: sudo DEBUG=1 bash setup-ip.sh ... 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

# ---------- 全局变量 ----------
IFACE_ARG=""
IFACE=""
PREFIX=24
ASSUME_YES=0
DRY_RUN=0
STATIC_IP=""
GATEWAY=""
DNS_INPUT=""
DNS_ARR=()
DNS_SPACE=""
DNS_YAML=""
BACKEND=""
CUR_IFACE=""
CUR_IP=""
TIMESTAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="/var/backups/ip-config/$TIMESTAMP"
# 改网络的"确认或回滚"兜底: 1=开 0=关 -1=未指定（交互终端默认开，见 main）
NET_GUARD=-1
NET_GUARD_SECS=180

# ---------- 基础函数 ----------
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
    echo "[ERROR] setup-ip.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    if [ -d "$BACKUP_DIR" ]; then
        echo "Original network config backed up at: $BACKUP_DIR" >&2
        echo "To restore, e.g.: cp -a $BACKUP_DIR/netplan/. /etc/netplan/ then reboot" >&2
    fi
    echo "If SSH is lost, log in via physical/out-of-band console and check $BACKUP_DIR" >&2
    echo "Debug: sudo DEBUG=1 bash $0 ...  (full trace)" >&2
    # 兜底已登记而变更做到一半失败了: 立即回滚，不等定时器——半套网络配置比旧配置更糟
    if type net_guard_pending >/dev/null 2>&1 && net_guard_pending \
            && [ ! -f "$NET_GUARD_DIR/confirmed" ]; then
        echo "Rolling back the half-applied network change now..." >&2
        net_rollback_cmd >&2 || true
    fi
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

# 帮助信息：必须保持英文输出（部分服务器终端显示中文会乱码）
usage() {
    echo "setup-ip.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-ip.sh [-i iface] <IP[/prefix]> <gateway> [DNS]

Options:
  -i <iface>       Network interface (default: auto-detect via default route)
  -y               Skip interactive confirmation
  -n               Dry-run (print config only, change nothing)
  --rollback [SECS] Arm an automatic rollback: unless confirmed within SECS
                   (default 180) the previous config is restored. Interactive
                   terminals get this by default.
  --no-rollback     Apply directly, no safety net
  -h               Help

Confirm or roll back (from any other session, e.g. after the IP changed):
  sudo bash setup-ip.sh net-confirm     keep the new config (cancels the rollback)
  sudo bash setup-ip.sh net-rollback    restore the previous config right now

Examples:
  sudo bash setup-ip.sh 192.168.1.100/24 192.168.1.1 223.5.5.5,114.114.114.114
  sudo bash setup-ip.sh -i ens33 192.168.1.100 192.168.1.1

Notes:
  DNS defaults to 223.5.5.5 + 114.114.114.114 when omitted.
EOF
}

# 试运行时只打印命令；实际运行时执行
run() {
    if (( DRY_RUN )); then
        echo "[dry-run] $*"
    else
        "$@"
    fi
}

# 试运行时只打印内容；实际运行时写入文件（内容从 stdin 读入）
write_file() {
    local path=$1
    if (( DRY_RUN )); then
        echo "-------- [dry-run] would write $path --------"
        cat
        echo "----------------------------------------------"
    else
        mkdir -p "$(dirname "$path")"
        cat > "$path"
    fi
}

move_to_backup() {
    local f=$1
    if (( DRY_RUN )); then
        echo "[dry-run] would move $f -> $BACKUP_DIR/"
        return 0
    fi
    [ -e "$f" ] || return 0
    mv "$f" "$BACKUP_DIR/"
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
# （与 kvm-setup.sh 的 run_chg 保持同一形态；${DRY_RUN:-0} 两边逐字一致）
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
# 任何可能把当前 SSH 会话切断的网络变更（改 IP、桥接、撤销桥接）都走这一套:
#   1) 变更前 net_guard_arm: 把一份自包含的还原脚本写到 /run（tmpfs，重启即清），
#      登记 N 秒后执行它的 systemd 临时定时器——不依赖会话，SSH 断了照样跑
#   2) 变更全部落地后 net_guard_applied: 这之后才接受确认（做到一半时的"确认"
#      等于把半成品配置留下），然后 net_guard_wait 原地等
#   3) 确认来自哪里都行: 交互终端按回车，或另一条 SSH 连接执行
#      `setup-ip.sh net-confirm`（GUI 改完 IP 会话断了就走这条）
#   4) 到点没人确认 -> 还原脚本把变更前的配置原样写回并重载 -> 自动回滚
# 与网络后端无关: 回滚怎么写由调用方给（stdin 传还原脚本正文），这里只管计时与确认。
# 同一块代码在 setup-ip.sh 与 kvm-setup.sh 里各有一份（脚本按单文件分发，不引共享库），
# 改动请两边同步。
NET_GUARD_UNIT="linux-setup-net-rollback"
NET_GUARD_DIR="/run/linux-setup-net-rollback"
# 变更本体在子进程里跑（见 net_guard_apply）: 这些函数与变量要原样带过去
NET_GUARD_EXPORT_FNS="run write_file move_to_backup run_chg chg_note"
NET_GUARD_EXPORT_VARS="IFACE STATIC_IP PREFIX GATEWAY DNS_ARR DNS_SPACE DNS_YAML BACKUP_DIR DRY_RUN"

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

# 可选参数仅用于失败提示里回显命令；主流程不传参
# shellcheck disable=SC2120
need_root() { [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"; }

# 变更已全部落地: 此后才接受确认
net_guard_applied() { echo applied > "$NET_GUARD_DIR/state" 2>/dev/null || true; log_chg "change applied" "$NET_GUARD_DIR/state"; }

# 兜底是否开着。只认 1: 未指定时 NET_GUARD 是 -1，(( NET_GUARD )) 会把它当成真
net_guard_on() { [ "$NET_GUARD" -eq 1 ]; }

# 把"变更本体"放进不受会话影响的子进程里执行（$1=函数名，其余参数原样传给它）。
# IP 一换 TCP 连接就废了，sshd 随后挂断终端，挂断信号会打断还在跑的变更命令和脚本本身:
# 变更做到一半被打断，或者做完了却来不及记下"已落地"——后者会让兜底把一次成功的变更
# 回滚掉（netplan try 的病根就在这）。所以变更本体由一个独立于会话的子进程跑:
# 成功它自己记下"已落地"，无论如何都留下退出码。父进程等它结束，原样返回它的退出码。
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

# 确认保留新配置: 取消回滚。给 GUI/另一条 SSH 会话用（`<脚本> net-confirm`）。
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

# 抄下一条 NetworkManager 连接在变更前的相关属性，回滚时原样写回（$1=uuid）。
# 按属性而不是按配置文件还原: NM 的配置可能存成 keyfile 也可能存成 ifcfg，
# 走 nmcli 两种都认。读得到 method 才算抄到了
nm_capture_props() {
    local u=$1
    NM_METHOD=$(nmcli -g ipv4.method          con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_ADDR=$(nmcli -g ipv4.addresses         con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_GW=$(nmcli -g ipv4.gateway             con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_DNS=$(nmcli -g ipv4.dns                con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_AUTO=$(nmcli -g connection.autoconnect con show uuid "$u" 2>/dev/null | head -n1 || true)
    NM_NODEF=$(nmcli -g ipv4.never-default    con show uuid "$u" 2>/dev/null | head -n1 || true)
    [ -n "$NM_METHOD" ]
}

# 把抄下的属性写回去并重新激活（给还原脚本用的片段，$1=uuid）
nm_restore_props() {
    cat <<EOF
nmcli connection modify uuid "$1" \\
    ipv4.method "$NM_METHOD" ipv4.addresses "$NM_ADDR" ipv4.gateway "$NM_GW" \\
    ipv4.dns "$NM_DNS" ipv4.never-default "${NM_NODEF:-no}" connection.autoconnect "${NM_AUTO:-yes}" \\
    || echo "WARN: could not restore the properties of connection $1"
nmcli connection up uuid "$1" ifname "$IFACE" || echo "WARN: could not re-activate connection $1"
EOF
}

# ---------- 参数与校验 ----------
parse_args() {
    local opt
    # 长选项 getopts 不认，先摘出来
    local args=()
    while [ $# -gt 0 ]; do
        case $1 in
            --rollback)
                NET_GUARD=1
                # 可带秒数: --rollback 300。后面跟的必须是纯数字才当秒数，免得误吞 IP
                if [[ "${2:-}" =~ ^[0-9]+$ ]]; then NET_GUARD_SECS=$2; shift; fi ;;
            --no-rollback) NET_GUARD=0 ;;
            *) args+=("$1") ;;
        esac
        shift
    done
    if [ ${#args[@]} -gt 0 ]; then set -- "${args[@]}"; else set --; fi
    while getopts ":i:ynhV" opt; do
        case $opt in
            i) IFACE_ARG=$OPTARG ;;
            y) ASSUME_YES=1 ;;
            n) DRY_RUN=1 ;;
            h) usage; exit 0 ;;
            V) echo "setup-ip.sh v$VERSION"; exit 0 ;;
            \?) echo "Unknown option: -$OPTARG" >&2; usage; exit 1 ;;
            :)  echo "Option -$OPTARG requires an argument" >&2; exit 1 ;;
        esac
    done
    shift $((OPTIND - 1))
    if (( $# < 2 )); then
        usage
        exit 1
    fi
    STATIC_IP=$1
    GATEWAY=$2
    DNS_INPUT=${3:-}
}

# 校验 IPv4 格式（10# 前缀防止 010 被当八进制）
is_ipv4() {
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o
    for o in "${BASH_REMATCH[@]:1}"; do
        (( 10#$o <= 255 )) || return 1
    done
}

ip2int() {
    local IFS=.
    set -- $1
    echo $(( (10#$1 << 24) | (10#$2 << 16) | (10#$3 << 8) | 10#$4 ))
}

mask_int() {
    echo $(( (0xFFFFFFFF << (32 - $1)) & 0xFFFFFFFF ))
}

validate_inputs() {
    # 支持 IP/前缀写法，如 192.168.1.100/24
    if [[ "$STATIC_IP" == */* ]]; then
        PREFIX=${STATIC_IP##*/}
        STATIC_IP=${STATIC_IP%%/*}
    fi
    is_ipv4 "$STATIC_IP" || die "Invalid IP: $STATIC_IP"
    is_ipv4 "$GATEWAY"   || die "Invalid gateway: $GATEWAY"
    if ! [[ "$PREFIX" =~ ^[0-9]{1,2}$ ]] || (( PREFIX < 1 || PREFIX > 32 )); then
        die "Invalid prefix: /$PREFIX (must be 1-32, e.g. /24)"
    fi

    # DNS：逗号或空格分隔；不传则用默认
    DNS_INPUT=${DNS_INPUT//,/ }
    if [ -n "$DNS_INPUT" ]; then
        read -r -a DNS_ARR <<< "$DNS_INPUT"
    else
        DNS_ARR=(223.5.5.5 114.114.114.114)
    fi
    local d
    for d in "${DNS_ARR[@]}"; do
        is_ipv4 "$d" || die "Invalid DNS: $d"
    done
    DNS_SPACE=${DNS_ARR[*]}
    DNS_YAML=$(printf '%s, ' "${DNS_ARR[@]}")
    DNS_YAML="[ ${DNS_YAML%, } ]"

    # 网关必须与 IP 同网段，否则静态路由不通（最常见的配置错误）
    local ip_int gw_int mask
    ip_int=$(ip2int "$STATIC_IP")
    gw_int=$(ip2int "$GATEWAY")
    mask=$(mask_int "$PREFIX")
    if (( (ip_int & mask) != (gw_int & mask) )); then
        die "Gateway $GATEWAY is not in the same subnet as $STATIC_IP/$PREFIX"
    fi

    if (( NET_GUARD == 1 )) && (( NET_GUARD_SECS < 10 )); then
        die "--rollback: give at least 10 seconds (got $NET_GUARD_SECS)"
    fi
}

# ---------- 探测 ----------
detect_iface() {
    if [ -n "$IFACE_ARG" ]; then
        IFACE=$IFACE_ARG
        ip link show "$IFACE" >/dev/null 2>&1 || die "Interface $IFACE does not exist (see: ip link)"
        return 0
    fi
    IFACE=$(ip -4 route show default 2>/dev/null \
        | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}')
    if [ -z "$IFACE" ]; then
        # 没有默认路由时取第一个物理网卡（排除 lo 和 veth*@ 虚拟对）
        IFACE=$(ip -o link show 2>/dev/null \
            | awk -F': ' '{print $2}' | grep -Ev '(^lo$|@)' | head -n1 || true)
    fi
    [ -n "$IFACE" ] || die "Cannot auto-detect interface, use -i to specify one"
    ip link show "$IFACE" >/dev/null 2>&1 || die "Detected interface $IFACE is invalid, use -i"
}

detect_backend() {
    if command -v netplan >/dev/null 2>&1; then
        BACKEND=netplan
    elif command -v nmcli >/dev/null 2>&1 \
        && command -v systemctl >/dev/null 2>&1 \
        && systemctl is-active --quiet NetworkManager 2>/dev/null; then
        BACKEND=nmcli
    elif command -v ifup >/dev/null 2>&1 && ls /etc/network/interfaces* >/dev/null 2>&1; then
        BACKEND=ifupdown
    elif command -v networkctl >/dev/null 2>&1; then
        BACKEND=networkd
    else
        die "No known network manager found (netplan / NetworkManager / ifupdown / systemd-networkd)"
    fi
}

# 探测当前 SSH 会话走的网卡和源 IP，用于失联风险告警
detect_current_session() {
    local line
    if line=$(ip -4 route get 1.1.1.1 2>/dev/null); then
        CUR_IFACE=$(awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1); exit}' <<< "$line")
        CUR_IP=$(grep -oE 'src [0-9.]+' <<< "$line" | awk '{print $2}' || true)
    fi
}

# ---------- 备份 ----------
backup_configs() {
    if (( DRY_RUN )); then
        echo "[dry-run] would back up current network config -> $BACKUP_DIR"
        return 0
    fi
    mkdir -p "$BACKUP_DIR"
    local p
    for p in /etc/netplan /etc/NetworkManager/system-connections \
             /etc/network/interfaces /etc/network/interfaces.d \
             /etc/systemd/network /etc/cloud/cloud.cfg.d; do
        if [ -e "$p" ]; then
            cp -a "$p" "$BACKUP_DIR/" 2>/dev/null || true
        fi
    done
    echo "Backed up existing network config -> $BACKUP_DIR"
    chg_note backup "$BACKUP_DIR"
}

# ---------- 交互确认 ----------
confirm_or_die() {
    echo "============================================"
    echo " Interface : $IFACE"
    echo " Static IP : $STATIC_IP/$PREFIX"
    echo " Gateway   : $GATEWAY"
    echo " DNS       : $DNS_SPACE"
    echo " Backend   : $BACKEND"
    if (( DRY_RUN )); then
        echo " Mode      : dry-run (no changes will be made)"
    fi
    echo "============================================"

    # 改的正是当前 SSH 会话走的网卡时，提前把风险说清楚
    if [ -n "$CUR_IFACE" ] && [ "$CUR_IFACE" = "$IFACE" ] \
        && [ -n "$CUR_IP" ] && [ "$CUR_IP" != "$STATIC_IP" ]; then
        echo "WARNING: you are connected via $IFACE ($CUR_IP). Switching to $STATIC_IP will drop this session."
        if net_guard_on; then
            echo "         An automatic rollback is armed: confirm the new config within ${NET_GUARD_SECS}s"
            echo "         (ENTER here, or 'setup-ip.sh net-confirm' from a new session to $STATIC_IP),"
            echo "         otherwise the old config is restored."
        else
            echo "         No rollback is armed (--no-rollback): make sure you have physical/out-of-band console access."
        fi
    elif (( ASSUME_YES )) && net_guard_on; then
        echo "NOTE: an automatic rollback is armed - confirm within ${NET_GUARD_SECS}s or the old config is restored."
    fi

    if (( ASSUME_YES )); then
        return 0
    fi
    if ! [[ -t 0 ]]; then
        die "No interactive terminal detected; use -y to skip confirmation for automation"
    fi
    local reply
    read -r -p "Proceed? [y/N]: " reply
    case $reply in
        y|Y) return 0 ;;
        *)   die "Cancelled, nothing was changed" ;;
    esac
}

# ---------- 各后端实现 ----------
backend_netplan() {
    # 1. 禁用 cloud-init 对网络的接管，防止重启后配置被服务器镜像覆盖
    printf 'network: {config: disabled}\n' \
        | write_file /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
    chg_note write /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg

    # 2. 移走全部旧配置。netplan 按文件名字典序合并、靠后的文件优先，
    #    残留文件会覆盖我们的配置（只删 50-cloud-init 是不够的）
    local f
    for f in /etc/netplan/*.yaml; do
        if [ -e "$f" ]; then
            move_to_backup "$f"
            chg_note move "$f" "backup: $BACKUP_DIR/"
        fi
    done

    # 3. 写新配置。不写 renderer，让 netplan 按系统实际后端（networkd/NM）自动处理
    write_file /etc/netplan/99-static-ip.yaml <<EOF
network:
  version: 2
  ethernets:
    $IFACE:
      dhcp4: false
      dhcp6: false
      critical: true
      addresses:
        - $STATIC_IP/$PREFIX
      routes:
        - to: default
          via: $GATEWAY
      nameservers:
        addresses: $DNS_YAML
EOF
    chg_note write /etc/netplan/99-static-ip.yaml
    if (( ! DRY_RUN )); then
        chmod 600 /etc/netplan/99-static-ip.yaml
        run_chg "netplan generate" netplan generate   # 只做语法/合法性校验，不实际应用
        # 不再用 netplan try: 它只在本会话活着时才等得到确认，而改 IP 的场景会话必断，
        # 于是它收到挂断信号就自己回滚，新 IP 永远留不住。回滚统一由 NET_GUARD 兜底
        # （main 在调用本函数之前登记，会话断了照样生效）
        run_chg "netplan apply" netplan apply
    fi
}

backend_nmcli() {
    local con
    con=$(nmcli -t -f GENERAL.CONNECTION device show "$IFACE" 2>/dev/null \
        | cut -d: -f2- | head -n1 || true)
    if [ -z "$con" ]; then
        run_chg "nmcli connection add $IFACE" nmcli connection add type ethernet con-name "$IFACE" ifname "$IFACE" \
            ipv4.method manual ipv4.addresses "$STATIC_IP/$PREFIX" \
            ipv4.gateway "$GATEWAY" ipv4.dns "$DNS_SPACE" \
            connection.autoconnect yes
        con=$IFACE
    else
        run_chg "nmcli connection modify $con" nmcli connection modify "$con" \
            ipv4.method manual ipv4.addresses "$STATIC_IP/$PREFIX" \
            ipv4.gateway "$GATEWAY" ipv4.dns "$DNS_SPACE" \
            ipv4.never-default no connection.autoconnect yes
    fi
    run_chg "nmcli connection up $con" nmcli connection up "$con" ifname "$IFACE"
}

backend_ifupdown() {
    local f=/etc/network/interfaces
    local tmp
    tmp=$(mktemp)
    if [ -f "$f" ]; then
        # 删掉该网卡的旧配置段（auto/allow-hotplug 行 + iface 缩进块）
        awk -v IF="$IFACE" '
            $1=="auto" || $1=="allow-hotplug" { if ($2==IF) next }
            $1=="iface" && $2==IF { skip=1; next }
            skip==1 && /^[ \t]/ { next }
            { skip=0; print }
        ' "$f" > "$tmp"
    fi
    {
        cat "$tmp"
        echo ""
        echo "auto $IFACE"
        echo "iface $IFACE inet static"
        echo "    address $STATIC_IP/$PREFIX"
        echo "    gateway $GATEWAY"
        echo "    dns-nameservers $DNS_SPACE"
    } | write_file "$f"
    chg_note write "$f"
    rm -f "$tmp"
    # 注: dns-nameservers 需要 resolvconf 包才生效；没装的话请手动改 /etc/resolv.conf
    run_chg "ifdown $IFACE" ifdown "$IFACE" || true
    run_chg "ifup $IFACE" ifup "$IFACE"
}

backend_networkd() {
    local d=/etc/systemd/network f
    run_chg "mkdir -p $d" mkdir -p "$d"
    if (( ! DRY_RUN )); then
        # 移走已匹配该网卡的其他 .network，避免 Match 冲突
        for f in "$d"/*.network; do
            if [ -e "$f" ] && grep -q "Name=$IFACE" "$f" 2>/dev/null; then
                move_to_backup "$f"
                chg_note move "$f" "backup: $BACKUP_DIR/"
            fi
        done
    fi
    write_file "$d/10-static-ip.network" <<EOF
[Match]
Name=$IFACE

[Network]
Address=$STATIC_IP/$PREFIX
Gateway=$GATEWAY
$(printf 'DNS=%s\n' "${DNS_ARR[@]}")
EOF
    chg_note write "$d/10-static-ip.network"
    if (( DRY_RUN )); then
        echo "[dry-run] systemctl enable --now systemd-networkd && systemctl restart systemd-networkd"
    else
        chmod 644 "$d/10-static-ip.network"
        run_chg "systemctl enable systemd-networkd" systemctl enable --now systemd-networkd || true
        run_chg "systemctl restart systemd-networkd" systemctl restart systemd-networkd
    fi
}

# ---------- 兜底的还原脚本: 按后端生成，自包含 ----------
# 输出一段 bash: 把变更前的网络配置原样写回并重载。在动任何东西之前调用
# （main 里紧跟 backup_configs），所以里面引用的都是变更前的状态
net_guard_body() {
    case "$BACKEND" in
        netplan)
            cat <<EOF
rm -f /etc/netplan/*.yaml
[ -d "$BACKUP_DIR/netplan" ] && cp -a "$BACKUP_DIR/netplan/." /etc/netplan/ \\
    || echo "WARN: no netplan backup in $BACKUP_DIR"
rm -f /etc/cloud/cloud.cfg.d/99-disable-network-config.cfg
[ -d "$BACKUP_DIR/cloud.cfg.d" ] && cp -a "$BACKUP_DIR/cloud.cfg.d/." /etc/cloud/cloud.cfg.d/ 2>/dev/null
netplan apply || echo "WARN: netplan apply failed during rollback"
EOF
            ;;
        nmcli)
            local con uuid
            con=$(nmcli -t -f GENERAL.CONNECTION device show "$IFACE" 2>/dev/null \
                | cut -d: -f2- | head -n1 || true)
            if [ -z "$con" ]; then
                # 变更前这块网卡上没有连接，脚本会新建一个以网卡名命名的: 回滚就是删掉它
                echo "nmcli connection delete \"$IFACE\" || echo \"WARN: could not delete the added connection $IFACE\""
                return 0
            fi
            uuid=$(nmcli -g GENERAL.CON-UUID device show "$IFACE" 2>/dev/null | head -n1 || true)
            [ -n "$uuid" ] || die "could not read the UUID of connection '$con' via nmcli - refusing to change it"
            nm_capture_props "$uuid" \
                || die "could not read the properties of connection '$con' via nmcli - refusing to change it"
            nm_restore_props "$uuid"
            ;;
        ifupdown)
            cat <<EOF
[ -f "$BACKUP_DIR/interfaces" ] && cp -a "$BACKUP_DIR/interfaces" /etc/network/interfaces \\
    || echo "WARN: no interfaces backup in $BACKUP_DIR"
if [ -d "$BACKUP_DIR/interfaces.d" ]; then cp -a "$BACKUP_DIR/interfaces.d/." /etc/network/interfaces.d/ 2>/dev/null; fi
systemctl restart "ifup@$IFACE.service" 2>/dev/null \\
    || { ifdown "$IFACE" 2>/dev/null; ifup "$IFACE" || echo "WARN: ifup $IFACE failed during rollback"; }
EOF
            ;;
        networkd)
            cat <<EOF
rm -f /etc/systemd/network/10-static-ip.network
[ -d "$BACKUP_DIR/network" ] && cp -a "$BACKUP_DIR/network/." /etc/systemd/network/ 2>/dev/null \\
    || echo "WARN: no networkd backup in $BACKUP_DIR"
systemctl restart systemd-networkd || echo "WARN: systemd-networkd restart failed during rollback"
EOF
            ;;
        *) die "no rollback procedure for backend '$BACKEND'" ;;
    esac
}

# ---------- 结果输出 ----------
show_result() {
    echo ""
    if (( DRY_RUN )); then
        echo "Dry-run finished. No changes were made."
        return 0
    fi
    echo "Done. Current status of $IFACE:"
    ip -br address show "$IFACE" || true
    local state
    state=$(ip -br link show "$IFACE" 2>/dev/null | awk '{print $2}')
    if [ "$state" = "DOWN" ]; then
        echo ""
        echo "NOTE: link of $IFACE is DOWN (cable unplugged or port disabled)."
        echo "      The static IP is already saved in config and will take"
        echo "      effect automatically once the link is up."
    fi
    echo ""
    echo "Verify DNS with: resolvectl status  or  cat /etc/resolv.conf"
}

# ---------- 主流程 ----------
main() {
    log_init setup-ip
    log_diag_register network
    if [ "${1:-}" = net-confirm ] || [ "${1:-}" = net-rollback ]; then
        local sub=$1 rc=0
        shift
        if [ "$sub" = net-confirm ]; then
            net_confirm_cmd "$@" || rc=$?
        else
            net_rollback_cmd "$@" || rc=$?
        fi
        return "$rc"
    fi
    parse_args "$@"
    validate_inputs
    # 试运行什么都不改，自然也不需要兜底（--rollback 显式给了也关掉，否则会干等确认）
    if (( DRY_RUN )); then NET_GUARD=0; fi
    # 兜底默认值: 交互终端开着（有人在，确认得了），自动化与试运行关着
    if (( NET_GUARD < 0 )); then
        if [[ -t 0 ]] && (( ! DRY_RUN )); then NET_GUARD=1; else NET_GUARD=0; fi
    fi
    if (( EUID != 0 )); then
        die "Must run as root: sudo bash $0 ..."
    fi
    detect_iface
    detect_backend
    detect_current_session
    confirm_or_die
    backup_configs
    local confirmed=1 body
    if net_guard_on; then
        # 先备份、再登记回滚、最后才动网络——这个顺序不能乱。
        # 变更本体在独立于会话的子进程里跑: 会话断了它照常做完并记下"已落地"
        body=$(net_guard_body)
        printf '%s\n' "$body" | net_guard_arm "$STATIC_IP" "$IFACE"
        net_guard_apply "backend_$BACKEND"
        net_guard_wait "$NET_GUARD_SECS" || confirmed=0
    else
        case $BACKEND in
            netplan)  backend_netplan ;;
            nmcli)    backend_nmcli ;;
            ifupdown) backend_ifupdown ;;
            networkd) backend_networkd ;;
        esac
    fi
    show_result
    if [ "$confirmed" -eq 0 ]; then
        echo "[STATUS] failed"
        die "not confirmed within ${NET_GUARD_SECS}s: the previous network config was restored (log: $NET_GUARD_DIR/last.log)"
    fi
    echo "[STATUS] ok"
}

# 直接执行才跑 main；被 source（scripts/__tests__/ 的脚本测试）时只加载函数。
# 注意脚本顶部的 set -Eeuo pipefail 与 ERR trap 在 source 时同样生效，测试侧自行接手。
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
