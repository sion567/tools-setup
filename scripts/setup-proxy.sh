#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# setup-proxy.sh —— 客户端接入 3proxy 的配置工具 + 使用说明
#
# 代理服务器: 192.168.40.198（3proxy，用户 "puser"）
#   HTTP   代理: http://puser:<密码>@192.168.40.198:8888
#   SOCKS5 代理: socks5h://puser:<密码>@192.168.40.198:1080
#   ACL        : 用户 "puser"，来源限 192.168.40.0/24
#
# 关键环境事实: 本内网没有直接的出网能力，每类工具必须各自配置代理，
# 没有一个全局开关:
#
#   工具                  | 代理配置在哪
#   ----------------------+-------------------------------------------
#   apt / apt-get         | /etc/apt/apt.conf.d/95proxy（deb 系）
#   dnf / yum             | /etc/dnf/dnf.conf 的 proxy=（rhel 系）
#   curl / wget / git     | 环境变量 http_proxy / https_proxy，写入
#   等环境变量类工具       | /etc/environment（PAM 级），sudo 也生效——
#                         | 普通 export 在 sudo 下会被丢弃
#   docker 守护进程        | /etc/systemd/system/docker.service.d/proxy.conf
#                         | （由本脚本 docker 动作引用 /etc/environment 并重启 docker，
#                         |   覆盖 docker pull/push；不含 docker CLI；按需显式执行）
#   containerd（CRI 拉镜像）| /etc/systemd/system/containerd.service.d/proxy.conf
#                         | （由本脚本 containerd 动作按 /etc/environment 显式写入，
#                         |   只连内网私服的机器可不配；kubeadm init 拉镜像走它）
#
# 本脚本固化了踩过的坑:
#   * `sudo 命令` 会丢弃 export 的环境变量（env_reset）——必须用
#     /etc/environment、`sudo VAR=... 命令` 或 `curl -x ...`
#   * no_proxy 大多数工具不支持 CIDR（192.168.40.0/24 写法无效），要写具体主机名/IP
#   * 本网络里 curl/wget 必须带 --connect-timeout/--max-time:
#     直连出去的包没有 RST，会卡好几分钟
#
# 用法:
#   sudo bash setup-proxy.sh [apply|docker|containerd|show|test|remove|help]
#
#   apply   (默认) 只配置 apt/dnf 代理 + 全局环境变量（拿包/脚本下载，不碰容器）
#   docker            配置 docker 守护进程代理并重启 docker（按需显式执行）
#   containerd        配置 containerd 守护进程代理并重启 containerd（按需显式执行）
#   show              打印当前代理配置（密码自动打码）
#   test              走代理的端到端连通性测试
#   remove            撤销本脚本写过的所有配置
#
# 修订: 1.4.1 —— containerd 动作与 docker 对称：未先跑 apply（/etc/environment
#   没有代理）时同样打印 [warn]，避免 drop-in 静默不生效
#
# 注意: /etc/environment 重新登录后生效；apt 立即生效。
# ============================================================
set -Eeuo pipefail

VERSION="1.4.1"

# 调试模式: sudo DEBUG=1 bash setup-proxy.sh <action> 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

# ---------- 代理服务器参数（服务器变更时只改这里） ----------
PROXY_HOST="192.168.40.198"
HTTP_PORT="8888"
SOCKS_PORT="1080"
PROXY_USER="puser"
PROXY_PASS_ENC="Password123%21"   # URL 编码: 密码里的 '!' 必须写成 %21
PROXY_URL="http://${PROXY_USER}:${PROXY_PASS_ENC}@${PROXY_HOST}:${HTTP_PORT}"
SOCKS_URL="socks5h://${PROXY_USER}:${PROXY_PASS_ENC}@${PROXY_HOST}:${SOCKS_PORT}"

# NO_PROXY 豁免：本地 + 全部 RFC1918 内网段 + 集群域名后缀。
# 内网地址走外网代理必然失败（代理路由不回内网），且会劫持 kubectl/kubeadm
# 到 apiserver 的连接（kubeadm 的 HTTPProxyCIDR 警告就是这件事）。
# CIDR 写法：Go 系工具（kubeadm/kubelet/kubectl/containerd）与新版 curl 支持；
# 不支持的老工具会忽略该条目，退回原有行为。
NO_PROXY_LIST="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"

APT_CONF="/etc/apt/apt.conf.d/95proxy"
DNF_CONF="/etc/dnf/dnf.conf"
ENV_FILE="/etc/environment"
DOCKER_CONF="/etc/systemd/system/docker.service.d/proxy.conf"
CONTAINERD_CONF="/etc/systemd/system/containerd.service.d/proxy.conf"
TS=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="/var/backups/proxy-config/$TS"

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
    echo "[ERROR] setup-proxy.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    [ -d "$BACKUP_DIR" ] && echo "Previous configs backed up at: $BACKUP_DIR" >&2
    echo "        debug: sudo DEBUG=1 bash $0 <action>   (full trace)" >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"
}

