#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# setup-time.sh —— 跨发行版时间同步配置工具（chrony）
#
# 做三件事: 装 chrony（缺才装）、把 NTP 服务器与时区配好、等服务同步并当场验证。
# 与 setup-ip.sh 同一套家族判定: 只看机器上实际存在的包管理器，不查 os-release ID 表。
#
# 用法:
#   sudo bash setup-time.sh apply [-z 时区] [-S 服务器列表(逗号分隔)] [-y]
#   sudo bash setup-time.sh status          # 只读: 时区 / NTP / 同步状态 / 偏移
#
# 示例:
#   sudo bash setup-time.sh apply                            # 上海时区 + 默认 NTP
#   sudo bash setup-time.sh apply -S ntp1.lan,10.0.0.1      # 内网 NTP（离线机房常态）
#
# 注意:
#   * 装包需要出网（走机器已有的源与代理环境）；纯离线机器请手工装 chrony 后再跑
#   * deb 家族: apt 索引为空/过期导致 "no installation candidate" 时，
#     自动 apt-get update 后重试一次；源里确实没有 chrony 才报错
#   * 服务器列表为空时用默认值（ntp.aliyun.com + ntp.tencent.com）
#   * 时间跳变对 etcd/数据库是大事: chrony 平滑追时（默认 1 秒内偏差才步进），
#     偏差巨大（小时级）的机器首次同步需要几分钟，属正常
# ============================================================
set -Eeuo pipefail

VERSION="1.0"

if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

TIMESTAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="/var/backups/time-config/$TIMESTAMP"
DEFAULT_TZ="Asia/Shanghai"
DEFAULT_SERVERS="ntp.aliyun.com,ntp.tencent.com"
# 时区库目录（单元测试里指向临时目录）
ZONEINFO_DIR="${ZONEINFO_DIR:-/usr/share/zoneinfo}"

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
    echo "[ERROR] setup-time.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    echo "Debug: sudo DEBUG=1 bash $0 ...  (full trace)" >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() { [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"; }

usage() {
    echo "setup-time.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-time.sh apply [-z TZ] [-S SERVERS] [-y]
       sudo bash setup-time.sh status

apply    install chrony (if missing), configure NTP servers + timezone,
         enable the service and verify it actually syncs
status   read-only: timezone / NTP / sync state / offset

Options (apply):
  -z <TZ>        timezone, e.g. Asia/Shanghai (default) or UTC
  -S <servers>   comma-separated NTP servers. Default: ntp.aliyun.com,ntp.tencent.com
  -y             skip interactive confirmation
  -h             help

Family detection matches setup-ip.sh: whatever of apt-get / dnf / yum is
actually present decides the package commands (no os-release ID tables).
EOF
}

# ---------- 家族判定（与 kvm-setup.sh 的 detect_family 同思路） ----------
# deb | rhel；都不认识返回 1。zypper（openSUSE）明确拒绝并给指引
detect_family() {
    if command -v apt-get >/dev/null 2>&1; then
        echo deb; return 0
    fi
    if command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        echo rhel; return 0
    fi
    if command -v zypper >/dev/null 2>&1; then
        die "openSUSE is not supported yet. Install manually: zypper install chrony"
    fi
    return 1
}

# chrony 配置路径/服务名探测:
#   1. 环境变量显式覆盖（CHRONY_CONF / CHRONY_SVC）
#   2. 运行中的 chronyd 命令行带 -f <path> 时以它为准（自编译/非常规布局）
#   3. 家族默认: deb = /etc/chrony/chrony.conf + chrony，
#                rhel = /etc/chrony.conf + chronyd
#   4. 未知家族: 选实际存在的候选配置文件 / systemd 实际存在的 unit，
#                找不到则报错并提示设置环境变量，避免改错文件
chrony_conf() {
    if [ -n "${CHRONY_CONF:-}" ]; then
        printf '%s\n' "$CHRONY_CONF"
        return 0
    fi

    local conf="" family=""
    conf=$(chrony_proc_conf 2>/dev/null || true)
    if [ -n "$conf" ]; then
        printf '%s\n' "$conf"
        return 0
    fi

    family=$(detect_family 2>/dev/null || true)
    case "$family" in
        deb)  echo /etc/chrony/chrony.conf; return 0 ;;
        rhel) echo /etc/chrony.conf; return 0 ;;
    esac
    for conf in /etc/chrony/chrony.conf /etc/chrony.conf; do
        if [ -f "$conf" ]; then
            printf '%s\n' "$conf"
            return 0
        fi
    done
    die "cannot determine chrony config path on this system (set CHRONY_CONF=/path/to/chrony.conf)"
}

chrony_svc() {
    if [ -n "${CHRONY_SVC:-}" ]; then
        printf '%s\n' "$CHRONY_SVC"
        return 0
    fi

    local family="" svc=""
    family=$(detect_family 2>/dev/null || true)
    case "$family" in
        deb)  echo chrony; return 0 ;;
        rhel) echo chronyd; return 0 ;;
    esac
    for svc in chronyd chrony; do
        if command -v systemctl >/dev/null 2>&1 && systemctl cat "$svc.service" >/dev/null 2>&1; then
            echo "$svc"
            return 0
        fi
    done
    die "cannot determine chrony service name on this system (set CHRONY_SVC=chronyd|chrony)"
}

