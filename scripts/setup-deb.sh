#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# AUTO-GENERATED, DO NOT EDIT. Edit tools/script-src/ and run:
#   bash tools/gen-setup.sh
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
#   sudo bash setup-deb.sh containerd-install       # 安装/升级 containerd >= 1.7
#   sudo bash setup-deb.sh containerd-config        # containerd 配置(certs.d 开关, 必做!)
#   sudo bash setup-deb.sh precheck                 # init 前只读环境预检(仓库/CRI/pause/代理)
#   sudo bash setup-deb.sh init [-a IP] [-c CIDR] [--hostname NAME] [--disable-swap]
#   sudo bash setup-deb.sh cni [flannel|calico] [-c CIDR] | join | status | reset [-y] | version | help
#
# 支持发行版: Ubuntu 18.04+ / Debian 11+（含 ID_LIKE 衍生版识别）
# Debian 10 及更老不支持（安全源命名规则不同）
#
# 三条通道自动打通:
#   apt 源           -> deb822 文件（国内镜像可选）
#   GPG/文件下载      -> 自动复用 apt 已配置的代理（95proxy）
#   docker/k8s 镜像   -> 设置公共加速器/私服（certs.d + daemon.json）+ registry.aliyuncs.com/google_containers
#
# 注意: 本文件注释为中文；运行时输出保持英文，避免终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.1"

# >>> RETRY-MODULE-BEGIN (copied from tools/script-src/retry.sh; keep in sync) >>>
# 标准重试模块（规范源：tools/script-src/retry.sh；独立脚本内嵌同一份并逐字校验）
# 环境变量:
#   RETRY_MAX      总尝试次数（含首次，>=1；默认 3；1=不重试）
#   RETRY_MODE     exp=指数退避（默认，别名 exponential/backoff）
#                  fixed=等时重试（别名 const/equal/interval）
#   RETRY_INTERVAL 基准间隔秒（默认 2；exp: base*2^(attempt-1)，fixed: 固定 base）
retry_run_to() { # $1=日志文件（空=继承当前 stdout/stderr；非空=每次尝试覆盖写入） $2=标签; 其余=命令
    local log="$1" label="$2"
    shift 2
    local max="${RETRY_MAX:-3}" mode="${RETRY_MODE:-exp}" base="${RETRY_INTERVAL:-2}"
    case "$max" in ''|*[!0-9]*) max=3 ;; esac
    [ "$max" -ge 1 ] || max=3
    case "$base" in ''|*[!0-9]*) base=2 ;; esac
    case "$mode" in
        exp|exponential|backoff) mode=exp ;;
        fixed|const|equal|interval) mode=fixed ;;
        *) mode=exp ;;
    esac
    local attempt=1 rc=0 delay
    while :; do
        rc=0
        if [ -n "$log" ]; then
            "$@" >"$log" 2>&1 || rc=$?
        else
            "$@" || rc=$?
        fi
        [ "$rc" -eq 0 ] && return 0
        if [ "$attempt" -ge "$max" ]; then
            return "$rc"
        fi
        if [ "$mode" = "fixed" ]; then
            delay="$base"
        elif [ "$attempt" -ge 10 ]; then
            delay=$(( base * 512 ))
        else
            delay=$(( base << (attempt - 1) ))
        fi
        echo "[warn] $label failed (attempt $attempt/$max), retrying in ${delay}s ..." >&2
        sleep "$delay"
        attempt=$((attempt + 1))
    done
}

retry_run() { # $1=标签; 其余=命令；输出继承当前 stdout/stderr
    local label="$1"
    shift
    retry_run_to "" "$label" "$@"
}
# <<< RETRY-MODULE-END <<<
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
# 跨片段常量：deb.sh / rhel.sh 读取
# shellcheck disable=SC2034
K8S_SERIES_DEFAULT="1.37"
PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10"
IMAGE_REPO="registry.aliyuncs.com/google_containers"
# ctr 拉镜像走的是 ctr 进程自己的环境（客户端出网，不吃 daemon 的 drop-in）；
# 从这里读代理注入 ctr 命令——不用会话里的环境变量（GUI 长连接是连接建立时的旧快照，
# apply 之后不会刷新，见 setup-proxy.sh / AGENTS.md）
ENV_PROXY_FILE="${ENV_PROXY_FILE:-/etc/environment}"
# S4 供应链：CNI 清单钉 release tag + SHA256 校验，不跟 master（上游未验证的改动
# 会被 kubectl apply 直接带进集群）。三个源（官方 raw / gitee / ghfast）对同一 tag
# 服务相同字节，2027-01-01 实测哈希一致；换 tag 时必须同步更新哈希（verify_
# manifest_sha256 发现无哈希会拒绝执行，见下面的函数）。
# 顶层常量：保留供后续 CNI 安装与 gen-parity 名单校验
# shellcheck disable=SC2034
CNI_URL="https://raw.githubusercontent.com/flannel-io/flannel/v0.29.0/Documentation/kube-flannel.yml"
CNI_FLANNEL_TAG="v0.29.0"
CNI_FLANNEL_SHA256="ce6648c9361be12c2fd9e6fc0d9bdce1905bc73d619bc8e8ff426737c6b29415"
# 固定 tag 而非 master：清单随版本变，生产环境要可复现；v3.32 起 CALICO_IPV4POOL_CIDR
# 块默认注释，do_cni 里做了放开+改网段的兼容处理
# 跨片段常量：deb.sh / rhel.sh 的 do_cni 读取
# shellcheck disable=SC2034
CNI_CALICO_TAG="v3.33.0"
CNI_CALICO_SHA256="2de8f47595fb9c41b3f47d7b767a1f8e72ecf84057af834738ff12689a234da5"
CALICO_URL="https://raw.githubusercontent.com/projectcalico/calico/${CNI_CALICO_TAG}/manifests/calico.yaml"

# 钉住哈希的读取口：环境变量 CNI_SHA256_FLANNEL / CNI_SHA256_CALICO 可覆盖
# （bats 桩 curl 落盘的是测试夹具字节，测试把夹具哈希报进来——生产环境没有这两个
# 环境变量，走钉住的常量；与 K8S_MANIFEST_TMP / APT_PROC_DIR 等测试接缝同款）
cni_expected_sha256() { # $1=flannel|calico -> 哈希（未钉时输出空）
    case $1 in
        flannel) printf '%s' "${CNI_SHA256_FLANNEL:-$CNI_FLANNEL_SHA256}" ;;
        calico)  printf '%s' "${CNI_SHA256_CALICO:-$CNI_CALICO_SHA256}" ;;
        *) return 1 ;;
    esac
}

# CNI 清单校验：下载完成后、sed 改写前调用（改写会动字节，校验必须在前）。
# 哈希不匹配 -> 删掉清单并 die；未钉哈希（维护者升 tag 忘了更新表）同样拒绝。
verify_manifest_sha256() { # $1=清单文件 $2=flannel|calico
    local f=$1 plugin=$2 expect actual
    expect=$(cni_expected_sha256 "$plugin")
    [ -n "$expect" ] \
        || die "no SHA256 pinned for the $plugin manifest - pin one in common.sh before installing (supply chain)"
    # 不写 command -v x >/dev/null 2>&1（log-gaps 的 swallow/full 指标）；[ -n "$(command -v ...)" ] 同义
    [ -n "$(command -v sha256sum)" ] || die "sha256sum not found - cannot verify the $plugin manifest"
    # sha256sum 失败（清单被并发删掉等）actual 为空，走下面的 mismatch 分支报错
    actual=$(sha256sum "$f" | awk '{print $1}') || :
    if [ "$actual" != "$expect" ]; then
        log_try "remove tampered manifest" rm -f "$f"
        die "manifest checksum mismatch for $plugin (expected $expect, got $actual) - \
possible tampering or tag drift; manifest deleted, NOT applied"
    fi
}