# 帮助信息：保持英文输出（服务器终端中文乱码问题）
usage() {
    echo "setup-proxy.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-proxy.sh [apply|docker|containerd|show|test|remove|help]

  apply   (default) configure package-manager proxy (apt on deb / dnf on rhel)
                    + global env (/etc/environment) ONLY; no daemon drop-ins
  docker            configure docker daemon proxy and restart docker (explicit opt-in)
  containerd        configure containerd daemon proxy and restart containerd (explicit opt-in)
  show              print current proxy configuration (passwords masked)
  test              end-to-end connectivity test through the proxy
  remove            undo everything this script wrote

Note: /etc/environment takes effect after re-login; apt/dnf apply at once.
EOF
}

# ---------- apply: 包管理器代理（apt/dnf 按家族自适应）+ 全局环境变量 ----------
# 只负责「能上网拿包」：不预埋任何容器守护进程 drop-in——只连内网私服、不需要容器出网的
# 机器不该被隐式开代理；需要 docker/containerd 出网时显式跑对应动作。
do_apply() {
    need_root "$@"
    mkdir -p "$BACKUP_DIR"
    for f in "$APT_CONF" "$DNF_CONF" "$ENV_FILE"; do
        [ -e "$f" ] && cp -a "$f" "$BACKUP_DIR/" || true
    done
    echo "Backed up existing config -> $BACKUP_DIR"
    log_chg "backup" "$APT_CONF $DNF_CONF $ENV_FILE" "$BACKUP_DIR"

    # 1a. apt（deb 系）：以 root 运行的 apt-get 立即生效
    # 精简/最小化系统可能没有 apt.conf.d 目录，写之前先建，避免 cat 重定向失败
    if command -v apt-get >/dev/null 2>&1; then
        mkdir -p "$(dirname "$APT_CONF")"
        cat > "$APT_CONF" <<EOF
Acquire::http::Proxy "${PROXY_URL}";
Acquire::https::Proxy "${PROXY_URL}";
EOF
        chmod 644 "$APT_CONF"
        echo "[ok] apt proxy    -> $APT_CONF (effective now)"
        log_chg "write" "$APT_CONF"
    else
        echo "[skip] apt proxy  -> not a deb system"
    fi

    # 1b. dnf/yum（rhel 系）：裸 dnf 命令、dnf 定时任务都要走代理
    # 幂等：先删旧 proxy= 行，再紧跟 [main] 段头插入；无 [main] 则补段头
    if command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        mkdir -p "$(dirname "$DNF_CONF")"
        [ -f "$DNF_CONF" ] || echo "[main]" > "$DNF_CONF"
        grep -q '^[ \t]*\[main\]' "$DNF_CONF" || sed -i '1i [main]' "$DNF_CONF"
        sed -i '/^[ \t]*proxy[ \t]*=/d' "$DNF_CONF"
        sed -i '/^[ \t]*\[main\]/a proxy='"${PROXY_URL}" "$DNF_CONF"
        echo "[ok] dnf proxy    -> $DNF_CONF (effective now)"
    else
        echo "[skip] dnf proxy  -> not a dnf system"
    fi

    # 2. 全局环境变量，覆盖 curl/wget/git 以及所有 sudo 命令。
    #    先清掉旧的代理行，保证重复运行幂等
    touch "$ENV_FILE"
    sed -E -i '/^(http_proxy|https_proxy|HTTP_PROXY|HTTPS_PROXY|no_proxy|NO_PROXY|all_proxy|ALL_PROXY)=/d' "$ENV_FILE"
    {
        echo "http_proxy=\"${PROXY_URL}\""
        echo "https_proxy=\"${PROXY_URL}\""
        # all_proxy/ALL_PROXY 供 curl/git 等识别 SOCKS5；apt/dnf/docker/containerd 不会用它
        #（那些仍走 HTTP 代理配置）；SOCKS_PORT=0 时跳过，便于显式关闭 SOCKS。
        if [ "${SOCKS_PORT:-0}" != "0" ]; then
            echo "all_proxy=\"${SOCKS_URL}\""
            echo "ALL_PROXY=\"${SOCKS_URL}\""
        fi
        echo "no_proxy=\"${NO_PROXY_LIST}\""
    } >> "$ENV_FILE"
    # 代理口令明文在文件里：只留 root 可读（systemd EnvironmentFile / PAM 都以 root 读）
    chmod 600 "$ENV_FILE"
    echo "[ok] env  proxy   -> $ENV_FILE (mode 600; re-login to take effect)"
    log_chg "write" "$ENV_FILE"

    echo ""
    echo "Verify now:      bash setup-proxy.sh test"
    echo "Docker daemon:   sudo bash setup-proxy.sh docker      (only if dockerd needs outbound net)"
    echo "containerd:      sudo bash setup-proxy.sh containerd  (only if CRI needs outbound net)"
    echo "NOTE: these files contain proxy credentials in plain text;"
    echo "      tighten permissions if this machine is multi-user."
}