# 从 chronyd 命令行（NUL 分隔的 cmdline 文件）中提取 -f 指定的配置文件
parse_chrony_conf_arg() { # $1=cmdline 文件路径
    local file=$1 tok prev="" path=""
    [ -r "$file" ] || return 1
    while IFS= read -r -d '' tok; do
        if [ "$prev" = "-f" ]; then path=$tok; break; fi
        case "$tok" in
            -f) prev="-f" ;;
            -f?*) path=${tok#-f}; break ;;
        esac
    done < "$file"
    [ -n "$path" ] || return 1
    printf '%s\n' "$path"
}

# 运行中 chronyd 的 -f 配置路径（没有运行中的 chronyd / 未带 -f 时返回 1）
chrony_proc_conf() {
    local pid=""
    if command -v pgrep >/dev/null 2>&1; then
        pid=$(pgrep -xo chronyd 2>/dev/null || true)
    elif command -v ps >/dev/null 2>&1; then
        pid=$(ps -eo pid=,comm= 2>/dev/null | awk '$2 == "chronyd" { p = $1 } END { print p }' || true)
    fi
    [ -n "$pid" ] && [ -r "/proc/$pid/cmdline" ] || return 1
    parse_chrony_conf_arg "/proc/$pid/cmdline"
}

chrony_installed() {
    command -v chronyc >/dev/null 2>&1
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

apt_install() {
    apt_get install -y "$@"
}

# apt 刷新索引：新装机/清过 /var/lib/apt/lists 的机器上不 update 直接 install，
# 会报 "no installation candidate"（exit 100）。参数与 setup-deb 的 apt_update 同口径
apt_update() {
    apt_wait_idle
    apt-get -o DPkg::Lock::Timeout=600 \
            -o Acquire::Retries=3 \
            -o Acquire::http::Timeout=60 \
            -o Acquire::https::Timeout=60 \
            update
}

install_chrony() {
    local family pm pkgs
    family=$(detect_family) || die "cannot tell the package family of this host (no apt-get/dnf/yum in PATH) - install chrony manually, then re-run"
    case $family in
        deb)  pm=apt-get; pkgs=chrony ;;
        rhel) if command -v dnf >/dev/null 2>&1; then pm=dnf; else pm=yum; fi; pkgs=chrony ;;
    esac
    echo "Installing chrony via $pm ..."
    # deb 家族: 先直装（索引新鲜的机器一步到位，不白跑 update）；失败多半是索引为空/过期，
    # 刷新后重试一次，仍失败说明源里确实没有 chrony，给手工指引。
    # apt/dnf 走各自的代理配置（apt 用 apt-config 的 95proxy，dnf 用 dnf.conf），不依赖会话变量
    if [ "$pm" = apt-get ]; then
        if log_cmd "apt-get install chrony" apt_install "$pkgs"; then
            return 0
        fi
        # 注意: log_cmd … || die 保持在同一物理行——出网统计按行匹配，拆行会把 die 文案里的
        # "apt-get update" 当成未包装的出网命令（log-gaps 棘轮会红）
        log_cmd "apt-get update" apt_update || die "apt-get update failed (another apt process may hold the lock; retry after it finishes or check 'ps aux | grep apt')"
        echo "Retrying chrony install after apt-get update ..."
        log_cmd "apt-get install chrony (retry)" apt_install "$pkgs" || die "chrony still not installable after 'apt-get update' - check apt sources (/etc/apt/sources.list*) or install chrony manually, then re-run"
    else
        log_cmd "chrony install ($pm)" env DEBIAN_FRONTEND=noninteractive "$pm" install -y "$pkgs"
    fi
}

# ---------- apply ----------

# 时区: 优先 timedatectl；没有 systemd 的机器退回 /etc/localtime 软链
set_timezone() {
    local tz=$1
    [ -e "$ZONEINFO_DIR/$tz" ] || die "unknown timezone: $tz (see: timedatectl list-timezones)"
    if command -v timedatectl >/dev/null 2>&1; then
        timedatectl set-timezone "$tz"
    else
        ln -snf "$ZONEINFO_DIR/$tz" /etc/localtime
    fi
    echo "[ok] timezone: $tz"
    log_chg "timezone" "$tz"
}

# 写 chrony 配置: 只保留与我们相关的核心指令，整份替换（原文件已备份）。
# makestep 1.0 3: 头 3 次更新里偏差超过 1 秒才步进——避免大偏差机器一步跳穿
write_chrony_conf() { # $1=输出路径 $2=逗号分隔的服务器列表
    local conf=$1 servers=$2 s
    mkdir -p "$(dirname "$conf")"
    {
        echo "# written by setup-time.sh v$VERSION at $(date '+%F %T')"
        echo "# previous config backed up at: $BACKUP_DIR"
        echo "driftfile /var/lib/chrony/drift"
        echo "makestep 1.0 3"
        echo "rtcsync"
        IFS=,
        for s in $servers; do
            echo "server $s iburst"
        done
        unset IFS
    } > "$conf"
    chmod 644 "$conf"
    log_chg "write" "$conf" "backup: $BACKUP_DIR"
}

