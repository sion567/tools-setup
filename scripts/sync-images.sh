#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# 镜像一步入私服工具（skopeo 版）
# 版本: v1.1.0
# 修复说明(v1.1.0):
#   - push 前探出 daemon 实际 API 版本并导出 DOCKER_API_VERSION：
#     Docker 28+ 最低只收 API 1.44，老 skopeo 的 docker-daemon 传输固定发
#     1.41，每张镜像都报 "client version 1.41 is too old" 直接失败（实测）。
#     导出后老 skopeo 按 daemon 能力对话，无需升级 skopeo
# 用途: 收集各机器 docker 镜像直接送进内网私服，不走 export/import 备份包：
#   push  在有镜像的源机上跑：本机镜像 skopeo 直推私服（不落盘 tar）；
#         本机缺的镜像可 --pull-missing 从公网/镜像站仓到仓直拷补齐（不落本机）
#   pull  在私服机/汇总机上跑：ssh 到源机 docker save 流式 load 回本机，
#         再 skopeo 推入私服——源机连不通私服时的反向收集
#
#   ./sync-images.sh push <私服地址> [镜像...|--all] [--pull-missing] [--namespace <ns>]
#   ./sync-images.sh pull [user@]源机 [镜像...] [--namespace <ns>]
#
# 说明:
#   - skopeo --tls-verify=false 是单次调用参数：内网 http 私服不需要
#     insecure-registries，不改 daemon.json、不重启 docker
#   - registry:2/3 没有"命名空间"对象：仓库=多段路径，首次 push 自动创建，无需预建；
#     --namespace 只是仓库名前缀（addr/<ns>/镜像名），多机收集时防同名互覆
#   - skopeo 未安装时自动 apt/dnf 安装（离线机器请手工装后重跑）
#   - docker-daemon 传输与 docker save 同受 containerd image store 缺 blob 影响
#     （moby#49473），可先跑 ./check-images.sh 预检
#   - 纯 containerd（无 docker）的 K8s 节点不在本脚本范围
#
# 配套: 服务端 setup-registry.sh；客户端接入 setup-registry-client.sh；
#       离线备份 export-images.sh / import-images.sh（移动硬盘流程照旧，与本脚本互补）
# ============================================================
set -uo pipefail
VERSION="v1.1.0"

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
RUN_DIR="$(pwd)"

if [ -t 1 ]; then
  GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YELLOW=$'\033[0;33m'; NC=$'\033[0m'
else
  GREEN=''; RED=''; YELLOW=''; NC=''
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

ok()   { echo "${GREEN}[OK]${NC} $1"; }
warn() { echo "${YELLOW}[!!]${NC} $1"; }
err()  { echo "${RED}[ERR]${NC} $1"; }

usage() {
  echo "sync-images.sh $VERSION"
  cat <<'EOF'
用法: ./sync-images.sh <子命令> [参数]

  push <私服地址> [镜像...|--all] [--pull-missing] [--namespace <ns>]
      本机镜像 skopeo 直推私服（不落盘）。镜像不传时读当前目录 images.txt；
      --all 推本机全部镜像；--pull-missing 把本机没有的从公网/镜像站仓到仓直拷补齐
  pull [user@]源机 [镜像...] [--namespace <ns>]
      在私服机上跑：ssh 到源机 docker save 流式 load 回本机，再推入私服。
      目标私服默认 127.0.0.1:5000（REGISTRY_ADDR 可覆盖）；镜像不传时收集源机全部
      镜像。需先配好免密登录：ssh-copy-id [user@]源机（脚本用 BatchMode，不交互输密码）

  命名空间: --namespace <ns> 只是仓库名前缀（addr/<ns>/镜像名），registry 首次 push
      自动创建，无需预建；多台机器收集时按组名/来源机分段，防止同名镜像互相覆盖

环境变量:
  SKIP='镜像1 镜像2'     追加跳过的镜像（registry:2 / registry:3 默认已跳过）
  NAMESPACE=<ns>         等价 --namespace
  PULL_MISSING=1         等价 push --pull-missing
  SYNC_UPSTREAM=<地址>   补拉上游（默认 docker.io，可指镜像站如 https://docker.1ms.run）
  REGISTRY_ADDR=<地址>   pull 模式的目标私服（默认 127.0.0.1:5000）

例:
  ./sync-images.sh push 192.168.40.9:5000 --namespace group-a           # 按 images.txt 推入 group-a/
  ./sync-images.sh push 192.168.40.9:5000 redis:7-alpine --pull-missing # 缺的顺带补拉
  ./sync-images.sh pull root@192.168.40.21 --namespace machine-21       # 反向收集源机全部镜像
EOF
}