# ---------- docker: 守护进程级代理（与 containerd 对称，按需显式执行） ----------
do_docker() {
    need_root "$@"
    if ! command -v docker >/dev/null 2>&1; then
        echo "docker is not installed yet; run this again after installing it"
        exit 0
    fi
    if [ ! -f "$ENV_FILE" ] || ! grep -Eq '^(http_proxy|https_proxy)=' "$ENV_FILE"; then
        echo "[warn] $ENV_FILE has no proxy config yet; run 'sudo bash $0 apply' first (otherwise dockerd will not pick up the proxy)"
    fi
    mkdir -p "$(dirname "$DOCKER_CONF")"
    # 与 containerd 一样用 EnvironmentFile 引用 /etc/environment：
    # 避免 systemd 对代理密码里 %21 的 specifier 展开（Environment= 会展开 %）
    cat > "$DOCKER_CONF" <<EOF
[Service]
EnvironmentFile=-/etc/environment
EOF
    chmod 644 "$DOCKER_CONF"
    systemctl daemon-reload
    systemctl restart docker
    sleep 2
    echo "[ok] docker daemon proxy -> $DOCKER_CONF"
    log_chg "write" "$DOCKER_CONF"
    echo ""
    echo "Verify (should list the proxy):"
    docker info 2>/dev/null | grep -i proxy || echo "(proxy not visible in docker info - check: systemctl status docker / $ENV_FILE)"
}

# ---------- containerd: CRI 守护进程代理（与 docker 动作对称，显式按需执行） ----------
do_containerd() {
    need_root "$@"
    if ! command -v containerd >/dev/null 2>&1; then
        echo "containerd is not installed yet; run this again after installing it"
        exit 0
    fi
    # 与 do_docker 对称：drop-in 是 EnvironmentFile 引用 /etc/environment，
    # 没先跑 apply 时 containerd 拿不到代理，只会静默失效，必须提前点破
    if [ ! -f "$ENV_FILE" ] || ! grep -Eq '^(http_proxy|https_proxy)=' "$ENV_FILE"; then
        echo "[warn] $ENV_FILE has no proxy config yet; run 'sudo bash $0 apply' first (otherwise containerd will not pick up the proxy)"
    fi
    mkdir -p "$(dirname "$CONTAINERD_CONF")"
    # EnvironmentFile 直接引用 /etc/environment（KEY=VALUE 格式天然兼容）：
    # http(s)_proxy/no_proxy 大小写 Go 系都认；且避开 systemd Environment=
    # 对 % 的 specifier 展开（代理密码 URL 编码里的 %21 会被吞）
    cat > "$CONTAINERD_CONF" <<EOF
[Service]
EnvironmentFile=-/etc/environment
EOF
    chmod 644 "$CONTAINERD_CONF"
    systemctl daemon-reload
    systemctl restart containerd
    sleep 2
    echo "[ok] containerd daemon proxy -> $CONTAINERD_CONF"
    log_chg "write" "$CONTAINERD_CONF"
}

# ---------- show: 当前配置状态（密码统一打码） ----------
mask_pw() {
    # 只保留 userinfo 的用户名部分，密码替换为 ***
    sed -E 's#(://[^:/@]+):([^@]*)@#\1:***@#g'
}