# ---------- 包索引刷新 stamp（deb/rhel 公共） ----------
# GUI 远端执行是「每个操作一次独立脚本运行」：进程内的新鲜标记活不过单次运行，
# 每个操作都会重付一次全量刷新。stamp 文件记录上次成功刷新的 epoch（秒），
# TTL 内的后续操作（连跑队列、管理页连续动作、升级链）直接跳过刷新；
# 显式刷新（换源/加仓库后）成功会重写 stamp 自然续期。
# 写入失败按「未记录」处理（fail-open：下个操作重新刷新，只多刷不漏刷）。
stamp_write() { # $1=stamp 文件
    [ -n "$1" ] || return 0
    date +%s > "$1" || return 0
}
stamp_fresh() { # $1=stamp 文件 $2=TTL 秒 -> 0=新鲜（可跳过刷新）
    [ -n "$1" ] && [ -f "$1" ] || return 1
    local now ts age
    now=$(date +%s) || return 1
    read -r ts < "$1" || return 1
    case "$ts" in ''|*[!0-9]*) return 1 ;; esac   # 空/损坏内容按不新鲜处理
    age=$((now - ts))
    [ "$age" -ge 0 ] && [ "$age" -lt "$2" ]       # 未来时间戳（时钟回拨）按不新鲜处理
}

# 调试模式: sudo DEBUG=1 bash <本脚本> <action> ...
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