# ---------- 公共 ----------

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

# skopeo 缺失时自动安装；进度直接回显不静默（GUI 有 180s 无输出看门狗）
ensure_skopeo() {
  command -v skopeo >/dev/null 2>&1 && return 0
  echo "[info] skopeo 未安装，尝试自动安装（进度见下方输出）..."
  if command -v apt-get >/dev/null 2>&1; then
    log_net "apt install skopeo" apt_get install -y skopeo
  elif command -v dnf >/dev/null 2>&1; then
    log_net "dnf install skopeo" dnf install -y skopeo
  elif command -v yum >/dev/null 2>&1; then
    log_net "yum install skopeo" yum install -y skopeo
  fi
  if ! command -v skopeo >/dev/null 2>&1; then
    err "skopeo 不可用（自动安装失败或离线环境），请手工安装后重跑:"
    echo "  Debian/Ubuntu: sudo apt-get update && sudo apt-get install -y skopeo"
    echo "  RHEL/Fedora:   sudo dnf install -y skopeo"
    exit 1
  fi
  ok "skopeo 已就绪"
}

require_docker() {
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    err "docker 不可用（未安装 / daemon 未启动 / 无权限），已中止"; exit 1
  fi
}

# 从 /etc/environment 现读代理 URL（剥引号）；没有则返回 1。
# skopeo copy 的 HTTP 请求走 skopeo 进程自己的环境（客户端出网，不吃任何 daemon
# 配置），而 GUI 长连接的会话变量是连接建立那一刻的快照——「代理接入 apply」之后
# 不会刷新（GUI 用 sudo -E 执行，旧值会原样带进脚本）。补拉公网镜像时从这里现读
# 注入，不依赖会话新旧。ENV_PROXY_FILE 可覆盖路径（测试用）。
env_file_proxy() {
  local line f="${ENV_PROXY_FILE:-/etc/environment}"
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

# 内网地址探测一律 --noproxy '*'（配置了代理的机器上 curl 访问内网会被劫持成 502）
probe_registry() { # $1=地址
  if log_probe "probe registry $1" curl --noproxy '*' -s -o /dev/null --max-time 5 "http://${1}/v2/"; then
    ok "私服 ${1} /v2/ 可达"
  else
    warn "私服 ${1} /v2/ 暂不可达，仍继续（若一致失败请先在服务端跑 ./setup-registry.sh test）"
  fi
}

norm_addr() { # 去 http(s):// 前缀与尾 /
  local a="$1"
  a="${a#http://}"; a="${a#https://}"; a="${a%/}"
  printf '%s' "$a"
}

norm_upstream() { # 补拉上游保留协议（可能是 https 镜像站），只去尾 /
  local a="$1"
  a="${a%/}"
  printf '%s' "$a"
}

valid_ns() { [[ "$1" =~ ^[a-z0-9][a-z0-9._-]*$ ]]; }

# 目标引用拼装：ns 非空 → docker://ADDR/ns/img；否则 docker://ADDR/img
target_ref() { # $1=地址 $2=ns(可空) $3=镜像
  if [ -n "$2" ]; then
    printf 'docker://%s/%s/%s' "$1" "$2" "$3"
  else
    printf 'docker://%s/%s' "$1" "$3"
  fi
}

# 解析通用选项；位置参数留在 POS 数组，NS/ALL/PULL 为出参。
# GUI 模板把可选参数留空时可能传入空串，这里一并滤掉。
parse_opts() { # "$@"
  NS="${NAMESPACE:-}"
  ALL=0
  POS=()
  local a
  while [ $# -gt 0 ]; do
    a="$1"
    case "$a" in
      --all) ALL=1 ;;
      --pull-missing) PULL=1 ;;
      --namespace) [ $# -ge 2 ] || { err "--namespace 需要一个值"; exit 1; }; NS="$2"; shift ;;
      --namespace=*) NS="${a#*=}" ;;
      "") : ;;
      *) POS+=("$a") ;;
    esac
    shift
  done
}