# 等同步到位: chronyc tracking 出现 Leap status Normal 且有 stratum 即视为同步。
# 大偏差机器要追几分钟，这里最多等 wait_secs 秒，等不到不算失败（服务在跑就行），
# 最后一行 WARN 说清楚
wait_sync() { # $1=最多等几秒
    local wait_secs=$1 i=0 leap stratum
    while [ "$i" -lt "$wait_secs" ]; do
        leap=$(chronyc tracking 2>/dev/null | awk -F': *' '/^Leap/{print $2}')
        stratum=$(chronyc tracking 2>/dev/null | awk -F': *' '/^Stratum/{print $2}')
        if [ "$leap" = "Normal" ] && [ -n "$stratum" ] && [ "$stratum" -gt 0 ] 2>/dev/null; then
            echo "[ok] synchronized (stratum $stratum)"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done
    echo "[warn] not synchronized yet (stratum ${stratum:-?}, leap ${leap:-?})"
    echo "       the service is running and will catch up; large offsets take minutes:"
    echo "       check with: setup-time.sh status"
    return 0
}

do_apply() {
    need_root "$@"
    local tz="$DEFAULT_TZ" servers="$DEFAULT_SERVERS" assume=0 opt
    while getopts ":z:S:yh" opt; do
        case $opt in
            z) tz=$OPTARG ;;
            S) servers=$OPTARG ;;
            y) assume=1 ;;
            h) usage; exit 0 ;;
            \?) die "unknown option: -$OPTARG" ;;
        esac
    done
    local conf svc current
    conf=$(chrony_conf)
    svc=$(chrony_svc)

    echo "============================================"
    echo " Timezone  : $tz"
    echo " NTP       : ${servers//,/ }"
    echo " Config    : $conf"
    echo "============================================"
    if chrony_installed; then
        current=$(timedatectl show -p Timezone -p NTPSynchronized -value 2>/dev/null | tr '\n' ' ' || true)
        echo "Current    : ${current:-unknown}"
    else
        echo "Current    : chrony not installed"
    fi
    if [ "$assume" -ne 1 ]; then
        if [[ -t 0 ]]; then
            local reply
            read -r -p "Proceed? [y/N]: " reply
            case $reply in y|Y) ;; *) die "Cancelled" ;; esac
        else
            die "Non-interactive: pass -y"
        fi
    fi

    mkdir -p "$BACKUP_DIR"
    if [ -f "$conf" ]; then
        cp -a "$conf" "$BACKUP_DIR/"
        echo "Backed up existing chrony config -> $BACKUP_DIR"
    fi

    # 缺才装；已装时不动包（离线机器升级是另一回事）
    if ! chrony_installed; then
        install_chrony
    else
        echo "[info] chrony already installed"
    fi

    set_timezone "$tz"
    write_chrony_conf "$conf" "$servers"
    # enable --now 对已 active 的服务不会重启，新写的 chrony.conf 不会生效；
    # 必须显式 restart，确保重跑本步骤也能加载新配置。
    log_swallow "systemctl enable $svc" systemctl enable "$svc"
    log_cmd "restart $svc" systemctl restart "$svc"
    echo "[ok] service: $svc enabled and restarted"
    wait_sync 15

    echo ""
    echo "Verify: setup-time.sh status"
    echo "[STATUS] ok"
}

# ---------- status（只读，无 root 也能跑） ----------
do_status() {
    local tz ntp synced
    if command -v timedatectl >/dev/null 2>&1; then
        tz=$(timedatectl show -p Timezone -value 2>/dev/null || true)
        ntp=$(timedatectl show -p NTP -value 2>/dev/null || true)
        synced=$(timedatectl show -p NTPSynchronized -value 2>/dev/null || true)
    else
        tz=$(readlink /etc/localtime 2>/dev/null | sed 's|^.*zoneinfo/||')
        ntp="?"
        synced="?"
    fi
    echo "timezone : ${tz:-unknown}"
    echo "ntp      : ${ntp:-unknown}"
    echo "synced   : ${synced:-unknown}"
    if command -v chronyc >/dev/null 2>&1; then
        chronyc tracking 2>/dev/null | grep -E '^(Stratum|System time|Last offset|Leap)' || true
        echo "sources  :"
        chronyc sources 2>/dev/null | head -6 || true
    else
        echo "chronyc  : not installed"
    fi
}

main() {
    log_init setup-time
    log_diag_register time
    case "${1:-help}" in
        apply)  shift; do_apply "$@" ;;
        status) do_status ;;
        version|-V|--version) echo "setup-time.sh v$VERSION" ;;
        help|-h|--help) usage ;;
        *)      usage; die "unknown action: $1" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