die() {
    echo "[ERROR] $*" >&2
    log_on_die "$@"
    exit 1
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

# 可选参数仅用于失败提示里回显命令；主流程不传参
# shellcheck disable=SC2120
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
# 会报 unknown service runtime.v1.RuntimeService）；基础门槛 >= 1.7。
# 分档（台账 §6 P1）：上游对 containerd 1.x 的支持只到 K8s 1.35——节点已装
# kubeadm minor >= 1.36 时要求 >= 2.0（返回 1，调用方走 containerd.io=2.x 升级路径）。
# $CONTAINERD_REQ_DESC：当前生效的门槛描述（提示文案引用）；
# $CONTAINERD_EOL_WARN：放行已 EOL 的 1.x 线时置非空，调用方可打 [warn]。
containerd_version_ok() {
    local v major minor k8s_ver k8s_minor
    CONTAINERD_REQ_DESC=">= 1.7"
    CONTAINERD_EOL_WARN=""
    v=$(containerd_version)
    [ -n "$v" ] || return 1
    major=${v%%.*}
    minor=${v#*.}; minor=${minor%%.*}
    [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
    (( major > 1 || (major == 1 && minor >= 7) )) || return 1
    if [ "$major" -eq 1 ]; then
        # kubeadm 在场时按其 minor 分档：1.36+ 只配 containerd 2.x
        if command -v kubeadm >/dev/null 2>&1 \
            && k8s_ver=$(kubeadm version -o short 2>/dev/null | sed 's/^v//') \
            && k8s_minor=$(printf '%s' "$k8s_ver" | awk -F. '{print $2}') \
            && [[ "$k8s_minor" =~ ^[0-9]+$ ]] \
            && [ "$k8s_minor" -ge 36 ]; then
            CONTAINERD_REQ_DESC=">= 2.0 (kubeadm $k8s_ver requires containerd 2.x)"
            return 1
        fi
        CONTAINERD_EOL_WARN="containerd 1.x is EOL upstream (k8s >= 1.36 needs containerd 2.x); plan an upgrade"
    fi
    return 0
}

# containerd 统一使用 certs.d/<registry>/hosts.toml 机制（config_path 机制）：
#   * 所有 registry 段的 config_path 必须指向 certs_dir，不能为空（空了 hosts.toml 不生效）
#   * containerd 2.x 里 config_path 非空与旧式 registry.mirrors 互斥（会报
#     `mirrors` cannot be set when `config_path` is provided，导致 CRI 不可用），
#     因此把遗留的 registry.mirrors 段整体移除（迁移由 migrate_containerd_mirrors 先做）
enable_containerd_certs_d() {
    local cfg="$1" certs_dir="$2"
    # 先记下 CRI 插件大版本：下面的 awk 会删掉旧式 mirror 段，事后就认不出了
    local plugin_key='io.containerd.grpc.v1.cri'
    grep -q 'io.containerd.cri.v1.images' "$cfg" && plugin_key='io.containerd.cri.v1.images'
    awk -v certs="$certs_dir" '
        function is_registry_header(s) {
            return s ~ /^[[:space:]]*\[.*\.registry\][[:space:]]*$/
        }
        function is_mirror_header(s) {
            return s ~ /^[[:space:]]*\[.*\.registry\.mirrors\.[^]]*\][[:space:]]*$/
        }
        /^[[:space:]]*\[/ {
            if (in_reg && !seen_cfg) {
                print "  config_path = \"" certs "\""
            }
            seen_cfg = 0
            if (is_mirror_header($0)) {
                in_mirror = 1
                in_reg = 0
                next
            }
            in_mirror = 0
            in_reg = is_registry_header($0)
            print
            next
        }
        in_mirror { next }
        in_reg && /^[[:space:]]*config_path[[:space:]]*=/ {
            match($0, /^[[:space:]]*/)
            print substr($0, RSTART, RLENGTH) "config_path = \"" certs "\""
            seen_cfg = 1
            next
        }
        { print }
        END {
            if (in_reg && !seen_cfg) {
                print "  config_path = \"" certs "\""
            }
        }
    ' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
    # 模板里若没有 registry 段，按大版本补一个（已有段已在上面原地补 config_path，避免重复表）
    if ! grep -Eq '^[[:space:]]*\[.*\.registry\][[:space:]]*$' "$cfg"; then
        cat >> "$cfg" <<EOF

[plugins."$plugin_key".registry]
  config_path = "$certs_dir"
EOF
    fi
    echo "[ok] containerd config_path -> $certs_dir (certs.d mechanism)"
}

# 写 certs.d/<host>/hosts.toml（增量：已有文件一律不覆盖，保护用户/私服接入步骤的配置）
# $1=certs_dir $2=host $3=server 上游 $4...=端点 URL（可多个，按序回退）
# 可选环境变量 CERTS_SKIP_VERIFY_HOSTS：空格分隔的 host:port，命中端点时写 skip_verify = true
write_certs_d_hosts() {
    local certs_dir="$1" host="$2" server="$3"; shift 3
    local dir="$certs_dir/$host"
    local f="$dir/hosts.toml"
    [ -f "$f" ] && { echo "[info] $f already exists, keeping it"; return 0; }
    local ep seen=" " ep_host skip_hosts="${CERTS_SKIP_VERIFY_HOSTS:-}"
    mkdir -p "$dir"
    {
        echo "# generated by setup-registry-client.sh"
        echo "server = \"$server\""
        for ep in "$@"; do
            [ -n "$ep" ] || continue
            ep="${ep%/}"
            case "$seen" in *" $ep "*) continue ;; esac
            seen="$seen$ep "
            echo ""
            echo "[host.\"$ep\"]"
            echo '  capabilities = ["pull", "resolve"]'
            ep_host="${ep#*://}"
            ep_host="${ep_host%%/*}"
            if [ -n "$skip_hosts" ]; then
                case " $skip_hosts " in
                    *" $ep_host "*) echo '  skip_verify = true' ;;
                esac
            fi
        done
    } > "$f"
    echo "[ok] containerd hosts.toml -> $f"
}

# 把旧式 config.toml 的 registry.mirrors."<host>" 迁移到 certs.d/<host>/hosts.toml，
# 再由 enable_containerd_certs_d 删除旧式段；已有 hosts.toml 不覆盖。
# endpoint 数组支持单行或多行写法，host 支持单/双引号；旧 registry.configs.<host>.tls 的
# insecure_skip_verify = true 会迁移为对应端点的 skip_verify = true。
migrate_containerd_mirrors() {
    local cfg="$1" certs_dir="$2"
    grep -q 'registry\.mirrors\.' "$cfg" || return 0
    local rows host endpoint
    rows=$(awk -v sq="'" '
        function flush_buf(   s) {
            if (buf == "") return
            gsub(sq, "\"", buf)
            while (match(buf, /"[^"]*"/)) {
                s = substr(buf, RSTART, RLENGTH)
                gsub(/"/, "", s)
                if (s != "") print cur_host "\t" s
                buf = substr(buf, RSTART + RLENGTH)
            }
            buf = ""
        }
        /^[[:space:]]*\[/ {
            if (in_ep) { flush_buf(); in_ep = 0 }
            in_sec = 0
            if ($0 ~ /^[[:space:]]*\[.*registry\.mirrors\.[^]]+\][[:space:]]*$/) {
                h = $0
                sub(/^.*registry\.mirrors\./, "", h)
                sub(/\][[:space:]]*$/, "", h)
                gsub(sq, "", h)
                gsub(/"/, "", h)
                cur_host = h
                in_sec = 1
            }
            next
        }
        in_sec && !in_ep && $0 ~ /^[[:space:]]*endpoint[[:space:]]*=/ {
            buf = $0
            sub(/^[^=]*=[[:space:]]*/, "", buf)
            if (index(buf, "[") > 0) {
                sub(/^\[/, "", buf)
                if (index(buf, "]") > 0) {
                    sub(/\].*$/, "", buf)
                } else {
                    in_ep = 1
                }
            }
            if (!in_ep) flush_buf()
            next
        }
        in_ep {
            b = $0
            if (index(b, "]") > 0) {
                sub(/\].*$/, "", b)
                buf = buf " " b
                in_ep = 0
                flush_buf()
            } else {
                buf = buf " " b
            }
        }
    ' "$cfg")
    if [ -z "$rows" ]; then
        echo "[warn] legacy registry.mirrors found in $cfg but no endpoint could be parsed; leaving it untouched" >&2
        return 1
    fi
    local skip_hosts
    skip_hosts=$(awk -v sq="'" '
        /^[[:space:]]*\[/ {
            in_tls = 0
            if ($0 ~ /^[[:space:]]*\[.*registry\.configs\.[^]]+\.tls\][[:space:]]*$/) {
                h = $0
                sub(/^.*registry\.configs\./, "", h)
                sub(/\.tls\][[:space:]]*$/, "", h)
                gsub(sq, "", h)
                gsub(/"/, "", h)
                tls_host = h
                in_tls = 1
            }
            next
        }
        in_tls && /^[[:space:]]*insecure_skip_verify[[:space:]]*=[[:space:]]*true/ { print tls_host }
    ' "$cfg" | tr '\n' ' ')
    local CERTS_SKIP_VERIFY_HOSTS="$skip_hosts"
    echo "[info] migrating legacy registry.mirrors sections to $certs_dir"
    local cur_host="" eps=() server
    while IFS=$'\t' read -r host endpoint; do
        [ -n "$host" ] || continue
        if [ -n "$cur_host" ] && [ "$cur_host" != "$host" ]; then
            server="https://$cur_host"
            [ "$cur_host" = "docker.io" ] && server="https://registry-1.docker.io"
            write_certs_d_hosts "$certs_dir" "$cur_host" "$server" "${eps[@]}"
            eps=()
        fi
        cur_host="$host"
        eps+=("$endpoint")
    done <<< "$rows"
    if [ -n "$cur_host" ]; then
        server="https://$cur_host"
        [ "$cur_host" = "docker.io" ] && server="https://registry-1.docker.io"
        write_certs_d_hosts "$certs_dir" "$cur_host" "$server" "${eps[@]}"
    fi
}

# 校验 CRI v1 runtime API 确实可用：kubeadm preflight 会通过 runtime.v1.RuntimeService
# 连接 containerd，版本过旧（<1.6 只有 v1alpha2）、插件被禁用或加载失败都会报
# "unknown service runtime.v1.RuntimeService"。优先用 crictl 直接打 CRI（与 kubeadm 同路径），
# 没装 cri-tools 时退回 ctr 插件表（且只认 runtime 插件，不能拿 images 插件当通过）。
verify_containerd_cri() {
    local endpoint="unix:///var/run/containerd/containerd.sock"
    local out=""
    if command -v crictl >/dev/null 2>&1; then
        local cri_err=""
        for _ in 1 2 3 4 5 6 7 8 9 10; do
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
        for _ in 1 2 3 4 5 6 7 8 9 10; do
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

# ctr 2.x 拉镜像时带 --hosts-dir 读 containerd 的 hosts.toml（私服/加速器）；
# 老版本 ctr 不认该旗标时退回直连原仓库。成功时静默，失败时把真实报错透传到 stderr。
ctr_pull_with_hosts() { # $1=镜像引用 $2=http(s)_proxy $3=no_proxy
    local ref=$1 sp=$2 np=$3 certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
    local out="" rc=0 choice
    local -a pull_opts=() env_args=(no_proxy="$np" NO_PROXY="$np")
    [ -n "$sp" ] && env_args=(http_proxy="$sp" https_proxy="$sp" "${env_args[@]}")
    for choice in "--hosts-dir $certs_dir" ""; do
        pull_opts=()
        if [ -n "$choice" ]; then
            read -r -a pull_opts <<< "$choice"
        fi
        rc=0
        out=$(env "${env_args[@]}" ctr -n k8s.io images pull "${pull_opts[@]}" "$ref" 2>&1) || rc=$?
        if [ "$rc" -eq 0 ] || ! printf '%s\n' "$out" | grep -qE 'unknown flag|flag provided but not defined'; then
            break
        fi
    done
    if [ "$rc" -ne 0 ]; then
        printf '%s\n' "$out" >&2
    fi
    return "$rc"
}

# 预拉 pause 并打上配置/kubeadm 会用到的名字（do_containerd_config 调用）。
# $1=pause_ref（config.toml/kubeadm 侧的完整引用）$2=pause_src（实际拉取的上游引用）
# 拉取由 ctr **客户端**出网（不吃 daemon 的 drop-in）——所以这里从 /etc/environment
# 现读代理注入 ctr 命令（会话变量可能是 apply 之前建立的旧快照，不可靠）。
# 拉取报错不能吞：预拉失败是 init/节点 NotReady 的常见根因，[warn] 里必须带出
# ctr 的真实报错；网络抖动自动重试 3 次，最终失败必须返回非零让批量步骤判失败。
prepull_pause_image() {
    local pause_ref="$1" pause_src="$2"
    command -v ctr >/dev/null 2>&1 || return 0
    [ -n "$pause_src" ] || return 0
    # ctr 是独立进程，拉取走它自己的环境：会话变量可能是旧快照（apply 之前建立的
    # GUI 长连接不会刷新），所以直接从 /etc/environment 现读现注入本条命令。
    # 旧版 do_runtime 有这一步（apt_proxy_url + export），0.1 重构时一度丢失，
    # 导致无直连机器首次配置 containerd 时 pause 预拉必失败
    local sys_proxy=""
    if [ -r "$ENV_PROXY_FILE" ]; then
        sys_proxy=$(grep -m1 -E '^https_proxy=' "$ENV_PROXY_FILE" || true)
        [ -n "$sys_proxy" ] || sys_proxy=$(grep -m1 -E '^http_proxy=' "$ENV_PROXY_FILE" || true)
        sys_proxy="${sys_proxy#*=}"
        sys_proxy="${sys_proxy%\"}"; sys_proxy="${sys_proxy#\"}"
        sys_proxy="${sys_proxy%\'}"; sys_proxy="${sys_proxy#\'}"
    fi
    # no_proxy 同理：基线（RFC1918 / .svc）+ 环境文件里的，pause 指向内网私服时才不会被送进代理
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local" sn=""
    if [ -r "$ENV_PROXY_FILE" ]; then
        sn=$(grep -m1 -E '^no_proxy=' "$ENV_PROXY_FILE" || true)
        sn=$(printf '%s' "${sn#*=}" | tr -d '"\047')
    fi
    [ -n "$sn" ] && np="$np,$sn"
    local pull_err="" pull_log="/tmp/setup-pause-pull-$$.log"
    if ! ctr -n k8s.io images inspect "$pause_src" >/dev/null 2>&1; then
        if [ -n "$sys_proxy" ]; then
            echo "[info] pause pull via proxy from $ENV_PROXY_FILE (ctr does not use the daemon's drop-in)"
            log_net "pause image pull" retry_run_to "$pull_log" "pause image pull" \
                ctr_pull_with_hosts "$pause_src" "$sys_proxy" "$np" || true
        else
            log_net "pause image pull" retry_run_to "$pull_log" "pause image pull" \
                ctr_pull_with_hosts "$pause_src" "" "$np" || true
        fi
        pull_err=$(cat "$pull_log" 2>/dev/null || true)
        rm -f "$pull_log"
    fi
    if ctr -n k8s.io images tag "$pause_src" "$pause_ref" 2>/dev/null; then
        [ "$pause_ref" != "$PAUSE_IMAGE" ] && \
            ctr -n k8s.io images tag "$pause_src" "$PAUSE_IMAGE" >/dev/null 2>&1 || true
        echo "[ok] pause pre-pulled and tagged: $pause_ref"
        return 0
    fi
    echo "[warn] pause pre-pull failed (tag $pause_ref); kubelet may fail to start control-plane pods" >&2
    if [ -n "$pull_err" ]; then
        printf '%s\n' "$pull_err" | tail -n 3 | sed 's/^/    /' >&2
    fi
    echo "       the pull runs in the ctr client (not the containerd daemon); its proxy comes" >&2
    echo "       from $ENV_PROXY_FILE - written by 'proxy apply'. Check that file and the proxy" >&2
    echo "       service, then re-run containerd-config, or pull manually:" >&2
    echo "         ctr -n k8s.io images pull $pause_src" >&2
    return 1
}

# ---------- 节点准备公共函数（init 与 node-prep 共用） ----------

# /etc/hosts 是否已有映射：wip="*" 匹配任意非 127.0.0.1/::1 的 IP；
# 否则要求首字段精确等于 wip。路径可用 HOSTS_FILE 覆盖（测试用）
hosts_has_mapping() {
    local wip="$1" hostname="$2" hosts_file="${3:-${HOSTS_FILE:-/etc/hosts}}"
    [ -f "$hosts_file" ] || return 1
    awk -v wip="$wip" -v wh="$hostname" '
        /^[[:space:]]*#/ { next }
        { sub(/#.*/, "")
          if ($1 == "127.0.0.1" || $1 == "::1") next
          if (wip == "*" || $1 == wip)
              for (i = 2; i <= NF; i++) if ($i == wh) found = 1 }
        END { exit(found ? 0 : 1) }
    ' "$hosts_file"
}

# 幂等补本机 /etc/hosts 自解析：已有指向该主机名的非 localhost 行就不动
# （尊重用户/前面步骤手工写的 IP 映射）；Fedora/云镜像常只有 localhost 行，
# 改名后本机解析不到自己，kubeadm/kubelet 会告警甚至异常。
ensure_self_hosts_entry() {
    local hostname="$1" ip="" hosts_file="${HOSTS_FILE:-/etc/hosts}"
    [ -n "$hostname" ] && [ "$hostname" != "localhost" ] || return 0
    [ -f "$hosts_file" ] || return 0
    if hosts_has_mapping "*" "$hostname" "$hosts_file"; then
        return 0
    fi
    # 本机主 IP 取默认路由 src；无路由（如未完成静态 IP 配置）时退回 127.0.1.1
    if command -v ip >/dev/null 2>&1; then
        ip=$(ip -4 -o route get 1.1.1.1 2>/dev/null \
            | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i+1); exit } }') || true
    fi
    [ -n "$ip" ] || ip="127.0.1.1"
    printf '%s %s\n' "$ip" "$hostname" >> "$hosts_file"
    echo "[ok] /etc/hosts self-resolution added: $ip $hostname"
}

# ---------- hosts-add: 批量写入集群节点 /etc/hosts 解析 ----------
# 用法: hosts-add 'IP1 host1' 'IP2 host2' ... 或传一整段多行文本
# （每行一条 'IP 主机名 [别名...]'；GUI 的文本参数会整体 shell_quote 成一个参数）
# 幂等：同名旧行（含 127.0.1.1）移除后按新映射重写，localhost 行与其它条目不动
do_hosts_add() {
    need_root
    local hosts_file="${HOSTS_FILE:-/etc/hosts}"
    [ -f "$hosts_file" ] || : > "$hosts_file"
    local -a pairs=()
    local arg line ip h seen=" " f
    for arg in "$@"; do
        while IFS= read -r line; do
            [ -n "${line//[[:space:]]/}" ] || continue
            read -r -a f <<< "$line"
            [ "${#f[@]}" -ge 2 ] || die "hosts-add: expected 'IP HOSTNAME', got: '$line'"
            ip="${f[0]}"
            [[ "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || die "hosts-add: invalid IP '$ip'"
            for h in "${f[@]:1}"; do
                [[ "$h" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
                    || die "hosts-add: invalid hostname '$h'"
                case " $seen " in *" $ip $h "*) continue ;; esac
                seen+="$ip $h "
                pairs+=("$ip $h")
            done
        done <<< "$arg"
    done
    [ "${#pairs[@]}" -gt 0 ] || die "hosts-add: no entries given"
    local managed="" pair
    for pair in "${pairs[@]}"; do
        managed+="${pair#* }"$'\n'
    done
    local bak="$hosts_file.k8s-bak" tmp
    cp -a "$hosts_file" "$bak"
    tmp=$(mktemp)
    MANAGED="$managed" awk '
        BEGIN { n = split(ENVIRON["MANAGED"], names, "\n"); for (i = 1; i <= n; i++) if (names[i] != "") want[names[i]] = 1 }
        /^[[:space:]]*#/ { print; next }
        {
            line = $0; sub(/#.*/, "", line)
            nf = split(line, fields, /[[:space:]]+/)
            drop = 0
            if (nf >= 2 && fields[1] != "127.0.0.1" && fields[1] != "::1") {
                for (i = 2; i <= nf; i++) if (want[fields[i]]) { drop = 1; break }
            }
            if (!drop) print $0
        }
    ' "$hosts_file" > "$tmp"
    local added=0
    for pair in "${pairs[@]}"; do
        ip="${pair%% *}"; h="${pair#* }"
        if hosts_has_mapping "$ip" "$h" "$tmp"; then
            continue
        fi
        printf '%s\n' "$pair" >> "$tmp"
        added=$((added + 1))
    done
    cat "$tmp" > "$hosts_file"
    rm -f "$tmp"
    echo "[ok] /etc/hosts synced (${#pairs[@]} mappings, $added added; backup: $bak)"
}

# 节点名即 k8s Node 名：云镜像默认主机名全一样，第二个 worker join 会撞 Node 对象；
# k8s-ops.sh drain/uncordon 也按 Node 名操作。幂等：已同名则跳过。
# hostnamectl 在 SSH+sudo / 精简镜像 / 容器里可能因为缺 systemd-hostnamed 或 D-Bus
# 失败，回退写 /etc/hostname + hostname，并校验实际生效，防止静默留下 localhost。
set_hostname() {
    local hostname="$1" hn_err=""
    [ -n "$hostname" ] || return 0
    [[ "$hostname" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
        || die "hostname must be a lowercase DNS name (letters/digits/dots/hyphens): '$hostname'"
    if [ "$(hostname)" = "$hostname" ]; then
        echo "hostname already '$hostname', unchanged"
    else
        if ! { hn_err=$(hostnamectl set-hostname "$hostname" 2>&1) \
            && [ "$(hostname)" = "$hostname" ]; }; then
            if [ -n "$hn_err" ]; then
                echo "[warn] hostnamectl: $hn_err" >&2
            fi
            echo "[warn] hostnamectl did not apply '$hostname'; falling back to /etc/hostname + hostname" >&2
            printf '%s\n' "$hostname" > "${HOSTNAME_FILE:-/etc/hostname}"
            hostname "$hostname"
        fi
        [ "$(hostname)" = "$hostname" ] \
            || die "failed to set hostname to '$hostname' (hostnamectl and /etc/hostname fallback both failed)"
        echo "[ok] hostname set to '$hostname' (this becomes the k8s Node name)"
    fi
    ensure_self_hosts_entry "$hostname"
}

# ---------- node-prep: worker/次节点前置（hostname + swap），控制面由 init 覆盖 ----------
do_node_prep() {
    need_root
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

# 把 /opt/cni/bin 的插件镜像到 containerd CRI 生效的 cni.bin_dir。
# 两者不是一回事：kubelet/CNI 约定在 /opt/cni/bin，但 CRI 插件路径由 config.toml
# 的 bin_dir 决定——发行版自带配置常指向别处（Fedora 包默认 /usr/libexec/cni）。
# cni_binaries 只保证 /opt/cni/bin 时，CRI 照样找不到插件：所有非 hostNetwork Pod
# 卡 ContainerCreating，报 failed to find plugin "flannel" in path [/usr/libexec/cni/]
# （f2/f3 实测）。往已配置目录加文件不需要重启 containerd，kubelet 下次建 sandbox
# 即生效；bin_dir 未配置（containerd 上游默认就是 /opt/cni/bin）或与目标一致时不动作。
mirror_cni_to_bin_dir() {
    local conf="${CONTAINERD_CONFIG:-/etc/containerd/config.toml}"
    [ -f "$conf" ] || return 0
    local dir
    # awk 全量读入（exit 保证无 SIGPIPE）且恒退出 0，无匹配时 dir 为空即可，不必吞错；
    # 只取 bin_dir 行第一个引号串的内层（路径可能含空格，不能按词切）
    dir=$(awk '/bin_dir[ \t]*=/ && match($0, /"[^"]+"/) { print substr($0, RSTART+1, RLENGTH-2); exit }' "$conf")
    [ -n "$dir" ] || return 0
    local target="${CNI_BIN_DIR:-/opt/cni/bin}"
    if [ "$dir" = "$target" ]; then return 0; fi
    if [ -e "$dir/loopback" ]; then return 0; fi
    mkdir -p "$dir"
    local f
    for f in "$target"/*; do
        if [ -e "$f" ]; then
            cp -a "$f" "$dir/"
        fi
    done
    if [ -e "$dir/loopback" ]; then
        echo "[ok] cni binaries mirrored -> $dir (containerd CRI bin_dir)"
    else
        echo "[warn] cni bin_dir $dir has no plugins (source $target empty?)"
    fi
    return 0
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

# ---------- 安全基线（S1）：apiserver 审计日志 / kubelet readOnlyPort=0 ----------
# 与 scripts/k8s-ops.sh 的 harden 动作同口径（单文件分发，各带一份）：
#   * 审计策略写到 /etc/kubernetes/audit/audit-policy.yaml（已存在不覆盖，尊重自定义）
#   * kube-apiserver 静态 Pod 清单补 --audit-log-* / --audit-policy-file，
#     并挂 hostPath /etc/kubernetes/audit 与 /var/log/kubernetes。改之前备份、原地覆写保留权限；
#     改完等 kubelet 重建的 apiserver 恢复应答，起不回来就放回备份——一次加固不能把控制面打停
#   * kubelet config.yaml 显式写 readOnlyPort: 0（改了才重启 kubelet）
#   * 不动 --anonymous-auth：kubelet 对 apiserver 的启动/存活/就绪探针都不带凭据，关掉匿名访问后
#     探针拿到 401，kubelet 会反复杀 apiserver（2027-01-01 真机踩到，Event 原文
#     "Startup probe failed: … statuscode: 401" / "failed startup probe, will be restarted"；
#     kubeadm #3174 同一个问题）。匿名用户默认只能读健康检查和 /version（RBAC
#     system:public-info-viewer），暴露面本来就小，不值得拿控制面的命去换。
ensure_k8s_audit_policy() {
    local etc="${K8S_ETC_DIR:-/etc/kubernetes}"
    local dir="$etc/audit" f="$etc/audit/audit-policy.yaml"
    mkdir -p "$dir"
    if [ -s "$f" ]; then
        echo "[ok] audit policy exists: $f"
        return 0
    fi
    cat > "$f" <<'EOF'
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages:
- RequestReceived
rules:
- level: Metadata
EOF
    K8S_HARDEN_CHANGED=1
    echo "[ok] wrote audit policy: $f"
    return 0
}

patch_kube_apiserver_manifest() { # $1=manifest（默认 ${K8S_ETC_DIR:-/etc/kubernetes}/manifests/kube-apiserver.yaml）
    local m="${1:-${K8S_ETC_DIR:-/etc/kubernetes}/manifests/kube-apiserver.yaml}"
    K8S_APISERVER_PATCHED=0
    if [ ! -f "$m" ]; then
        echo "[warn] kube-apiserver manifest not found: $m (skip apiserver hardening)" >&2
        return 1
    fi
    local tmp="$m.tmp.$$" bdir="${K8S_MANIFEST_BACKUP_DIR:-/var/backups/kubernetes-manifests}"
    if ! awk '
        { line[NR] = $0 }
        END {
            n = NR
            if (n == 0) { print "[warn] empty kube-apiserver manifest" > "/dev/stderr"; exit 1 }
            mount_start = 0; vol_start = 0; anchor = 0; all = ""
            for (i = 1; i <= n; i++) {
                l = line[i]
                all = all "\n" l
                if (l ~ /^[[:space:]]*- kube-apiserver[[:space:]]*$/) anchor = i
                if (l ~ /^[[:space:]]*volumeMounts:[[:space:]]*$/) mount_start = i
                if (l ~ /^[[:space:]]*volumes:[[:space:]]*$/) vol_start = i
            }
            if (anchor == 0) {
                print "[warn] command anchor (- kube-apiserver) not found in manifest" > "/dev/stderr"
                exit 1
            }
            # 已有的 volumeMounts / volumes 条目（按 section 识别，避免误判）
            sec = ""; sec_ind = 0
            for (i = 1; i <= n; i++) {
                l = line[i]
                if (i == mount_start) { sub(/[^[:space:]].*/, "", l); sec = "mount"; sec_ind = length(l); continue }
                if (i == vol_start) { sub(/[^[:space:]].*/, "", l); sec = "vol"; sec_ind = length(l); continue }
                if (sec == "") continue
                match(l, /^[[:space:]]*/); ind = RLENGTH
                if (l ~ /^[[:space:]]*[A-Za-z_][A-Za-z0-9_-]*:/ && ind <= sec_ind) { sec = ""; continue }
                if (sec == "mount") {
                    if (l ~ /name:[[:space:]]*audit-policy([[:space:]]|$)/) have_mp = 1
                    if (l ~ /name:[[:space:]]*audit-logs([[:space:]]|$)/) have_ml = 1
                } else {
                    if (l ~ /name:[[:space:]]*audit-policy([[:space:]]|$)/) have_vp = 1
                    if (l ~ /name:[[:space:]]*audit-logs([[:space:]]|$)/) have_vl = 1
                }
            }
            if ((!have_mp || !have_vp) && mount_start == 0) {
                print "[warn] manifest has no volumeMounts: section for the audit policy" > "/dev/stderr"
                exit 1
            }
            if ((!have_ml || !have_vl) && vol_start == 0) {
                print "[warn] manifest has no volumes: section for the audit log" > "/dev/stderr"
                exit 1
            }
            key[1] = "--audit-log-path=";           val[1] = "--audit-log-path=/var/log/kubernetes/audit.log"
            key[2] = "--audit-log-maxage=";         val[2] = "--audit-log-maxage=30"
            key[3] = "--audit-log-maxbackup=";      val[3] = "--audit-log-maxbackup=10"
            key[4] = "--audit-log-maxsize=";        val[4] = "--audit-log-maxsize=100"
            key[5] = "--audit-policy-file=";        val[5] = "--audit-policy-file=/etc/kubernetes/audit/audit-policy.yaml"
            nm = 0
            for (k = 1; k <= 5; k++) if (index(all, key[k]) == 0) missing[++nm] = val[k]
            for (i = 1; i <= n; i++) {
                l = line[i]
                print l
                if (i == anchor) {
                    sub(/[^[:space:]].*/, "", l); ind = l
                    for (k = 1; k <= nm; k++) print ind "- " missing[k]
                }
                if (i == mount_start && (!have_mp || !have_ml)) {
                    sub(/[^[:space:]].*/, "", l); ind = l
                    if (!have_mp) {
                        print ind "- mountPath: /etc/kubernetes/audit"
                        print ind "  name: audit-policy"
                        print ind "  readOnly: true"
                    }
                    if (!have_ml) {
                        print ind "- mountPath: /var/log/kubernetes"
                        print ind "  name: audit-logs"
                    }
                }
                if (i == vol_start && (!have_vp || !have_vl)) {
                    sub(/[^[:space:]].*/, "", l); ind = l
                    if (!have_vp) {
                        print ind "- hostPath:"
                        print ind "    path: /etc/kubernetes/audit"
                        print ind "    type: DirectoryOrCreate"
                        print ind "  name: audit-policy"
                    }
                    if (!have_vl) {
                        print ind "- hostPath:"
                        print ind "    path: /var/log/kubernetes"
                        print ind "    type: DirectoryOrCreate"
                        print ind "  name: audit-logs"
                    }
                }
            }
        }
    ' "$m" > "$tmp"; then
        rm -f "$tmp"
        echo "[warn] failed to patch kube-apiserver manifest: $m" >&2
        return 1
    fi
    # 不用 cmp（最小镜像可能没装 diffutils）：两边按字符串比，$(…) 天然去掉尾部换行
    if [ "$(cat "$tmp")" = "$(cat "$m")" ]; then
        rm -f "$tmp"
        echo "[ok] kube-apiserver hardening already in place"
        return 0
    fi
    # 备份放在 manifests 目录之外（kubelet 只认 .yaml/.yml/.json，但没必要让它看见）；备不了就不动清单
    if ! mkdir -p "$bdir"; then
        rm -f "$tmp"
        echo "[warn] cannot create backup dir $bdir - kube-apiserver manifest left untouched" >&2
        return 1
    fi
    K8S_APISERVER_BACKUP="$bdir/kube-apiserver-$(date +%Y%m%d-%H%M%S).yaml"
    if ! cp -p "$m" "$K8S_APISERVER_BACKUP"; then
        rm -f "$tmp"
        echo "[warn] cannot back up $m - kube-apiserver manifest left untouched" >&2
        return 1
    fi
    # 原地覆写而不是 mv：保留清单的属主/权限/SELinux 上下文（kubeadm 写的是 root 600）
    cat "$tmp" > "$m"
    rm -f "$tmp"
    K8S_APISERVER_PATCHED=1
    K8S_HARDEN_CHANGED=1
    echo "[ok] hardened kube-apiserver manifest: $m (backup: $K8S_APISERVER_BACKUP)"
    return 0
}

# 由 apply_k8s_hardening 经 log_cmd 调用：起止/耗时/心跳记一次，超时只 [warn] 一次（别把探针逐次包起来，
# 等 150s 会刷出 50 行 warn）。清单变更后等 kubelet 重建 apiserver 并恢复应答；上限 K8S_HARDEN_WAIT（默认 150s）
wait_k8s_apiserver_back() {
    local wait="${K8S_HARDEN_WAIT:-150}" settle="${K8S_HARDEN_SETTLE:-25}" t=0 next=30 code
    case "$wait" in ''|*[!0-9]*) wait=150 ;; esac
    case "$settle" in ''|*[!0-9]*) settle=25 ;; esac
    # K8S_HARDEN_WAIT=0：不等待也不校验（bats 套件用；真机上别关，改坏了清单要靠这里回滚）
    [ "$wait" -gt 0 ] || return 0
    if [ -z "$(command -v curl)" ]; then
        echo "[info] curl not found - skipping the kube-apiserver readiness check"
        return 0
    fi
    # 刚改完清单时旧容器还在应答：先给 kubelet 一点时间动手，再开始等「回来」
    sleep "$settle"
    while [ "$t" -lt "$wait" ]; do
        # 探针不带凭据：任何 HTTP 应答都算 apiserver 活着（200/401/403），000 或 curl 失败才是没起来。
        # stderr 不并进 code：curl 的告警混进来会让「非空且不是 000」被当成活着
        code=$(curl -sk -o /dev/null -m 5 -w '%{http_code}' --noproxy '*' \
            "https://127.0.0.1:${K8S_APISERVER_PORT:-6443}/readyz") || code=""
        if [ -n "$code" ] && [ "$code" != "000" ]; then
            echo "[ok] kube-apiserver is back on port ${K8S_APISERVER_PORT:-6443} (${t}s)"
            return 0
        fi
        sleep 3
        t=$((t + 3))
        if [ "$t" -ge "$next" ]; then
            echo "[info] still waiting for kube-apiserver (${t}s/${wait}s)"
            next=$((next + 30))
        fi
    done
    return 1
}

ensure_kubelet_readonly_port() {
    local cfg="${KUBELET_CONFIG:-/var/lib/kubelet/config.yaml}"
    KUBELET_READONLY_CHANGED=0
    if [ ! -f "$cfg" ]; then
        echo "[warn] kubelet config not found: $cfg (skip readOnlyPort hardening)" >&2
        return 1
    fi
    if grep -qE '^[[:space:]]*readOnlyPort:[[:space:]]*0[[:space:]]*$' "$cfg"; then
        echo "[ok] kubelet readOnlyPort=0 already set"
        return 0
    fi
    if grep -qE '^[[:space:]]*readOnlyPort:' "$cfg"; then
        sed -i -E 's/^([[:space:]]*)readOnlyPort:.*/\1readOnlyPort: 0/' "$cfg"
    else
        printf '\nreadOnlyPort: 0\n' >> "$cfg"
    fi
    KUBELET_READONLY_CHANGED=1
    K8S_HARDEN_CHANGED=1
    echo "[ok] kubelet readOnlyPort=0 written to $cfg"
    return 0
}

apply_k8s_hardening() {
    local k8s_etc="${K8S_ETC_DIR:-/etc/kubernetes}" rc=0 m
    K8S_HARDEN_CHANGED=0
    K8S_APISERVER_PATCHED=0
    ensure_k8s_audit_policy || rc=1
    m="$k8s_etc/manifests/kube-apiserver.yaml"
    if patch_kube_apiserver_manifest "$m"; then
        if [ "${K8S_APISERVER_PATCHED:-0}" = "1" ] \
            && ! log_cmd "wait for kube-apiserver after the manifest change" wait_k8s_apiserver_back; then
            echo "[ERROR] kube-apiserver did not answer within ${K8S_HARDEN_WAIT:-150}s after the manifest change" >&2
            if [ -n "${K8S_APISERVER_BACKUP:-}" ] && [ -f "${K8S_APISERVER_BACKUP:-}" ]; then
                cat "$K8S_APISERVER_BACKUP" > "$m"
                echo "[info] restored the previous kube-apiserver manifest from $K8S_APISERVER_BACKUP" >&2
            fi
            rc=1
        fi
    else
        rc=1
    fi
    if ensure_kubelet_readonly_port; then
        if [ "${KUBELET_READONLY_CHANGED:-0}" = "1" ]; then
            local swaps="${KUBELET_SWAPS_FILE:-/proc/swaps}" swap_on=0
            if [ -r "$swaps" ] && [ "$(awk 'NR > 1 && $1 != "" { c++ } END { print c+0 }' "$swaps")" -gt 0 ] \
                && ! grep -qE '^[[:space:]]*failSwapOn:[[:space:]]*false' "${KUBELET_CONFIG:-/var/lib/kubelet/config.yaml}"; then
                swap_on=1
            fi
            if [ "$swap_on" = "1" ]; then
                # 重启注定失败（kubelet 拒绝 swap on）：保留旧进程，提示手工先关 swap 再重启
                echo "[warn] kubelet config updated but NOT restarted: swap is on (kubelet would fail to start); run 'swapoff -a' then 'systemctl restart kubelet'" >&2
                rc=1
            else
                log_try "restart kubelet (readOnlyPort=0)" systemctl restart kubelet
                if ! systemctl is-active --quiet kubelet; then
                    echo "[warn] kubelet did not come back after restart (journalctl -u kubelet)" >&2
                    rc=1
                fi
            fi
        fi
    else
        rc=1
    fi
    return "$rc"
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
        # awk 读完全部输入再 END 输出（提前 exit 会让 crictl 收 SIGPIPE 141，pipefail 下中止脚本）
        cid=$(crictl ps -a 2>/dev/null | awk -v p="$pod" '$0 ~ p && !found { print $1; found = 1 }') || true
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
    # 控制面容器集体消失且容器日志为空时，优先怀疑低内存机器被 OOM Killer 清场；
    # dmesg 受限（kernel.dmesg_restrict/无输出）时用 journalctl -k 兜底，
    # 两边都干净就明说"不是内存压力"，排查时少一条弯路。
    echo "--- kernel OOM check ---" >&2
    local oom_out=""
    oom_out=$(dmesg -T 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -n 5) || true
    if [ -z "$oom_out" ]; then
        oom_out=$(journalctl -k --no-pager -n 200 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -n 5) || true
    fi
    if [ -n "$oom_out" ]; then
        printf '%s\n' "$oom_out" >&2
    else
        echo "(no OOM records - static pods did not die from memory pressure)" >&2
    fi
}

# ---------- precheck: init 前的只读环境预检 ----------
# 不改配置/不写文件/不装包；把镜像仓库、CRI、本地 pause、代理 drop-in 等
# 环境问题在 kubeadm init 之前暴露出来，失败时明确“这是环境问题而非脚本问题”。
# 返回 0 = 无阻塞项（可有 [warn]），1 = 有 [fail] 阻塞项。

# 探测已有控制面是否真的可用（只读、限时、绕过代理）:
# 有 admin.conf 且 apiserver /readyz 可响应 → 视为已初始化完成的正常集群；
# 只有残留文件但探测失败 → 视为半途/失效状态，才提示 reset。
cluster_ready_probe() { # $1=kubeconfig 路径
    local kc=$1
    [ -r "$kc" ] || return 1
    command -v kubectl >/dev/null 2>&1 || return 1
    if command -v timeout >/dev/null 2>&1; then
        NO_PROXY='*' no_proxy='*' timeout 6 \
            kubectl --kubeconfig "$kc" --request-timeout=3s get --raw=/readyz >/dev/null 2>&1
    else
        NO_PROXY='*' no_proxy='*' \
            kubectl --kubeconfig "$kc" --request-timeout=3s get --raw=/readyz >/dev/null 2>&1
    fi
}

do_precheck() {
    need_root
    local fails=0 warns=0 proxy="" cfg="" dropin=""
    local sandbox_ref="" imgs="" present=0 img rel name tag full url mcode
    local hdrs code auth realm service tj mtok attempt
    local img_ok=0 img_fail=0 swap_out="" free_mb="" ntp="" se="" ipfwd=""
    local repo_host repo_path pause_repo pause_tag k8s_etc cri_out

    echo "== Environment precheck (setup script v$VERSION, READ-ONLY) =="
    echo "Nothing is changed by this step. [fail] items are environment/network/registry problems, not a script bug."

    precheck_load_proxy || true
    log_env_proxy "precheck"
    proxy="${PRECHECK_PROXY:-}"
    if [ -n "$proxy" ]; then
        export http_proxy="$proxy" https_proxy="$proxy"
        echo "[ok] download proxy from system config: $proxy"
    else
        echo "[info] no system download proxy configured (using ambient environment)"
    fi

    if command -v kubeadm >/dev/null 2>&1; then
        echo "[ok] kubeadm present ($(kubeadm version -o short 2>/dev/null || true))"
    else
        echo "[fail] kubeadm not found (run the k8s install step first)"
        fails=$((fails + 1))
    fi
    if command -v kubectl >/dev/null 2>&1; then
        echo "[ok] kubectl present"
    else
        echo "[fail] kubectl not found (run the k8s install step first)"
        fails=$((fails + 1))
    fi

    if ! command -v containerd >/dev/null 2>&1; then
        echo "[fail] containerd not found (run the containerd-install step first)"
        fails=$((fails + 1))
    elif ! containerd_version_ok; then
        echo "[fail] containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC; run containerd-install step)"
        fails=$((fails + 1))
    else
        echo "[ok] containerd $(containerd_version) ($CONTAINERD_REQ_DESC)"
        [ -n "${CONTAINERD_EOL_WARN:-}" ] && echo "[warn] $CONTAINERD_EOL_WARN"
        if cri_out=$(verify_containerd_cri 2>&1); then
            echo "[ok] containerd CRI runtime active"
        else
            echo "[fail] containerd CRI runtime not usable (run containerd-config step; check journalctl -u containerd)"
            printf '%s\n' "$cri_out" | tail -n 6 | sed 's/^/    /'
            fails=$((fails + 1))
        fi
    fi

    if command -v swapon >/dev/null 2>&1; then
        swap_out=$(LC_ALL=C swapon --show 2>/dev/null || true)
        if [ -n "$swap_out" ]; then
            echo "[warn] swap is ON - keep --disable-swap selected for init (or run node-prep --disable-swap)"
            warns=$((warns + 1))
        else
            echo "[ok] swap is OFF"
        fi
    else
        echo "[warn] swapon not available; cannot check swap state"
        warns=$((warns + 1))
    fi

    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        echo "[warn] firewalld is active - RHEL family needs --disable-firewall (or open required ports)"
        warns=$((warns + 1))
    else
        echo "[ok] firewalld not active"
    fi
    if command -v getenforce >/dev/null 2>&1; then
        se=$(getenforce 2>/dev/null || true)
        if [ "$se" = "Enforcing" ]; then
            echo "[warn] SELinux is Enforcing - RHEL family needs --selinux-permissive (or a suitable policy)"
            warns=$((warns + 1))
        else
            echo "[ok] SELinux: ${se:-unknown}"
        fi
    fi

    k8s_etc="${K8S_ETC_DIR:-/etc/kubernetes}"
    if [ -e "$k8s_etc/admin.conf" ] || [ -e "$k8s_etc/manifests/kube-apiserver.yaml" ]; then
        if cluster_ready_probe "$k8s_etc/admin.conf"; then
            echo "[info] existing active cluster in $k8s_etc (control plane reachable; init already done - skip init, or run reset -y only if you intend to destroy and re-init)"
        else
            echo "[fail] previous cluster state found in $k8s_etc but control plane is unreachable (run reset -y before re-init)"
            fails=$((fails + 1))
        fi
    else
        echo "[ok] no existing control-plane state in $k8s_etc"
    fi

    if command -v sysctl >/dev/null 2>&1; then
        ipfwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)
        if [ "$ipfwd" = "1" ]; then
            echo "[ok] net.ipv4.ip_forward = 1"
        else
            echo "[warn] net.ipv4.ip_forward=${ipfwd:-unknown} (init applies kernel sysctl before kubeadm)"
            warns=$((warns + 1))
        fi
    fi
    if command -v timedatectl >/dev/null 2>&1; then
        ntp=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
        if [ "$ntp" = "yes" ]; then
            echo "[ok] system clock synchronized (NTP)"
        else
            echo "[warn] system clock not reported synchronized (check chrony/timesyncd)"
            warns=$((warns + 1))
        fi
    fi

    cfg="${CONTAINERD_CONFIG:-/etc/containerd/config.toml}"
    dropin="${CONTAINERD_PROXY_DROPIN:-/etc/systemd/system/containerd.service.d/proxy.conf}"
    if [ -n "$proxy" ]; then
        if [ -r "$dropin" ] && grep -q 'EnvironmentFile' "$dropin" 2>/dev/null; then
            echo "[ok] containerd proxy drop-in present: $dropin"
        else
            echo "[warn] system proxy configured but containerd proxy drop-in missing ($dropin; run 'proxy containerd' action only if CRI needs outbound internet)"
            warns=$((warns + 1))
        fi
    fi

    if [ ! -r "$cfg" ]; then
        echo "[fail] containerd config not readable: $cfg (run containerd-config step first)"
        fails=$((fails + 1))
    else
        sandbox_ref=$(awk -v sq="'" '
            function clean(s) {
                sub(/^[[:space:]]*[^=]*=[[:space:]]*/, "", s)
                gsub("\"", "", s)
                gsub(sq, "", s)
                sub(/[[:space:]]*(#.*)?$/, "", s)
                return s
            }
            /^[[:space:]]*(sandbox_image|sandbox)[[:space:]]*=/ { print clean($0); exit }
        ' "$cfg")
        if [ -z "$sandbox_ref" ]; then
            echo "[warn] sandbox image not found in $cfg (using $PAUSE_IMAGE)"
            sandbox_ref="$PAUSE_IMAGE"
            warns=$((warns + 1))
        fi
        echo "[info] containerd sandbox = $sandbox_ref"

        if command -v ctr >/dev/null 2>&1; then
            imgs=$(ctr -n k8s.io images ls -q 2>/dev/null || true)
        fi
        if [ -n "$imgs" ] && awk -v r="$sandbox_ref" '$0 == r { f = 1 } END { exit(f ? 0 : 1) }' <<< "$imgs"; then
            present=1
        fi
        if [ "$present" -eq 0 ] && command -v crictl >/dev/null 2>&1; then
            pause_repo="${sandbox_ref%:*}"
            pause_tag="${sandbox_ref##*:}"
            if crictl images 2>/dev/null | awk -v r="$pause_repo" -v t="$pause_tag" '$1 == r && $2 == t { f = 1 } END { exit(f ? 0 : 1) }'; then
                present=1
            fi
        fi
        if [ "$present" -eq 1 ]; then
            echo "[ok] pause image present locally: $sandbox_ref"
        else
            echo "[fail] pause image not present locally: $sandbox_ref (run containerd-config step to pre-pull/tag it; kubelet cannot create sandboxes)"
            fails=$((fails + 1))
        fi

        certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
        if ! awk -v sq="'" '
            /^[[:space:]]*\[/ { in_reg = ($0 ~ /^[[:space:]]*\[.*\.registry\][[:space:]]*$/) }
            in_reg && /^[[:space:]]*config_path[[:space:]]*=/ {
                line = $0
                sub(/^[^=]*=[[:space:]]*/, "", line)
                sub(/[[:space:]]*(#.*)?$/, "", line)
                gsub(/"/, "", line)
                gsub(sq, "", line)
                if (line != "") ok = 1
            }
            END { exit(ok ? 0 : 1) }
        ' "$cfg"; then
            echo "[fail] containerd config_path not enabled (certs.d/*/hosts.toml would not work; run containerd-config step)"
            fails=$((fails + 1))
        elif [ -f "$certs_dir/docker.io/hosts.toml" ] && grep -q '^\[host\.' "$certs_dir/docker.io/hosts.toml"; then
            echo "[ok] docker.io mirror configured in $certs_dir/docker.io/hosts.toml"
        else
            echo "[fail] no docker.io mirror in $certs_dir/docker.io/hosts.toml (run k8s-registry-accelerator / 设置公共加速器 first; flannel/smoke nginx/busybox cannot pull)"
            fails=$((fails + 1))
        fi
    fi

    repo_host="${IMAGE_REPO%%/*}"
    if [ "$repo_host" = "$IMAGE_REPO" ]; then repo_path=""; else repo_path="${IMAGE_REPO#*/}"; fi
    hdrs=$(curl -sS -D - -o /dev/null --connect-timeout 4 --max-time 8 "https://${repo_host}/v2/" 2>/dev/null || true)
    code=$(printf '%s\n' "$hdrs" | awk 'toupper($1) ~ /^HTTP\// { c = $2 } END { print c }')
    case "$code" in
        200|401)
            echo "[ok] registry reachable: https://${repo_host}/v2/ (HTTP $code)"
            auth=$(printf '%s\n' "$hdrs" | tr -d '\r' | awk 'tolower($1) == "www-authenticate:" { sub(/^[^:]*:[[:space:]]*/, ""); print }')
            realm=""
            service=""
            case "$auth" in
                *[Bb][Ee][Aa][Rr][Ee][Rr]*)
                    realm=$(printf '%s' "$auth" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')
                    service=$(printf '%s' "$auth" | sed -n 's/.*service="\([^"]*\)".*/\1/p')
                    ;;
            esac
            if command -v kubeadm >/dev/null 2>&1; then
                imgs=$(kubeadm config images list --image-repository "$IMAGE_REPO" 2>/dev/null || true)
                if [ -z "$imgs" ]; then
                    echo "[warn] cannot list kubeadm images (kubeadm config images list returned empty)"
                    warns=$((warns + 1))
                else
                    img_ok=0
                    img_fail=0
                    while IFS= read -r img; do
                        case "$img" in
                            "$IMAGE_REPO"/*) ;;
                            *) continue ;;
                        esac
                        rel="${img#"$IMAGE_REPO"/}"
                        name="${rel%:*}"
                        tag="${rel##*:}"
                        if [ "$name" = "$rel" ] || [ -z "$name" ] || [ -z "$tag" ]; then
                            continue
                        fi
                        full="${repo_path:+$repo_path/}$name"
                        url="https://${repo_host}/v2/${full}/manifests/${tag}"
                        # 首次失败常是瞬态抖动：代理握手慢 → token 抓取超时 → 裸请求必 401，
                        # 被误判成「镜像不可用」（现场：7 张里 1 张 401，重跑就好）。
                        # 除 404（镜像确实不存在）外都重取 token 再试一次；
                        # token 没拿到时不裸请求——registry 对无鉴权请求必回 401，纯属噪音。
                        mcode=""
                        attempt=0
                        while :; do
                            mtok=""
                            if [ -n "$realm" ] && [ -n "$service" ]; then
                                tj=$(curl -sS --connect-timeout 3 --max-time 6 \
                                    "${realm}?service=${service}&scope=repository:${full}:pull" 2>/dev/null || true)
                                mtok=$(printf '%s' "$tj" | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
                                [ -n "$mtok" ] || mtok=$(printf '%s' "$tj" | sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
                            fi
                            if [ -n "$mtok" ]; then
                                mcode=$(curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $mtok" \
                                    --connect-timeout 3 --max-time 6 "$url" 2>/dev/null || true)
                            elif [ -n "$realm" ] && [ -n "$service" ]; then
                                mcode=""
                            else
                                mcode=$(curl -sS -o /dev/null -w '%{http_code}' \
                                    --connect-timeout 3 --max-time 6 "$url" 2>/dev/null || true)
                            fi
                            case "$mcode" in
                                200|206|301|302|307) break ;;
                                404) break ;;
                                *) ;;    # 401/000/5xx/空(token 没拿到)：视为瞬态，重试
                            esac
                            if [ "$attempt" -ge 1 ]; then break; fi
                            attempt=$((attempt + 1))
                            echo "[info] $img: first check failed (${mcode:-token fetch failed}), retrying once"
                            sleep 1
                        done
                        case "$mcode" in
                            200|206|301|302|307)
                                img_ok=$((img_ok + 1))
                                ;;
                            *)
                                if [ -z "$mcode" ]; then
                                    echo "[fail] registry image unavailable: $img (bearer token fetch failed after retry; transient proxy/registry issue - re-run precheck)"
                                elif [ "$mcode" = 401 ]; then
                                    echo "[fail] registry image unavailable: $img (manifest HTTP 401 even with a fresh token; registry/auth issue - re-run precheck)"
                                else
                                    echo "[fail] registry image unavailable: $img (manifest HTTP $mcode)"
                                fi
                                img_fail=$((img_fail + 1))
                                ;;
                        esac
                    done <<< "$imgs"
                    if [ "$img_fail" -gt 0 ]; then
                        fails=$((fails + img_fail))
                        echo "[fail] $img_fail of $((img_ok + img_fail)) kubeadm images unreachable at $IMAGE_REPO (registry/proxy issue, not a script bug; retry later or fix proxy)"
                    elif [ "$img_ok" -gt 0 ]; then
                        echo "[ok] all $img_ok kubeadm images reachable at $IMAGE_REPO"
                    else
                        echo "[warn] kubeadm image list had no $IMAGE_REPO entries; skipped image manifest check"
                        warns=$((warns + 1))
                    fi
                fi
            fi
            ;;
        *)
            echo "[fail] registry unreachable: https://${repo_host}/v2/ (HTTP ${code:-000}; check proxy/network or retry later)"
            fails=$((fails + 1))
            ;;
    esac

    free_mb=$(df -Pm /var/lib/containerd 2>/dev/null | awk 'END { print $4 }' || true)
    case "${free_mb:-}" in
        ''|*[!0-9]*)
            echo "[warn] cannot read free space under /var/lib/containerd"
            warns=$((warns + 1))
            ;;
        *)
            if [ "$free_mb" -lt 1024 ]; then
                echo "[warn] low free space on /var/lib/containerd: ${free_mb}MB (kubeadm images need ~300MB+)"
                warns=$((warns + 1))
            else
                echo "[ok] free space on /var/lib/containerd: ${free_mb}MB"
            fi
            ;;
    esac

    echo ""
    if [ "$fails" -gt 0 ]; then
        echo "ENVIRONMENT CHECK FAILED ($fails fail, $warns warn): fix the [fail] items above first."
        echo "These are environment/network/registry problems, not a script bug. Re-run init after fixing."
        # 这是预期失败结论，不是脚本异常：摘掉 ERR trap，避免打印 aborted/failed command
        trap - ERR
        return 1
    fi
    if [ "$warns" -gt 0 ]; then
        echo "ENVIRONMENT CHECK PASSED WITH WARNINGS ($warns warn)"
    else
        echo "ENVIRONMENT CHECK PASSED"
    fi
    return 0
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

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