# 命名空间归一化 + 校验；不合法直接退出
check_ns() {
  [ -n "$NS" ] || return 0
  NS="${NS%/}"
  valid_ns "$NS" || { err "命名空间不合法: $NS（只允许小写字母/数字/./_/-，且字母数字开头）"; exit 1; }
}

# ---------- push：源机直推 ----------

do_push() {
  PULL="${PULL_MISSING:-0}"
  parse_opts "$@"
  local ADDR="${POS[0]:-}"
  [ -n "$ADDR" ] || { usage; err "缺少私服地址"; exit 1; }
  ADDR="$(norm_addr "$ADDR")"
  check_ns
  local UPSTREAM; UPSTREAM="$(norm_upstream "${SYNC_UPSTREAM:-docker.io}")"

  ensure_skopeo
  require_docker
  probe_registry "$ADDR"

  # Docker 28+ 最低只收 API 1.44，老 skopeo 的 docker-daemon 传输固定发 1.41，
  # 会被 daemon 拒绝（"client version 1.41 is too old"，每张镜像必失败）。
  # 探出 daemon 实际 API 版本并导出，skopeo 按 daemon 能力对话，免升级 skopeo
  local srv_api
  srv_api="$(docker version --format '{{.Server.APIVersion}}' 2>/dev/null || true)"
  if [ -n "$srv_api" ]; then
    export DOCKER_API_VERSION="$srv_api"
    ok "docker-daemon 传输使用 API $srv_api（DOCKER_API_VERSION）"
  else
    warn "未能读取 daemon API 版本（docker version 失败）；若 push 报 'client version too old' 请升级 skopeo"
  fi

  # 镜像来源优先级：命令行参数 > --all（本机全量） > 当前目录 images.txt
  local -a IMAGES=()
  if [ "${#POS[@]}" -gt 1 ]; then
    [ "$ALL" = "1" ] && warn "--all 与镜像参数同时给出，按参数推送"
    local arg img
    for arg in "${POS[@]:1}"; do
      # GUI 模板会把"多镜像空格分隔"拼成单个参数，这里拆开
      for img in $arg; do
        IMAGES+=("$img")
      done
    done
  elif [ "$ALL" = "1" ]; then
    local line
    while IFS= read -r line; do
      [ -n "$line" ] && IMAGES+=("$line")
    done < <(docker images --format '{{.Repository}}:{{.Tag}}')
  else
    if [ ! -f "$RUN_DIR/images.txt" ]; then
      err "未指定镜像且当前目录没有 images.txt（先跑 ./gen-images.sh，或传镜像参数 / --all）"
      exit 1
    fi
    # 行尾 \r 防御：万一清单被 Windows 工具碰过
    local line
    while IFS= read -r line; do
      line="${line%%#*}"                 # 去行内注释
      line="$(printf '%s' "$line" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
      [ -n "$line" ] && IMAGES+=("$line")
    done < "$RUN_DIR/images.txt"
  fi
  [ "${#IMAGES[@]}" -gt 0 ] || { err "没有可推送的镜像"; exit 1; }

  local SKIP_EXTRA="${SKIP:-}"
  local LOG="$RUN_DIR/sync.log"
  : > "$LOG"

  local total=0 ok_cnt=0 fail_cnt=0 skip_cnt=0
  local -a FAILED=()
  local img s
  for img in "${IMAGES[@]}"; do
    # 跳过 dangling（<none>）和没有 tag 的，均无法在私服定位
    case "$img" in
      *"<none>"*) warn "跳过（dangling/无 tag）: $img"; skip_cnt=$((skip_cnt+1)); continue ;;
    esac
    case "$img" in
      *:*)     : ;;
      *)       warn "跳过（没有 tag，无法定位）: $img"; skip_cnt=$((skip_cnt+1)); continue ;;
    esac
    for s in registry:2 registry:3 registry $SKIP_EXTRA; do
      if [ "$img" = "$s" ]; then warn "跳过: $img"; skip_cnt=$((skip_cnt+1)); continue 2; fi
    done

    total=$((total+1))
    local dest; dest="$(target_ref "$ADDR" "$NS" "$img")"
    echo "== [$total] $img -> $dest" | tee -a "$LOG"
    if docker image inspect "$img" >/dev/null 2>&1; then
      if log_net "skopeo push $img" retry_run "skopeo push $img" skopeo copy --all --tls-verify=false "docker-daemon:${img}" "$dest" 2>>"$LOG"; then
        ok "    push 成功"
        log_chg "push" "$img" "$dest"
        ok_cnt=$((ok_cnt+1))
      else
        err "    push 失败，详见 $LOG"; fail_cnt=$((fail_cnt+1)); FAILED+=("$img")
      fi
    elif [ "$PULL" = "1" ]; then
      echo "    本机没有该镜像，从 ${UPSTREAM} 仓到仓直拷补拉..." | tee -a "$LOG"
      local sp pull_ok=0
      sp=$(env_file_proxy || true)
      if [ -n "$sp" ]; then
        echo "    (公网补拉走 /etc/environment 里的代理)" | tee -a "$LOG"
        if log_net "skopeo pull $img" retry_run "skopeo pull $img" env http_proxy="$sp" https_proxy="$sp" \
          skopeo copy --all --tls-verify=false "docker://${UPSTREAM}/${img}" "$dest" 2>>"$LOG"; then
          pull_ok=1
        fi
      elif log_net "skopeo pull $img" retry_run "skopeo pull $img" skopeo copy --all --tls-verify=false "docker://${UPSTREAM}/${img}" "$dest" 2>>"$LOG"; then
        pull_ok=1
      fi
      if [ "$pull_ok" = "1" ]; then
        ok "    补拉成功"
        log_chg "push" "$img" "$dest (pull-missing)"
        ok_cnt=$((ok_cnt+1))
      else
        err "    补拉失败，详见 $LOG（公网补拉需要代理：先跑代理接入 apply，或本机有直连出口）"
        fail_cnt=$((fail_cnt+1)); FAILED+=("$img")
      fi
    else
      err "    本机没有该镜像，跳过（要补拉加 --pull-missing 或 PULL_MISSING=1）: $img"
      fail_cnt=$((fail_cnt+1)); FAILED+=("$img")
    fi
  done

  echo ""
  echo "========================================"
  echo " 完成: 成功 ${ok_cnt} / 失败 ${fail_cnt} / 跳过 ${skip_cnt}"
  echo " 日志: $LOG"
  if [ "$fail_cnt" -gt 0 ]; then
    echo " 失败镜像:"
    for s in "${FAILED[@]}"; do echo "   - $s"; done
    echo " 认证类失败（unauthorized）先: skopeo login --tls-verify=false ${ADDR}"
  fi
  [ -n "$NS" ] && echo " 命名空间: 推入 ${ADDR}/${NS}/，其他机器拉取时同样带前缀"
  echo " 其他机器拉取: docker pull ${ADDR}/<命名空间/><镜像名:标签>"
  echo "========================================"

  [ "$fail_cnt" -eq 0 ]
}