do_show() {
    echo "=== Proxy server (constants in this script) ==="
    echo "  HTTP   : $(printf '%s' "$PROXY_URL" | mask_pw)"
    echo "  SOCKS5 : $(printf '%s' "$SOCKS_URL" | mask_pw)"
    echo ""
    echo "=== $APT_CONF ==="
    if [ -f "$APT_CONF" ]; then mask_pw < "$APT_CONF"; else echo "  (not configured)"; fi
    echo ""
    echo "=== proxy lines in $DNF_CONF ==="
    if [ -f "$DNF_CONF" ] && grep -Eq '^[ \t]*proxy[ \t]*=' "$DNF_CONF"; then
        grep -E '^[ \t]*proxy[ \t]*=' "$DNF_CONF" | mask_pw
    else
        echo "  (not configured)"
    fi
    echo ""
    echo "=== proxy lines in $ENV_FILE ==="
    if [ -f "$ENV_FILE" ] && grep -Eq '^(http_proxy|https_proxy|no_proxy|all_proxy|ALL_PROXY)' "$ENV_FILE"; then
        grep -E '^(http_proxy|https_proxy|no_proxy|all_proxy|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY)' "$ENV_FILE" | mask_pw
    else
        echo "  (not configured)"
    fi
    echo ""
    echo "=== $DOCKER_CONF ==="
    if [ -f "$DOCKER_CONF" ]; then mask_pw < "$DOCKER_CONF"; else echo "  (not configured)"; fi
    echo ""
    echo "=== $CONTAINERD_CONF ==="
    if [ -f "$CONTAINERD_CONF" ]; then mask_pw < "$CONTAINERD_CONF"; else echo "  (not configured)"; fi
    echo ""
    echo "=== live check: sudo env | grep -i proxy ==="
    sudo -n env 2>/dev/null | grep -i proxy || echo "  (empty in sudo session -> /etc/environment not applied yet? re-login)"
}

# ---------- test: 端到端测试 ----------
do_test() {
    echo "== 1/2  TCP reachability of proxy port ${PROXY_HOST}:${HTTP_PORT}"
    if timeout 5 bash -c "exec 3<>/dev/tcp/${PROXY_HOST}/${HTTP_PORT}" 2>/dev/null; then
        echo "  [ok] port is open"
    else
        die "  [FAIL] port unreachable (3proxy down? firewall? wrong port?)"
    fi

    echo "== 2/2  real HTTPS fetch through the proxy (mirrors.aliyun.com, 20s cap)"
    log_env_proxy "proxy test"
    code=$(curl --connect-timeout 5 --max-time 20 -x "$PROXY_URL" \
        -s -o /dev/null -w '%{http_code}' "https://mirrors.aliyun.com/ubuntu/" 2>/dev/null || true)
    case "$code" in
        200|301) echo "  [ok] internet through proxy works (HTTP $code)" ;;
        "")      die "  [FAIL] no response through proxy (password wrong? ACL denies? 3proxy upstream broken?)"
        ;;
        *)       echo "  [warn] got HTTP $code (unusual but the proxy chain works)" ;;
    esac

    echo ""
    echo "apt check: $(apt-config dump 2>/dev/null | grep -c 'Acquire::.*Proxy' || true) proxy entries in apt config"
    echo "All good. For curl/wget in scripts remember: --connect-timeout / --max-time."
}

# ---------- remove: 撤销 ----------
do_remove() {
    need_root "$@"
    if [ -f "$APT_CONF" ]; then rm -f "$APT_CONF"; echo "[ok] removed $APT_CONF"; fi
    if [ -f "$DNF_CONF" ] && grep -Eq '^[ \t]*proxy[ \t]*=' "$DNF_CONF"; then
        sed -i '/^[ \t]*proxy[ \t]*=/d' "$DNF_CONF"
        echo "[ok] purged proxy lines from $DNF_CONF"
    fi
    if [ -f "$ENV_FILE" ]; then
        sed -E -i '/^(http_proxy|https_proxy|HTTP_PROXY|HTTPS_PROXY|no_proxy|NO_PROXY|all_proxy|ALL_PROXY)=/d' "$ENV_FILE"
        echo "[ok] purged proxy lines from $ENV_FILE"
    fi
    if [ -f "$DOCKER_CONF" ]; then
        rm -f "$DOCKER_CONF"
        systemctl daemon-reload
        if command -v docker >/dev/null 2>&1; then systemctl restart docker; fi
        echo "[ok] removed $DOCKER_CONF (docker restarted)"
    fi
    if [ -f "$CONTAINERD_CONF" ]; then
        rm -f "$CONTAINERD_CONF"
        systemctl daemon-reload
        if command -v containerd >/dev/null 2>&1; then systemctl restart containerd; fi
        echo "[ok] removed $CONTAINERD_CONF (containerd restarted)"
    fi
    echo ""
    echo "Re-login to clear proxy vars from your current session."
}

# ---------- 主流程 ----------
main() {
    log_init setup-proxy
    log_diag_register docker net
    local action="${1:-apply}"
    case "$action" in
        apply)  do_apply "$@" ;;
        docker) do_docker "$@" ;;
        containerd) do_containerd "$@" ;;
        show)   do_show ;;
        test)   do_test ;;
        remove) do_remove "$@" ;;
        help|-h|--help) usage ;;
        *)      usage; die "unknown action: $action" ;;
    esac
}

# 只在直接执行时跑主流程（被单元测试 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