# ---------- pull：私服机反向收集 ----------

do_pull() {
  PULL=0
  parse_opts "$@"
  local SRC="${POS[0]:-}"
  [ -n "$SRC" ] || { usage; err "缺少源机地址（[user@]主机）"; exit 1; }
  local ADDR="${REGISTRY_ADDR:-127.0.0.1:5000}"
  ADDR="$(norm_addr "$ADDR")"
  check_ns

  ensure_skopeo
  require_docker
  probe_registry "$ADDR"

  if ! command -v ssh >/dev/null 2>&1; then
    err "本机没有 ssh 命令，无法连接源机"; exit 1
  fi
  # BatchMode 禁交互输密码（GUI 里密码提示会挂死）；AliveInterval 让死连接尽快断开
  local -a SSHO=(-o BatchMode=yes -o ConnectTimeout=10 -o ServerAliveInterval=15)
  if ! ssh "${SSHO[@]}" "$SRC" true 2>/dev/null; then
    err "无法免密连接 ${SRC}，先配好免密登录:"
    echo "  ssh-keygen -t ed25519 -N ''   # 已有密钥可跳过"
    echo "  ssh-copy-id ${SRC}"
    exit 1
  fi

  # 镜像来源：命令行参数 > 列源机全部镜像
  local -a IMAGES=()
  if [ "${#POS[@]}" -gt 1 ]; then
    local arg img
    for arg in "${POS[@]:1}"; do
      for img in $arg; do
        IMAGES+=("$img")
      done
    done
  else
    echo "[info] 未指定镜像，列出源机 ${SRC} 的全部镜像..."
    local line
    while IFS= read -r line; do
      [ -n "$line" ] && IMAGES+=("$line")
    done < <(ssh "${SSHO[@]}" "$SRC" "docker images --format '{{.Repository}}:{{.Tag}}'" 2>/dev/null)
  fi
  [ "${#IMAGES[@]}" -gt 0 ] || { err "源机没有可收集的镜像"; exit 1; }

  local SKIP_EXTRA="${SKIP:-}"
  local LOG="$RUN_DIR/sync.log"
  : > "$LOG"

  local total=0 ok_cnt=0 fail_cnt=0 skip_cnt=0
  local -a FAILED=()
  local img s
  for img in "${IMAGES[@]}"; do
    case "$img" in
      *"<none>"*) warn "跳过（dangling/无 tag）: $img"; skip_cnt=$((skip_cnt+1)); continue ;;
    esac
    case "$img" in
      *:*)     : ;;
      *)       warn "跳过（没有 tag，无法定位）: $img"; skip_cnt=$((skip_cnt+1)); continue ;;
    esac
    # 防注入白名单：镜像名要拼进远端命令串（单引号内），先限制字符集
    if ! [[ "$img" =~ ^[A-Za-z0-9][A-Za-z0-9._/:-]*$ ]]; then
      warn "跳过（镜像名含非常规字符）: $img"; skip_cnt=$((skip_cnt+1)); continue
    fi
    for s in registry:2 registry:3 registry $SKIP_EXTRA; do
      if [ "$img" = "$s" ]; then warn "跳过: $img"; skip_cnt=$((skip_cnt+1)); continue 2; fi
    done

    total=$((total+1))
    local dest; dest="$(target_ref "$ADDR" "$NS" "$img")"
    echo "== [$total] $img: ssh ${SRC} docker save -> docker load -> $dest" | tee -a "$LOG"
    # 流式传输不落盘：源机 docker save | 本机 docker load；
    # docker load 的进度走 stderr 直达终端（长传输持续有输出，喂 GUI 看门狗），
    # "Loaded image" 经 tee 同时上屏+进日志；双方退出码经 pipefail 透传到 if
    if ssh "${SSHO[@]}" "$SRC" "docker save '${img}'" | docker load | tee -a "$LOG"; then
      if log_net "skopeo push $img" retry_run "skopeo push $img" skopeo copy --all --tls-verify=false "docker-daemon:${img}" "$dest" 2>>"$LOG"; then
        ok "    收集成功"
        ok_cnt=$((ok_cnt+1))
      else
        err "    推入私服失败，详见 $LOG"; fail_cnt=$((fail_cnt+1)); FAILED+=("$img")
      fi
    else
      err "    ssh 传输/load 失败，详见 $LOG"; fail_cnt=$((fail_cnt+1)); FAILED+=("$img")
    fi
  done

  echo ""
  echo "========================================"
  echo " 完成: 成功 ${ok_cnt} / 失败 ${fail_cnt} / 跳过 ${skip_cnt}"
  echo " 日志: $LOG"
  if [ "$fail_cnt" -gt 0 ]; then
    echo " 失败镜像:"
    for s in "${FAILED[@]}"; do echo "   - $s"; done
  fi
  [ -n "$NS" ] && echo " 命名空间: 推入 ${ADDR}/${NS}/，其他机器拉取时同样带前缀"
  echo " 其他机器拉取: docker pull ${ADDR}/<命名空间/><镜像名:标签>"
  echo "========================================"

  [ "$fail_cnt" -eq 0 ]
}

main() {
  log_init sync-images
  log_diag_register docker net
  local action="${1:-help}"
  case "$action" in
    push) shift; do_push "$@" ;;
    pull) shift; do_pull "$@" ;;
    --version|-v) echo "sync-images.sh $VERSION" ;;
    --help|-h|help|"") usage ;;
    *) usage; err "未知子命令: $action"; exit 1 ;;
  esac
}

# 只在直接执行时跑主流程（被测试框架 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
