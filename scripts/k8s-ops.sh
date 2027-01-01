#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# k8s-ops.sh —— Kubernetes 集群 day-2 运维工具
#
# 装机/进集群那半条链在 setup-deb.sh / setup-rhel.sh（k8s/containerd-install/
# containerd-config/init/cni/join/reset）；本脚本管集群跑起来之后的日常运维。
# 与发行版无关（只在 kubectl/kubeadm/etcdctl 层面操作），deb/rhel 通用，
# 所以独立成文件而不是塞进两个家族脚本。
#
# 用法:
#   sudo bash k8s-ops.sh status                      # 巡检: 节点/异常 Pod/kubelet/etcd/证书
#   sudo bash k8s-ops.sh pods [-n NS]                # Pod 列表（默认全部 ns）
#   sudo bash k8s-ops.sh describe TYPE NAME [-n NS]  # 资源详情（kubectl describe 原样）
#   sudo bash k8s-ops.sh logs POD [-n NS] [-c CTR] [--tail N] [--previous]
#   sudo bash k8s-ops.sh delete TYPE NAME [-n NS] [-y]   # ⚠️ 删除资源（确认词 delete）
#   sudo bash k8s-ops.sh drain NODE [--force] [-y]   # cordon + drain（驱逐业务 Pod）
#   sudo bash k8s-ops.sh uncordon NODE               # 解除排水
#   sudo bash k8s-ops.sh workload-on                 # 控制面兼跑业务（去调度污点）
#   sudo bash k8s-ops.sh smoke-test                  # 集群冒烟测试（调度/Service/DNS，自动清理）
#   sudo bash k8s-ops.sh image-source [REF]          # 追踪镜像实际走哪个 registry/mirror（默认 nginx:1.31-alpine）
#   sudo bash k8s-ops.sh workload-off                # 恢复控制面隔离（重加污点）
#   sudo bash k8s-ops.sh etcd-backup [DIR] [-k N]    # etcd 快照备份（默认保留 5 份）
#   sudo bash k8s-ops.sh etcd-verify FILE            # 校验快照文件可读
#   sudo bash k8s-ops.sh etcd-restore FILE [-y]      # ⚠️ 停本机控制面静态 Pod 后恢复 etcd
#   sudo bash k8s-ops.sh certs-check                 # 证书到期检查（控制面）
#   sudo bash k8s-ops.sh certs-renew                 # 全量续期（先备份 pki）+ 重启 kubelet
#   sudo bash k8s-ops.sh upgrade-plan                # 查看集群升级计划（只读）
#   sudo bash k8s-ops.sh upgrade-control [-k 1.34] [-y]        # 升级首个控制面（备份etcd + 装包 + apply + drain）
#   sudo bash k8s-ops.sh upgrade-node [-k 1.34] [--drain] [-y] # 升级本节点（upgrade node）
#   sudo bash k8s-ops.sh help
#
# 新集群的典型节奏:
#   装机: setup-deb/rhel 的 k8s -> containerd-install -> containerd-config -> init -> cni -> join
#   日常: status 巡检 -> 定期 etcd-backup -> certs-check 临期前 certs-renew
#   升级: upgrade-plan -> upgrade-control(仅首控制面，自动备份+drain) -> 其余控制面 upgrade-node --drain -> 逐台 worker upgrade-node --drain
#
# 注意:
#   * 大部分命令需要集群凭据（/etc/kubernetes/admin.conf 或 KUBECONFIG）；
#     worker 节点默认没有——只能跑 status，或手工提供 KUBECONFIG 后用排查类命令
#   * etcd-restore 是全站最高危操作: 先摘走静态 Pod 清单（kubelet 保持运行，容器由
#     containerd 管——只停 kubelet 不会停容器）、等容器退出后再停 kubelet，把
#     /var/lib/etcd 原样备份后按快照重建，再分段放回清单（先 etcd.yaml、其余后放）。
#     单控制面集群直接用；HA 集群走路线 A: 各节点从同一份快照恢复（--force 才放行），
#     所有节点移清单并完成 restore 后再统一放回 etcd.yaml 做 endpoint health
#   * etcd 快照落盘姿势: 借用运行中的 etcd 静态 Pod 里的 etcdctl 执行
#     snapshot save，写入路径是 /var/lib/etcd（hostPath）即直接落在宿主机上，
#     再挪到备份目录——不依赖容器里有 tar，kubectl cp 不可用也能跑
#   * drain/restore 这类破坏性操作: 交互终端要求敲确认词，非交互必须 -y；
#     GUI 会代答确认词（与 setup-deb/rhel 的 reset 同一套协议）
#   * 升级只做 kubeadm 侧（plan/apply/node + 装包）；apt/dnf 自动识别，
#     deb 装完重新 apt-mark hold，rhel 装包自动 --disableexcludes 绕过 repo 排除
#   * 本文件注释为中文；运行时输出保持英文，避免终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.3"
BACKUP_DIR_DEFAULT="/var/backups/k8s-etcd"
KEEP_DEFAULT=5
# status 的版本/EOL 标记用的阈值（数据来源：docs/脚本升级日程与版本兼容台账.md 第 3 节）。
# pkgs.k8s.io 只保留最近 3 个 minor，发版后这里跟着台账改，别把数字散在函数里
K8S_SUPPORTED_MINORS="36 37 38"
DOCKER_MIN_MAJOR=29
ETCD_MIN_MINOR=6   # 3.5 上游已停止维护（3.6 发布半年后）；K8s 1.34+ 自带 3.6
SMOKE_IMAGE="nginx:1.31-alpine"
SMOKE_DNS_IMAGE="busybox:1.36"
SMOKE_WAIT_SECS="${SMOKE_WAIT_SECS:-180}"

# 调试模式: sudo DEBUG=1 bash k8s-ops.sh <action> ... 打印每一步执行轨迹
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

die() {
    echo "[ERROR] $*" >&2
    echo "[STATUS] failed" >&2
    log_on_die "$@"
    exit 1
}

on_error() {
    local rc=$1 cmd=$2 line=$3
    log_fail_resolve "$cmd" "$line" "${FUNCNAME[1]:-main}"
    cmd="$LOG_FAIL_CMD"; line="$LOG_FAIL_LINE"
    log_on_error "$rc" "$cmd" "$line"
    echo "" >&2
    echo "[ERROR] k8s-ops.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    echo "        debug: sudo DEBUG=1 bash $0 <action> ..." >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

# 可选参数仅用于失败提示里回显命令；主流程不传参
# shellcheck disable=SC2120
need_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"
}

# ---------- 确认协议（与 setup-deb/rhel 的 reset 对齐） ----------
# 交互终端: 敲确认词; -y: 非交互放行; 都没有: 拒绝执行。
# GUI 侧 PTY 模式 + confirm_token 代答，三者口径一致。
confirm_word() {
    local word=$1 desc=$2 reply
    echo "DANGEROUS operation: $desc"
    if [ "${ASSUME:-0}" = "1" ]; then
        echo "Non-interactive run confirmed via -y."
    elif [[ -t 0 ]]; then
        read -r -p "Type '$word' to confirm: " reply
        [ "$reply" = "$word" ] || die "Cancelled"
    else
        die "Non-interactive; add -y to confirm"
    fi
}

# ---------- 集群身份 ----------
setup_kube() {
    local admin_conf="${K8S_ADMIN_CONF:-/etc/kubernetes/admin.conf}"
    command -v kubectl >/dev/null 2>&1 || die "kubectl not found"
    # 集群内地址豁免代理：kubectl/kubeadm 是 Go 工具会读 http(s)_proxy，
    # SSH 会话的环境是连接建立时注入的（之后改 /etc/environment 不刷新），
    # 这里直接 export，不依赖会话状态。CIDR 写法 Go 系原生支持。
    # 放在 KUBECONFIG 提前返回之前：手工 export 过 KUBECONFIG 的会话同样会撞代理
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
    export no_proxy="$np" NO_PROXY="$np"
    [ -n "${KUBECONFIG:-}" ] && return 0
    [ -f "$admin_conf" ] || die "kubectl credentials not found (no $admin_conf, KUBECONFIG unset)"
    export KUBECONFIG="$admin_conf"
}

is_control_plane() {
    local admin_conf="${K8S_ADMIN_CONF:-/etc/kubernetes/admin.conf}"
    local manifests="${K8S_MANIFESTS_DIR:-/etc/kubernetes/manifests}"
    [ -f "$admin_conf" ] && [ -f "$manifests/etcd.yaml" ]
}

need_control_plane() {
    is_control_plane || die "This action requires a control-plane node (missing admin.conf or etcd manifest)"
    setup_kube
}

# 仅判断凭据是否存在（不 exit），给 worker 节点 --drain 的降级逻辑用
has_cluster_access() {
    local admin_conf="${K8S_ADMIN_CONF:-/etc/kubernetes/admin.conf}"
    [ -n "${KUBECONFIG:-}" ] || [ -f "$admin_conf" ]
}

# have CMD —— 存在性检查：command -v 的输出被 $() 吞掉，不写 >/dev/null（log-gaps 棘轮）
have() {
    [ -n "$(command -v "$1")" ]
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

# ---------- 巡检（S2）：待装安全更新 / 组件 EOL 标记 / 安全基线现状（只提示，不判 failed） ----------

do_harden() {
    need_root
    need_control_plane   # 在 worker 上跑只会建一个 audit 目录然后失败，没有意义
    echo "Applying Kubernetes security hardening (apiserver audit log, kubelet readOnlyPort=0) ..."
    if ! apply_k8s_hardening; then
        echo "[STATUS] failed"
        exit 1
    fi
    if [ "${K8S_HARDEN_CHANGED:-0}" = "1" ]; then
        echo "[ok] hardening applied (kube-apiserver static pod restarts automatically)"
        echo "[STATUS] changed"
    else
        echo "[ok] hardening already in place"
        echo "[STATUS] skipped"
    fi
}

# 待装安全更新数量：apt security pocket / dnf --security（dnf4/dnf5 都认 check-upgrade --security）。
# 只读巡检，不许联网：apt 用 -s 模拟（只读本地索引）；dnf 用 --cacheonly（元数据过期就报「不可用」，
# 而不是在 status 里静默下载几十 MB——GUI 有 180s 无输出看门狗）。包 log_cmd 留起止与耗时。
security_updates_count() {
    local out="" rc=0 n=0 pm=""
    if have apt-get; then
        if out=$(log_cmd "apt security check" env LC_ALL=C apt-get -s -o Debug::NoLocking=1 -o DPkg::Lock::Timeout=600 upgrade 2>&1); then
            n=$(printf '%s\n' "$out" | awk 'tolower($1) == "inst" && tolower($0) ~ /security/ { c++ } END { print c+0 }')
            printf '%s\n' "$n"
            return 0
        fi
        return 1
    fi
    if have dnf; then
        pm=dnf
    elif have yum; then
        pm=yum
    else
        return 1
    fi
    out=$(log_cmd "dnf security check" env LC_ALL=C "$pm" -q --cacheonly check-upgrade --security 2>&1) || rc=$?
    if [ "$rc" -ne 0 ] && [ "$rc" -ne 100 ]; then
        return 1
    fi
    n=$(printf '%s\n' "$out" | awk 'NF >= 3 && $1 ~ /\./ { c++ } END { print c+0 }')
    printf '%s\n' "$n"
    return 0
}

# 组件 EOL / 已知问题版本标记（数据来源：docs/脚本升级日程与版本兼容台账.md 第 3 节）。
# 阈值集中在文件顶部的变量里，发版后只改那一处。
report_version_marks() {
    local ver="" minor="" cv="" cmaj="" dv="" dmaj="" ev="" emin=""
    local kmin="${K8S_SUPPORTED_MINORS%% *}" kmax="${K8S_SUPPORTED_MINORS##* }"
    if have kubectl; then
        ver=$(LC_ALL=C kubectl version --client 2>&1) || ver=""
        ver=$(printf '%s\n' "$ver" | awk '/^Client Version:/ { sub(/^Client Version:[[:space:]]+/, ""); print $1; exit }')
        minor=$(printf '%s' "$ver" | sed -nE 's/^v?[0-9]+\.([0-9]+).*/\1/p')
        case "$minor" in
            ''|*[!0-9]*) ;;
            *)
                case " ${K8S_SUPPORTED_MINORS} " in
                    *" $minor "*) echo "  [ok] k8s ${ver} (supported window 1.$kmin-1.$kmax)" ;;
                    *) echo "  [warn] k8s ${ver}: outside the supported window (1.$kmin-1.$kmax); upgrade before its repo disappears" ;;
                esac ;;
        esac
    fi
    if have containerd; then
        cv=$(containerd --version 2>&1) || cv=""
        cv=$(printf '%s\n' "$cv" | awk 'NR == 1 { print $3 }')
        cmaj="${cv#v}"; cmaj="${cmaj%%.*}"
        case "$cmaj" in
            ''|*[!0-9]*) ;;
            1) echo "  [warn] containerd ${cv}: 1.x is EOL upstream (1.7 EOL 2026-09-30; k8s 1.36+ needs 2.x)" ;;
            *) echo "  [ok] containerd ${cv}" ;;
        esac
    fi
    if have docker; then
        dv=$(docker --version 2>&1) || dv=""
        dv=$(printf '%s' "$dv" | awk '{ print $3 }' | tr -d ',')
        dmaj="${dv%%.*}"
        case "$dmaj" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$dmaj" -lt "$DOCKER_MIN_MAJOR" ]; then
                    echo "  [warn] Docker ${dv}: older than maintained major $DOCKER_MIN_MAJOR (run docker-update)"
                else
                    echo "  [ok] Docker ${dv}"
                fi ;;
        esac
    fi
    if is_control_plane; then
        ev=$(kubectl -n kube-system get pods -l component=etcd -o jsonpath='{.items[0].spec.containers[0].image}' 2>&1) || ev=""
        ev="${ev##*:}"
        emin=$(printf '%s' "${ev#v}" | awk -F. '{ print $2 }')
        case "$emin" in
            ''|*[!0-9]*) ;;
            *)
                if [ "$emin" -lt "$ETCD_MIN_MINOR" ]; then
                    echo "  [warn] etcd ${ev}: older than 3.$ETCD_MIN_MINOR (EOL upstream)"
                else
                    echo "  [ok] etcd ${ev}"
                fi ;;
        esac
    fi
}

report_hardening_status() { # 只读现状、只提示：安全基线没做是「建议」，不是集群故障，不影响 status 的结论
    local etc="${K8S_ETC_DIR:-/etc/kubernetes}" manifests apiserver cfg
    manifests="${K8S_MANIFESTS_DIR:-$etc/manifests}"
    apiserver="$manifests/kube-apiserver.yaml"
    if is_control_plane; then
        if [ -f "$apiserver" ]; then
            if grep -q -- '--audit-log-path=' "$apiserver" && grep -q -- '--audit-policy-file=' "$apiserver"; then
                echo "  [ok] apiserver audit log configured"
            else
                echo "  [tip] apiserver audit log not configured (run: k8s-ops.sh harden)"
            fi
        else
            echo "  [tip] kube-apiserver manifest not found: $apiserver"
        fi
    fi
    cfg="${KUBELET_CONFIG:-/var/lib/kubelet/config.yaml}"
    if [ -f "$cfg" ]; then
        if grep -qE '^[[:space:]]*readOnlyPort:[[:space:]]*0[[:space:]]*$' "$cfg"; then
            echo "  [ok] kubelet readOnlyPort=0"
        else
            echo "  [tip] kubelet readOnlyPort is not 0 in $cfg (run: k8s-ops.sh harden)"
        fi
    else
        echo "  [tip] kubelet config not found: $cfg (readOnlyPort not verified)"
    fi
}

# ---------- etcd 访问（借道运行中的静态 Pod） ----------
etcd_pod() {
    # 只取本节点的 etcd Pod：快照走 hostPath /var/lib/etcd，拿到其他成员的 Pod
    # 会把快照写到远端节点、本机 mv 失败（HA 集群多成员 Pod 都叫 etcd-<node>）。
    # awk 在 END 段输出，读完全部输入，避免 pipefail 下上游 kubectl 收 SIGPIPE(141)。
    local node
    node=$(uname -n)
    kubectl -n kube-system get pods -l component=etcd \
        -o custom-columns=N:.metadata.name,H:.spec.nodeName --no-headers 2>/dev/null \
        | awk -v n="$node" '$2 == n { pod=$1 } END { if (pod != "") print pod }'
}

etcd_pod_count() {
    kubectl -n kube-system get pods -l component=etcd --no-headers 2>/dev/null | wc -l
}

# 在 etcd Pod 里执行 etcdctl（证书路径为 kubeadm 默认值）——
# 只用于 snapshot save 这类仍由 etcdctl 承担的命令；status/restore 在 etcd 3.6+
# 已移到 etcdutl，走 snapshot_cmd_in_pod（自动探测）
etcdctl_in_pod() {
    kubectl -n kube-system exec "$(etcd_pod)" -- etcdctl \
        --endpoints=https://127.0.0.1:2379 \
        --cacert=/etc/kubernetes/pki/etcd/ca.crt \
        --cert=/etc/kubernetes/pki/etcd/server.crt \
        --key=/etc/kubernetes/pki/etcd/server.key "$@"
}

# 快照类子命令（snapshot status 等，离线执行、不需要 endpoints/证书）的二进制探测：
# etcd 3.6+ 的 status/restore 都在 etcdutl（etcdctl 的对应子命令已移除），
# 老镜像（3.5-）只有 etcdctl。优先 etcdutl，探测失败退回 etcdctl。
# 输出二进制名；找不到本节点 etcd Pod 时返回非零。
snapshot_bin_in_pod() {
    local pod
    pod=$(etcd_pod) || return 1
    [ -n "$pod" ] || return 1
    if kubectl -n kube-system exec "$pod" -- etcdutl version >/dev/null 2>&1; then
        printf 'etcdutl'
    else
        printf 'etcdctl'
    fi
}

# 容器内执行快照类子命令（如 snapshot status FILE）
snapshot_cmd_in_pod() { # $@ = 子命令与参数
    local pod bin
    pod=$(etcd_pod)
    [ -n "$pod" ] || die "etcd static pod not found on this node"
    bin=$(snapshot_bin_in_pod) || die "etcd static pod not found on this node"
    kubectl -n kube-system exec "$pod" -- "$bin" "$@"
}

# 从静态 Pod 清单提取 etcd 启动参数（restore 时必须原样带回，否则 member 配置不一致起不来）
manifest_arg() {
    grep -oE -- "--$2=[^[:space:]]*" "$1" | head -1 | cut -d= -f2-
}

# ---------- 升级: 包管理器识别与版本解析 ----------
PKG=""
detect_pkg() {
    if command -v apt-get >/dev/null 2>&1; then PKG=apt
    elif command -v dnf >/dev/null 2>&1; then PKG=dnf
    elif command -v yum >/dev/null 2>&1; then PKG=yum
    else die "no supported package manager (apt-get/dnf/yum)"
    fi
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

# resolve_series_version SERIES -> 输出 "upstream full"（如 "1.34.3 1:1.34.3-1.1"）
# upstream 给 kubeadm upgrade apply 用（纯 semver），full 给包管理器钉版本用（完整串）
resolve_series_version() {
    local series=$1 full="" up=""
    case "$PKG" in
        apt)
            log_try "apt-get update" apt_get update -qq
            # madison 版本串可能带 1: epoch：正则放宽到可选 epoch 前缀
            # （^1.38\. 匹配不上 1:1.38.2-1.1 会提前 no package found）；
            # 但输出保留完整串——apt 钉版 kubeadm='1:1.38.2-1.1' 必须含 epoch
            full=$(apt-cache madison kubeadm 2>/dev/null | awk -F'|' -v s="$series" \
                '{ gsub(/^[ \t]+|[ \t]+$/, "", $2); if ($2 ~ "^[0-9]+:"s"\\." || $2 ~ "^"s"\\.") { print $2; exit } }')
            ;;
        dnf|yum)
            # 真机事实（Alma 9 dnf 4.14 / Alma 10 dnf 4.20 / openEuler 25.09 dnf 4.16 / Fedora 45 dnf5 5.4.6，
            # 2027-01-01 实测）：
            #  1) k8s_repo 写的 repo 文件带 exclude= 版本锁，查询不绕过就一行都查不到
            #     （与装包同一口径，带 dnf_excl）；
            #  2) 列表按版本升序，取第一行是系列里最老的补丁版（apt 的 madison 才是新到旧）；
            #  3) dnf list 把仓库里所有架构都列出来，第一行未必是本机架构；dnf5 还把架构拆成单独一列。
            # 用 repoquery + 自定格式，不解析 list 的列布局。不带 --showduplicates：dnf4 只返回最新版；
            # dnf5 的 repoquery 根本没有这个选项（默认列全部版本和所有架构，版本串相同），sort -V 取最新。
            # dnf 自己的报错（仓库不可达、元数据没刷新、选项不认）不吞：留在终端，和「系列已下线」区分得开
            local qout="" qrc=0
            qout=$(log_cmd "query kubeadm versions ($PKG)" "$PKG" --quiet repoquery \
                    "$(dnf_excl)" --queryformat='%{evr}\n' kubeadm) || qrc=$?
            if [ "$qrc" -ne 0 ]; then
                log_warn "$PKG repoquery failed (exit=$qrc): repo unreachable or metadata not refreshed?"
                return 1
            fi
            full=$(printf '%s\n' "$qout" | awk -v s="$series" \
                '{ sub(/[[:space:]]+$/, "") } $0 ~ "^"s"[.]"' | LC_ALL=C sort -V | tail -n1)
            ;;
    esac
    [ -n "$full" ] || return 1
    up="${full%%-*}"   # 去掉发行版后缀: 1.34.3-1.1 / 1.34.3-150500.1.1 -> 1.34.3
    up="${up##*:}"     # kubeadm upgrade apply 只认纯 semver：剥掉可能存在的 epoch
    # 尾部必须带换行：resolve_upgrade_target 用 `| { read -r UP FULL; }` 消费输出，
    # 无尾换行时 read 返回非零，pipefail 下整个管道被判失败（原有 bug：真机上
    # 目标解析成功也会 die no package found）
    printf '%s %s\n' "$up" "$full"
}

# 装指定版本的 kubelet/kubeadm/kubectl（系列内补丁或换系列都走这里）
# apt 用 pkg=full 钉版（装完重新 hold）；dnf/yum 用 pkg-full + 绕过 repo 的 exclude。
# dnf5（Fedora 41+；Alma/RHEL 8-10 实测仍是 dnf4）删了 --disableexcludes 旗标，等价配置走 setopt
dnf_excl() {
    # dnf4: "4.20.0"；dnf5: "dnf5 version 5.4.3.0"（本地化横幅也带 version 字样）。
    # 旧写法只认行首数字，dnf5 会误判成 dnf4 并发出不可用的 --disableexcludes。
    local line gen=4
    line=$(LC_ALL=C "$PKG" --version 2>/dev/null | head -n1) || true
    if [[ $line =~ [Vv]ersion[[:space:]]+([0-9]+) ]]; then
        gen=${BASH_REMATCH[1]}
    elif [[ $line =~ ^[[:space:]]*([0-9]+) ]]; then
        gen=${BASH_REMATCH[1]}
    fi
    # Fedora 41+ 的 yum 也是 dnf5 的别名，按检测到的代际分派而非命令名
    if [ "$gen" -ge 5 ]; then
        echo "--setopt=disable_excludes=kubernetes"
    else
        echo "--disableexcludes=kubernetes"
    fi
}

install_k8s_pkgs() { # $1=full_version $2...=pkg 名单
    local full=$1 p pkgs="" upkg=""
    shift
    for p in "$@"; do
        case "$PKG" in
            apt)     pkgs="$pkgs $p=$full" ; upkg="$upkg $p" ;;
            dnf|yum) pkgs="$pkgs $p-$full" ;;
        esac
    done
    case "$PKG" in
        apt)
            # 解锁面=安装面：只 unhold 本次要装的包，其余保持 hold（手册锁定原则）。
            # 不带 --allow-change-held-packages：万一 unhold 没生效，让 apt 显式报 held 错，
            # 而不是带着别人的版本锁悄悄装
            apt-mark unhold $upkg >/dev/null 2>&1 || true
            log_net "apt install k8s packages" apt_get install -y $pkgs
            apt-mark hold $upkg >/dev/null 2>&1 || true
            ;;
        dnf|yum)
            log_net "dnf install k8s packages" "$PKG" install -y "$(dnf_excl)" $pkgs
            ;;
    esac
}

# ============================================================
# status —— 集群巡检（发现异常置 [STATUS] failed，全部健康则 ok）
# ============================================================
do_status() {
    local healthy=1 not_ready bad_pods n
    setup_kube

    echo "== Nodes =="
    kubectl get nodes -o wide || { echo "[STATUS] failed" >&2; exit 1; }
    not_ready=$(kubectl get nodes --no-headers 2>/dev/null \
        | awk '{ if ($2 != "Ready" && $2 != "Ready,SchedulingDisabled") print "  [WARN] node not Ready: "$1" ("$2")" }' || true)
    if [ -n "$not_ready" ]; then echo "$not_ready"; healthy=0; fi

    echo ""
    echo "== Abnormal pods (not Running/Completed) =="
    bad_pods=$(kubectl get pods -A --no-headers 2>/dev/null \
        | awk '{ if ($4 != "Running" && $4 != "Completed") print "  "$1"  "$2"  "$4 }' || true)
    if [ -n "$bad_pods" ]; then echo "$bad_pods"; healthy=0; else echo "  none"; fi

    echo ""
    echo "== kubelet (local) =="
    if systemctl is-active --quiet kubelet; then
        echo "  active"
    else
        echo "  [WARN] kubelet not active: $(systemctl is-active kubelet 2>/dev/null || echo unknown)"
        healthy=0
    fi

    if is_control_plane; then
        echo ""
        echo "== etcd endpoint health =="
        if kubectl -n kube-system get pods -l component=etcd --no-headers 2>/dev/null | grep -q .; then
            if ! etcdctl_in_pod endpoint health 2>&1 | sed 's/^/  /'; then healthy=0; fi
        else
            echo "  [WARN] etcd pod not found"
            healthy=0
        fi
        echo ""
        echo "== Certificates =="
        kubeadm certs check-expiration 2>&1 | sed 's/^/  /' || true
    fi

    echo ""
    echo "== Security baseline (advisory - does not affect the result) =="
    report_hardening_status
    if n=$(security_updates_count); then
        if [ "$n" -gt 0 ]; then
            echo "  [warn] security updates: $n pending (install security updates)"
        else
            echo "  [ok] security updates: none pending"
        fi
    else
        echo "  [warn] security updates: count unavailable (no apt-get/dnf or query failed)"
    fi
    echo ""
    echo "== Version / EOL =="
    report_version_marks

    echo ""
    if [ "$healthy" -eq 1 ]; then
        echo "[ok] cluster looks healthy"
        echo "[STATUS] ok"
    else
        echo "[WARN] issues found, see [WARN] lines above"
        echo "[STATUS] failed"
        exit 1
    fi
}

# ============================================================
# drain / uncordon —— 节点维护
# ============================================================
do_drain() {
    need_root
    setup_kube
    local node="" force=0
    while [ $# -gt 0 ]; do
        case $1 in
            -y)     ASSUME=1 ;;
            --force) force=1 ;;
            -*)     die "drain: unknown option $1 (usage: drain NODE [--force] [-y])" ;;
            *)      node=$1 ;;
        esac
        shift
    done
    [ -n "$node" ] || die "drain: NODE required (usage: drain NODE [--force] [-y])"
    kubectl get node "$node" >/dev/null 2>&1 || die "node '$node' not found"

    if [ "$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}')" = "true" ]; then
        echo "[ok] node '$node' already cordoned, skip cordon"
        echo "[STATUS] skipped"
    else
        kubectl cordon "$node"
        echo "[ok] node '$node' cordoned"
    fi

    confirm_word drain "drain evicts all non-DaemonSet pods from '$node' (workloads move to other nodes)"
    # --timeout=5m（手册第四/八节）：被 PDB 卡住的 drain 在 5 分钟后显式失败，
    # 而不是挂死整台流程（卡住时查 kubectl get pdb -A）
    local drain_opts=(--ignore-daemonsets --delete-emptydir-data --timeout=5m)
    if [ "$force" = "1" ]; then drain_opts+=(--force); fi
    kubectl drain "$node" "${drain_opts[@]}"
    echo "[ok] node '$node' drained"
    echo "[STATUS] changed"
}

do_uncordon() {
    need_root
    setup_kube
    local node=""
    while [ $# -gt 0 ]; do
        case $1 in
            -*) die "uncordon: unknown option $1 (usage: uncordon NODE)" ;;
            *)  node=$1 ;;
        esac
        shift
    done
    [ -n "$node" ] || die "uncordon: NODE required"
    kubectl get node "$node" >/dev/null 2>&1 || die "node '$node' not found"

    if [ "$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}')" != "true" ]; then
        echo "[ok] node '$node' already schedulable"
        echo "[STATUS] skipped"
    else
        kubectl uncordon "$node"
        echo "[ok] node '$node' is schedulable again"
        echo "[STATUS] changed"
    fi
}

# ============================================================
# 控制面兼跑业务（机器不够时的经典玩法：单节点集群/小集群让 master 也调度业务 Pod）
# 原理: kubeadm 默认给控制面打 node-role.kubernetes.io/control-plane:NoSchedule 污点，
# 业务 Pod 不会往上调；去污点 = 控制面兼当 worker，加回污点 = 恢复纯控制面。
# 凭据: admin.conf 或 KUBECONFIG（控制面默认有）
# ============================================================
current_node() {
    hostname
}

taint_keys() { # 输出本节点全部污点键（空格分隔）
    kubectl get node "$(current_node)" -o jsonpath='{.spec.taints[*].key}' 2>/dev/null
}

do_workload_on() {
    need_root
    setup_kube
    local node; node=$(current_node)
    kubectl get node "$node" >/dev/null 2>&1 || die "node '$node' not found"

    if taint_keys | grep -q 'node-role.kubernetes.io/control-plane'; then
        # 新旧两代污点键一并去（老集群可能还挂着 master:NoSchedule）
        kubectl taint node "$node" node-role.kubernetes.io/control-plane:NoSchedule- >/dev/null 2>&1 || true
        kubectl taint node "$node" node-role.kubernetes.io/master:NoSchedule- >/dev/null 2>&1 || true
        echo "[ok] control plane '$node' now schedules workload pods (acts as worker too)"
        echo "[STATUS] changed"
    else
        echo "[ok] control plane already allows workloads"
        echo "[STATUS] skipped"
    fi
}

do_workload_off() {
    need_root
    setup_kube
    local node; node=$(current_node)
    kubectl get node "$node" >/dev/null 2>&1 || die "node '$node' not found"

    if taint_keys | grep -q 'node-role.kubernetes.io/control-plane'; then
        echo "[ok] control plane already isolated (taint present)"
        echo "[STATUS] skipped"
    else
        kubectl taint node "$node" node-role.kubernetes.io/control-plane:NoSchedule:NoSchedule
        echo "[ok] control plane '$node' re-tainted: workload pods will not schedule here"
        echo "[STATUS] changed"
    fi
}

# ============================================================
# 集群冒烟测试：调度 / Service(NodePort) / DNS 一键验证
# 全程自动创建+清理测试资源（k8s-smoke-* 前缀），约 1-3 分钟
# ============================================================

# 从 hosts.toml 提取 [host."..."] 里的 mirror URL（保序去重）
smoke_hosts_mirrors() {
    local f="$1"
    [ -r "$f" ] || return 0
    awk -F'"' '/^[[:space:]]*\[host\."[^"]+"\]/ { print $2 }' "$f" | awk '!seen[$0]++'
}

# 从 ctr --debug 输出里按出现顺序提取 containerd 实际尝试的 host（去重）
smoke_trace_hosts() {
    awk '
        /trying host/ {
            if (match($0, /host="[^"]+"/)) {
                h = substr($0, RSTART + 6, RLENGTH - 7)
            } else if (match($0, /https?:\/\/[^[:space:]"'"'"',]+/)) {
                h = substr($0, RSTART, RLENGTH)
            } else {
                h = ""
            }
            if (h != "" && !seen[h]++) print h
        }
    '
}

# 镜像来源追踪：确认 kubelet 拉 docker.io 短名（nginx:1.31-alpine）到底走没走私服。
# Pod 的 Pulled 事件只显示规范名，不能据此判断 mirror；containerd 在 mirror 失败时
# 还会静默回退 registry-1.docker.io。这里用 ctr --debug 复现一次解析并打印
# containerd 实际尝试的 host 顺序（同时预热镜像缓存，减少冷拉取导致的冒烟超时）。
# $1=镜像引用（可空，默认 docker.io/library/$SMOKE_IMAGE）
smoke_image_source() {
    local ref="${1:-docker.io/library/$SMOKE_IMAGE}"
    local cfg="${CONTAINERD_CONFIG:-/etc/containerd/config.toml}"
    local certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
    local host="docker.io" name="$ref" first repo tag cp_line cp_val

    case "$ref" in
        */*)
            first="${ref%%/*}"
            case "$first" in
                *.*|*:*|localhost) host="$first"; name="${ref#*/}" ;;
            esac
            ;;
    esac
    repo="${name%:*}"
    tag="${name##*:}"
    [ "$tag" != "$name" ] || tag="latest"
    case "$repo" in */*) ;; *) repo="library/$repo" ;; esac

    echo "--- smoke image source ($ref) ---"
    if ! command -v ctr >/dev/null 2>&1; then
        echo "[warn] ctr not found; cannot trace image source (install containerd/cri-tools)"
        return 0
    fi
    cp_line=$(grep -m1 -E '^[[:space:]]*config_path[[:space:]]*=' "$cfg" 2>/dev/null || true)
    cp_val="${cp_line#*=}"
    cp_val="${cp_val%%#*}"
    cp_val=$(printf '%s' "$cp_val" | tr -d '[:space:]"\047')
    echo "[info] containerd config_path: ${cp_val:-<unset>} (from $cfg)"
    if [ -z "$cp_val" ]; then
        echo "[warn] config_path empty -> $certs_dir/*/hosts.toml is NOT used (run containerd-config)"
        return 0
    fi
    local hosts_file="$certs_dir/$host/hosts.toml"
    local -a mirrors=()
    local m
    while IFS= read -r m; do
        [ -n "$m" ] && mirrors+=("$m")
    done < <(smoke_hosts_mirrors "$hosts_file")
    if [ "${#mirrors[@]}" -eq 0 ]; then
        echo "[warn] no [host.\"...\"] mirror in $hosts_file — kubelet will pull $ref directly from $host"
        return 0
    fi
    echo "[info] $host mirrors (in order): ${mirrors[*]}"

    # 逐个探测 mirror 是否能提供该镜像的 manifest（内网地址绕开代理，与 registry-client 同口径）
    local code
    for m in "${mirrors[@]}"; do
        local curl_args=(--noproxy '*')
        case "$m" in
            *://10.*|*://172.1[6-9].*|*://172.2[0-9].*|*://172.3[01].*|*://192.168.*|*://127.*) ;;
            *) curl_args=() ;;
        esac
        code=$(curl "${curl_args[@]}" --connect-timeout 3 --max-time 8 -s -o /dev/null \
            -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
            -w '%{http_code}' "$m/v2/$repo/manifests/$tag" 2>/dev/null || true)
        if [ "$code" = "200" ]; then
            echo "[ok] mirror $m serves $ref (manifest HTTP 200)"
        else
            echo "[warn] mirror $m manifest probe -> HTTP ${code:-none} (ctr debug below is authoritative)"
        fi
    done

    # ctr 是客户端出网：代理从 /etc/environment 现读（GUI 长连接会话变量是旧快照）
    local env_file="${ENV_PROXY_FILE:-/etc/environment}"
    local sys_proxy="" sys_noproxy=""
    if [ -r "$env_file" ]; then
        sys_proxy=$(grep -m1 -E '^https_proxy=' "$env_file" || true)
        [ -n "$sys_proxy" ] || sys_proxy=$(grep -m1 -E '^http_proxy=' "$env_file" || true)
        sys_proxy=$(printf '%s' "${sys_proxy#*=}" | tr -d '"\047')
        sys_noproxy=$(grep -m1 -E '^no_proxy=' "$env_file" || true)
        sys_noproxy=$(printf '%s' "${sys_noproxy#*=}" | tr -d '"\047')
    fi
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
    [ -n "$sys_noproxy" ] && np="$np,$sys_noproxy"
    echo "[info] $env_file no_proxy: ${sys_noproxy:-<unset>} (proxy: $([ -n "$sys_proxy" ] && echo set || echo none))"
    case "$sys_noproxy" in
        *192.168.0.0/16*|*192.168.*) ;;
        *) echo "[warn] $env_file no_proxy lacks RFC1918 CIDRs: internal private registry pulls may hit the outbound proxy (502); run proxy apply to fix" ;;
    esac

    # ctr 2.x 的 --hosts-dir 是 'images pull' 子命令旗标，不是全局旗标
    local trace="" rc=0
    trace=$(env http_proxy="$sys_proxy" https_proxy="$sys_proxy" \
        no_proxy="$np" NO_PROXY="$np" \
        ctr --debug -n k8s.io images pull --hosts-dir "$certs_dir" "$ref" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$trace" | grep -qE 'unknown flag|flag provided but not defined'; then
        rc=0
        trace=$(env http_proxy="$sys_proxy" https_proxy="$sys_proxy" \
            no_proxy="$np" NO_PROXY="$np" \
            ctr --debug -n k8s.io images pull "$ref" 2>&1) || rc=$?
    fi
    echo "--- ctr --debug raw trace (first 40 lines) ---"
    printf '%s\n' "$trace" | awk '{ if (n++ < 40) print "    " $0 } END { exit 0 }'
    local hosts_tried hit=""
    hosts_tried=$(printf '%s\n' "$trace" | smoke_trace_hosts | tr '\n' ' ')
    if [ -n "$hosts_tried" ]; then
        echo "[info] containerd tried hosts (in order): $hosts_tried"
        for m in "${mirrors[@]}"; do
            case " $hosts_tried " in *" $m "*) hit="$m"; break ;; esac
        done
        if [ -n "$hit" ]; then
            echo "[ok] configured mirror reached by containerd: $hit"
        else
            echo "[warn] no configured mirror was tried by containerd; pull went directly to $host"
        fi
    elif [ "$rc" -eq 0 ]; then
        echo "[info] ctr pull succeeded; this ctr version does not emit 'trying host' debug lines"
    else
        echo "[warn] ctr did not report 'trying host' (rc=$rc); check raw trace for hosts.toml errors"
    fi
    if [ "$rc" -eq 0 ]; then
        echo "[ok] $ref pre-pulled into k8s.io namespace (warms smoke-test cache)"
    else
        echo "[warn] ctr debug pull failed (rc=$rc); see trace above"
    fi
}

# 解析 busybox nslookup 输出：只认 Name: 之后的 Address 行，
# 避免把 Server 的 "Address: 10.96.0.10:53" 误当解析成功
smoke_dns_resolved() {
    awk '
        /^[[:space:]]*Name:/ { name = 1; next }
        name && /^[[:space:]]*Address([[:space:]]+[0-9]+)?:[[:space:]]*10\.[0-9]+\.[0-9]+\.[0-9]+/ { ok = 1 }
        END { exit(ok ? 0 : 1) }
    '
}

# DNS 判定独立成函数（可单测）。查询必须用集群内 FQDN：kubeadm 默认 Corefile 的
# kubernetes 插件只对 cluster.local 区域权威，裸名 kubernetes.default 会经 forward
# 落到上游公网 DNS 吃 NXDOMAIN（f2 实测：CoreDNS 明明健康却误报 DNS 失败），
# 不能当 CoreDNS 健康判据。失败时打完整诊断并清场，由调用方 die。
smoke_dns_check() {
    smoke_prepull "docker.io/library/$SMOKE_DNS_IMAGE"
    kubectl run k8s-smoke-dns --image="$SMOKE_DNS_IMAGE" --restart=Never \
        -- nslookup kubernetes.default.svc.cluster.local >/dev/null 2>&1 || true
    kubectl wait --for=condition=ready pod/k8s-smoke-dns --timeout=60s >/dev/null 2>&1 || true
    local dns_out
    dns_out=$(kubectl logs k8s-smoke-dns 2>/dev/null || true)
    if printf '%s\n' "$dns_out" | smoke_dns_resolved; then
        echo "[ok] dns: kubernetes.default.svc.cluster.local resolved (CoreDNS working)"
        return 0
    fi
    echo "[FAIL] dns test: kubernetes.default.svc.cluster.local not resolved (CoreDNS pod Running?)"
    echo "--- CoreDNS pods / service ---"
    kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide 2>&1 || true
    kubectl -n kube-system get svc kube-dns -o wide 2>&1 || true
    echo "--- CoreDNS logs (tail 30) ---"
    kubectl -n kube-system logs -l k8s-app=kube-dns --tail=30 --prefix=true 2>&1 || true
    echo "--- CoreDNS Corefile / RBAC ---"
    kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' 2>&1 || true
    echo ""
    # 多资源 get 用斜杠形式：裸排会把中间的 clusterrolebinding 当成 clusterrole 的
    # 名字去查（AGENTS.md「kubectl 多资源」同坑，get 与 delete 同理）
    kubectl get clusterrole/system:coredns clusterrolebinding/system:coredns 2>&1 || true
    echo "--- k8s-smoke-dns pod / logs / events ---"
    kubectl get pod k8s-smoke-dns -o wide 2>&1 || true
    printf '%s\n' "$dns_out" | sed '/^$/d' | tail -n 15 || true
    kubectl describe pod k8s-smoke-dns 2>/dev/null | sed -n '/Events:/,$p' | tail -n 10 || true
    smoke_cleanup
    return 1
}

# 静默预拉镜像到 k8s.io 命名空间（代理从 /etc/environment 现读，避免冷拉取拖慢冒烟；
# ctr 是客户端出网，默认不读 containerd 的 hosts.toml，需显式 --hosts-dir 才走私服/加速器）
smoke_prepull() {
    local ref="$1" env_file="${ENV_PROXY_FILE:-/etc/environment}" sp="" sn=""
    local certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
    command -v ctr >/dev/null 2>&1 || return 0
    if [ -r "$env_file" ]; then
        sp=$(grep -m1 -E '^https_proxy=' "$env_file" || true)
        [ -n "$sp" ] || sp=$(grep -m1 -E '^http_proxy=' "$env_file" || true)
        sp=$(printf '%s' "${sp#*=}" | tr -d '"\047')
        sn=$(grep -m1 -E '^no_proxy=' "$env_file" || true)
        sn=$(printf '%s' "${sn#*=}" | tr -d '"\047')
    fi
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
    [ -n "$sn" ] && np="$np,$sn"
    # 失败不能吞：冒烟「拉镜像慢」慢在哪一步，要能从终端和日志里看出来
    local out="" rc=0 choice
    local -a pull_opts=()
    # ctr 2.x 才有 --hosts-dir；老版本退回直连原仓库，与 smoke_image_source 同口径
    for choice in "--hosts-dir $certs_dir" ""; do
        pull_opts=()
        if [ -n "$choice" ]; then
            read -r -a pull_opts <<< "$choice"
        fi
        rc=0
        out=$(env http_proxy="$sp" https_proxy="$sp" no_proxy="$np" NO_PROXY="$np" \
            ctr -n k8s.io images pull "${pull_opts[@]}" "$ref" 2>&1) || rc=$?
        if [ "$rc" -eq 0 ] || ! printf '%s\n' "$out" | grep -qE 'unknown flag|flag provided but not defined'; then
            break
        fi
    done
    if [ "$rc" -ne 0 ]; then
        echo "[warn] prepull $ref failed; smoke-test will pull it the slow way: $(printf '%s\n' "$out" | tail -n 2 | tr '\n' ' ')"
    fi
}

# 等待期间不会自愈的 Pod / 调度状态：命中即早退，避免空耗到 SMOKE_WAIT_SECS。
# ContainerCreating / Pulling / Pending 属于「仍在进展」，不在这里判死。
smoke_fatal_reason() {
    local deploy="$1" reasons sched
    reasons=$(kubectl get pods -l "app=$deploy" --no-headers \
        -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.state.waiting.reason}{"\n"}{end}{end}' \
        2>/dev/null || true)
    local fatal
    fatal=$(printf '%s\n' "$reasons" | awk '
        /^(ImagePullBackOff|ErrImagePull|InvalidImageName|CreateContainerConfigError)$/ {
            if (!found++) print $0
        }
        END { exit 0 }
    ')
    if [ -n "$fatal" ]; then
        printf '%s\n' "$fatal"
        return 0
    fi
    sched=$(kubectl describe deployment "$deploy" 2>/dev/null | awk '
        /0\/[0-9]+ nodes are available|FailedScheduling/ {
            if (!found++) print "scheduling failed: " $0
        }
        END { exit 0 }
    ' || true)
    if [ -n "$sched" ]; then
        printf '%s\n' "$sched"
        return 0
    fi
    return 1
}

# 等 deployment available：每轮 kubectl wait 2s 是 watch 语义，条件达成立刻返回，
# 就绪快时不会浪费预设上限；只有不可自愈的错误才提前中止。
smoke_wait_available() {
    local deploy="$1" timeout="$2" waited=0 fatal
    while [ "$waited" -lt "$timeout" ]; do
        if kubectl wait --for=condition=available --timeout=2s "deployment/$deploy" >/dev/null 2>&1; then
            return 0
        fi
        if fatal=$(smoke_fatal_reason "$deploy"); then
            echo "[ERROR] fail-fast: $fatal" >&2
            return 1
        fi
        waited=$((waited + 2))
    done
    return 1
}

smoke_cleanup() {
    # 注意：不同资源类型必须分条 delete（空格混写会把后续类型名当成前一类资源的名字）
    log_swallow "smoke cleanup svc" kubectl delete svc k8s-smoke-hello --ignore-not-found
    log_swallow "smoke cleanup deployment" kubectl delete deployment k8s-smoke-hello --ignore-not-found
    log_swallow "smoke cleanup pod" kubectl delete pod k8s-smoke-dns --ignore-not-found
}

do_smoke_test() {
    need_root
    setup_kube
    smoke_cleanup   # 清理上次运行可能的残留（幂等：强杀/超时的运行清不干净）
    echo "=== K8s 冒烟测试：调度 / Service / DNS ==="

    # 0. 插件保障：恢复自中途夭折 init 的集群可能缺 kube-proxy/CoreDNS（幂等补齐）
    if ! kubectl -n kube-system get ds kube-proxy >/dev/null 2>&1; then
        echo "[fix] kube-proxy 缺失（疑似 init 中途夭折过）→ kubeadm init phase addon all 补齐"
        if command -v kubeadm >/dev/null 2>&1; then
            log_swallow "kubeadm addon all" kubeadm init phase addon all
        fi
    fi

    # 1. 节点与部署
    local nodes
    nodes=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
    [ "$nodes" -ge 1 ] || die "no nodes in cluster"
    echo "[1/5] nodes: $nodes"
    # 镜像来源追踪 + 预热：日志里直接给出 containerd 实际尝试的 host 顺序，
    # 不用猜「有没有走私服」；ctr 预热也能吃掉冷拉取时间，避免误判超时
    smoke_image_source
    kubectl create deployment k8s-smoke-hello --image="$SMOKE_IMAGE" --replicas=2 >/dev/null
    kubectl expose deployment k8s-smoke-hello --port=80 --type=NodePort >/dev/null

    # 2. 等 Pod Ready（watch 语义即就绪即返回；不可自愈的错误早退，不空耗到上限）
    echo "[2/5] waiting deployment available (max ${SMOKE_WAIT_SECS}s)..."
    if smoke_wait_available k8s-smoke-hello "$SMOKE_WAIT_SECS"; then
        echo "[ok] scheduling: deployment 2/2 available"
    else
        echo "--- 集群现状（排查用）---"
        kubectl get nodes -o wide 2>&1 | head -6 || true
        kubectl get pods -A 2>&1 | grep -viE 'Running|Completed' | head -10 || true
        kubectl describe deployment k8s-smoke-hello 2>/dev/null | tail -5 || true
        echo "--- flannel 实际镜像 ---"
        kubectl -n kube-flannel get ds kube-flannel-ds \
            -o jsonpath='{range .spec.template.spec.initContainers[*]}{.name}: {.image}{"\n"}{end}{range .spec.template.spec.containers[*]}{.name}: {.image}{"\n"}{end}' 2>/dev/null || true
        echo ""
        echo "--- 未就绪 Pod 事件（定位 ImagePullBackOff/调度失败）---"
        local ns pod
        for ns in kube-flannel kube-system default; do
            while read -r pod; do
                [ -n "$pod" ] || continue
                echo "--- describe ${ns}/${pod} ---"
                kubectl -n "$ns" describe pod "$pod" 2>/dev/null \
                    | sed -n '/Events:/,$p' | tail -n 12 || true
            done < <(kubectl -n "$ns" get pods --no-headers 2>/dev/null \
                | awk '$3 !~ /^(Running|Completed|Succeeded)$/ {print $1}' | head -n 2)
        done
        echo "--- 常见原因: 节点 NotReady（CNI/镜像未就绪）/ ImagePullBackOff（镜像源不可达）---"
        echo "--- 镜像来源见上方 'smoke image source'（或单独跑: bash $0 image-source）---"
        smoke_cleanup
        die "pods not ready (max ${SMOKE_WAIT_SECS}s; see fail-fast / diagnostics above)"
    fi

    # 3. NodePort 连通性（--noproxy：内网地址必须直连，不能进代理）
    local port nip code
    port=$(kubectl get svc k8s-smoke-hello -o jsonpath='{.spec.ports[0].nodePort}')
    nip=$(hostname -i 2>/dev/null | awk '{print $1}')
    code=$(curl --noproxy '*' --connect-timeout 5 --max-time 15 -s -o /dev/null \
        -w '%{http_code}' "http://${nip}:${port}/" || true)
    if [ "$code" = "200" ]; then
        echo "[ok] service: http://${nip}:${port} -> HTTP 200"
    else
        echo "[FAIL] service NodePort test: got '${code:-none}' from http://${nip}:${port}"
        echo "       hint: kube-proxy 是否运行（上面 [fix] 应已补齐）？ 重试或检查 iptables"
        smoke_cleanup
        die "NodePort test failed"
    fi

    # 4. DNS（busybox 解析集群内域名 = CoreDNS 工作正常）
    if ! smoke_dns_check; then
        die "dns test failed"
    fi

    # 5. 清理测试资源
    smoke_cleanup
    echo ""
    echo "=== [ok] 冒烟测试全部通过：调度 / Service / DNS 均正常 ==="
    echo "[STATUS] ok"
}

# ============================================================
# 应用级排查（pods/describe/logs 只读 + delete 删除）
# 凭据: admin.conf 或 KUBECONFIG（与 drain/uncordon 同口径）
# ============================================================
do_pods() {
    need_root
    setup_kube
    local ns=""
    while [ $# -gt 0 ]; do
        case $1 in
            -n) ns=$2; shift ;;
            *)  die "pods: unknown option $1 (usage: pods [-n NS])" ;;
        esac
        shift
    done
    if [ -n "$ns" ]; then
        kubectl get pods -n "$ns" -o wide
    else
        kubectl get pods -A -o wide
    fi
    echo "[STATUS] ok"
}

do_describe() {
    need_root
    setup_kube
    local type="" name="" ns=""
    while [ $# -gt 0 ]; do
        case $1 in
            -n) ns=$2; shift ;;
            -*) die "describe: unknown option $1 (usage: describe TYPE NAME [-n NS]; type like pod|svc|deploy|node)" ;;
            *)  if [ -z "$type" ]; then type=$1
                elif [ -z "$name" ]; then name=$1
                else die "describe: too many arguments (usage: describe TYPE NAME [-n NS])"
                fi ;;
        esac
        shift
    done
    [ -n "$type" ] || die "describe: TYPE and NAME required (usage: describe TYPE NAME [-n NS])"
    [ -n "$name" ] || die "describe: NAME required (usage: describe TYPE NAME [-n NS])"

    local -a nsarg=()
    [ -n "$ns" ] && nsarg+=(-n "$ns")
    kubectl describe "$type" "$name" "${nsarg[@]+${nsarg[@]}}"
    echo "[STATUS] ok"
}

do_logs() {
    need_root
    setup_kube
    local pod="" ns="" ctr="" tail=200 previous=0
    while [ $# -gt 0 ]; do
        case $1 in
            -n)         ns=$2; shift ;;
            -c)         ctr=$2; shift ;;
            --tail)     tail=$2; shift ;;
            --previous) previous=1 ;;
            -f)         die "logs: follow mode (-f) never ends; tail it live on the node: kubectl logs -f POD" ;;
            -*)         die "logs: unknown option $1 (usage: logs POD [-n NS] [-c CTR] [--tail N] [--previous])" ;;
            *)          pod=$1 ;;
        esac
        shift
    done
    [ -n "$pod" ] || die "logs: POD required (usage: logs POD [-n NS] [-c CTR] [--tail N] [--previous])"
    case "$tail" in ''|*[!0-9]*) die "logs: --tail expects a number" ;; esac

    local -a arg=()
    [ -n "$ns" ] && arg+=(-n "$ns")
    [ -n "$ctr" ] && arg+=(-c "$ctr")
    [ "$previous" -eq 1 ] && arg+=(--previous)
    # 默认截尾: GUI/审计日志里跑不动的常驻流没有意义，实时跟要看现场
    kubectl logs "$pod" --tail="$tail" "${arg[@]+${arg[@]}}"
    echo "[STATUS] ok"
}

do_delete() {
    need_root
    setup_kube
    local type="" name="" ns=""
    while [ $# -gt 0 ]; do
        case $1 in
            -y) ASSUME=1 ;;
            -n) ns=$2; shift ;;
            -*) die "delete: unknown option $1 (usage: delete TYPE NAME [-n NS] [-y])" ;;
            *)  if [ -z "$type" ]; then type=$1
                elif [ -z "$name" ]; then name=$1
                else die "delete: too many arguments (usage: delete TYPE NAME [-n NS] [-y])"
                fi ;;
        esac
        shift
    done
    [ -n "$type" ] || die "delete: TYPE and NAME required (usage: delete TYPE NAME [-n NS] [-y])"
    [ -n "$name" ] || die "delete: NAME required (usage: delete TYPE NAME [-n NS] [-y])"
    confirm_word delete "'$type/$name'${ns:+ in namespace $ns} will be DELETED (pods under it are terminated)"
    local -a nsarg=()
    [ -n "$ns" ] && nsarg+=(-n "$ns")
    kubectl delete "$type" "$name" "${nsarg[@]+${nsarg[@]}}"
    echo "[ok] delete requested for $type/$name"
    echo "[STATUS] changed"
}

# ============================================================
# etcd 备份 / 校验 / 恢复（仅控制面）
# ============================================================
do_etcd_backup() {
    need_root
    need_control_plane
    local dir="$BACKUP_DIR_DEFAULT" keep=$KEEP_DEFAULT tag=""
    while [ $# -gt 0 ]; do
        case $1 in
            -k) keep=$2; shift ;;
            --pre-upgrade) tag="-pre-upgrade" ;;
            -*) die "etcd-backup: unknown option $1 (usage: etcd-backup [DIR] [-k N] [--pre-upgrade])" ;;
            *)  dir=$1 ;;
        esac
        shift
    done
    case "$keep" in ''|*[!0-9]*) die "etcd-backup: -k expects a number" ;; esac

    local pod tmp out
    pod=$(etcd_pod)
    [ -n "$pod" ] || die "etcd static pod not found (is the control plane healthy?)"
    mkdir -p "$dir"

    # hostPath /var/lib/etcd: Pod 里写就是宿主机上写，省掉 kubectl cp（etcd 镜像里没有 tar）
    tmp="${ETCD_DATA_DIR:-/var/lib/etcd}/k8s-ops-snapshot.db"
    echo "Saving etcd snapshot via pod $pod -> $tmp ..."
    etcdctl_in_pod snapshot save "$tmp" >/dev/null
    echo "Verifying snapshot ..."
    # snapshot status 在 etcd 3.6+ 属 etcdutl（etcdctl 已移除），探测后执行
    snapshot_cmd_in_pod snapshot status "$tmp"

    out="$dir/etcd-snapshot${tag}-$(date +%Y%m%d-%H%M%S).db"
    mv "$tmp" "$out"
    echo "[ok] snapshot saved: $out ($(du -h "$out" | awk '{print $1}'))"

    # 保留最新 keep 份。pre-upgrade 标记的快照不参与轮转（改进文档 §7.3-6）：
    # 那是升级前手动点名的回滚依赖，手册 4.3 要求批次之间留观察窗口，
    # 这期间照常做的日常备份不能把它挤掉。
    # find -printf 按 mtime 倒序（GNU find，替代 ls|grep；无匹配时输出为空）
    local old
    old=$(find "$dir" -maxdepth 1 -name 'etcd-snapshot-*.db' ! -name '*-pre-upgrade-*' \
        -printf '%T@\t%p\n' 2>/dev/null | LC_ALL=C sort -rn | cut -f2- | tail -n +$((keep + 1))) || true
    if [ -n "$old" ]; then
        echo "Removing old snapshots (keeping $keep):"
        echo "$old" | sed 's/^/  /'
        rm -f $old
    fi
    echo "[ok] done, keeping $keep newest snapshots in $dir"
    echo "[STATUS] changed"
}

do_etcd_verify() {
    need_root
    need_control_plane
    local file=""
    while [ $# -gt 0 ]; do
        case $1 in
            -*) die "etcd-verify: unknown option $1 (usage: etcd-verify FILE)" ;;
            *)  file=$1 ;;
        esac
        shift
    done
    [ -n "$file" ] && [ -f "$file" ] || die "etcd-verify: snapshot file not found: $file"

    local pod tmp
    pod=$(etcd_pod)
    [ -n "$pod" ] || die "etcd static pod not found"
    tmp=/var/lib/etcd/k8s-ops-verify.db
    cp -a "$file" "$tmp"
    snapshot_cmd_in_pod snapshot status "$tmp"
    rm -f "$tmp"
    echo "[ok] snapshot is valid"
    echo "[STATUS] ok"
}

do_etcd_restore() {
    local manifests="${K8S_MANIFESTS_DIR:-/etc/kubernetes/manifests}"
    need_root
    need_control_plane
    local file="" force=0
    while [ $# -gt 0 ]; do
        case $1 in
            -y)     ASSUME=1 ;;
            --force) force=1 ;;
            -*)     die "etcd-restore: unknown option $1 (usage: etcd-restore FILE [-y] [--force])" ;;
            *)      file=$1 ;;
        esac
        shift
    done
    [ -n "$file" ] && [ -f "$file" ] || die "etcd-restore: snapshot file not found: $file"

    local members
    members=$(etcd_pod_count)
    if [ "$members" -gt 1 ] && [ "$force" -ne 1 ]; then
        die "HA cluster detected ($members etcd members). Route A restore: EVERY control-plane node \
moves its manifests & restores from the SAME snapshot (own --name/peer-url), ALL nodes' etcd.yaml \
go back BEFORE endpoint health. Pass --force only if you know this procedure."
    fi

    confirm_word restore "this will STOP the control plane on this node, wipe /var/lib/etcd and restore from: $file"

    local ts mdir old_data tmp img mnt etcd_bin
    ts=$(date +%Y%m%d-%H%M%S)
    # 清单备份目录从 manifests 路径派生（K8S_MANIFESTS_DIR 可覆盖，测试用）
    mdir="${manifests}.bak-$ts"
    old_data="/var/lib/etcd.bak-$ts"
    tmp=/var/lib/etcd/k8s-ops-restore.db

    # 1. 快照就位 + 运行中 Pod 校验（此刻 etcd 还活着；status 探测后执行，
    #    etcd 3.6+ 的 etcdctl 已无 snapshot status）
    cp -a "$file" "$tmp"
    [ -n "$(etcd_pod)" ] || die "etcd pod not found on this node"
    echo "Verifying snapshot ..."
    snapshot_cmd_in_pod snapshot status "$tmp" | sed 's/^/  /'

    # 2. 先移清单（kubelet 保持运行），等容器真正退出，再停 kubelet。
    #    静态 Pod 容器归 containerd 管：只停 kubelet 不会停容器，kubelet 感知到
    #    清单消失才会停掉对应容器。同步周期最长约 1 分钟，等待给足上限。
    echo "Moving static pod manifests out (kubelet still running) ..."
    mkdir -p "$mdir"
    mv "$manifests"/*.yaml "$mdir"/
    local running=1
    for _ in $(seq 1 60); do
        if ! pgrep -x kube-apiserver >/dev/null 2>&1 && ! pgrep -x etcd >/dev/null 2>&1; then
            running=0; break
        fi
        sleep 2
    done
    if [ "$running" -eq 1 ]; then
        die "static-pod containers still running after ~2min; check: crictl ps, /var/log/pods/"
    fi
    echo "Stopping kubelet (containers already exited) ..."
    systemctl stop kubelet

    # 3. 原样备份旧数据（恢复失败的退路）
    echo "Backing up current etcd data -> $old_data ..."
    mv /var/lib/etcd "$old_data"

    # 4. 从 etcd 镜像里取恢复二进制：优先 etcdutl（3.6+ 唯一支持 restore），退回
    #    etcdctl（3.5- 镜像）。etcdutl 恢复默认带 bump-revision/mark-compacted 防
    #    revision 回退坑 informer/watch 缓存（etcd 官方对 K8s 场景的建议）；
    #    3.5 的 etcdctl 不认识这两个 flag，不能带。
    img=$(grep -E '^[[:space:]]*image:' "$mdir/etcd.yaml" | head -1 | awk '{print $2}' | tr -d '"')
    [ -n "$img" ] || die "cannot find etcd image in $mdir/etcd.yaml"
    mnt=/var/lib/k8s-ops-img
    mkdir -p "$mnt"
    if ! ctr -n k8s.io images mount "$img" "$mnt" >/dev/null 2>&1; then
        rmdir "$mnt" 2>/dev/null || true
        die "ctr images mount failed for $img (is containerd running? is the image unpacked?)"
    fi
    # awk 读完全部输入、END 里输出：find 在整个镜像层上找文件、输出可能很长，
    # head -n1 会提前退出让 find 收 SIGPIPE(141)，在 pipefail 下炸掉整个脚本。
    # 命中顺序由目录遍历决定，不能赌一次 find 先给谁：3.6+ 镜像里 etcdutl/etcdctl
    # 并存时必须优先 etcdutl（3.6 起 etcdctl 已没有 snapshot restore）
    etcd_bin=$(find "$mnt" -type f \( -name etcdutl -o -name etcdctl \) 2>/dev/null \
        | awk '/\/etcdutl$/{u=$0} /\/etcdctl$/{if (c=="") c=$0} END{ if (u!="") print u; else print c }')
    case "$etcd_bin" in
        *etcdctl) log_warn "no etcdutl in image $img; falling back to etcdctl snapshot restore (etcd <= 3.5, no bump-revision flags)" ;;
    esac
    local restore_flags=()
    case "$etcd_bin" in
        *etcdutl) restore_flags=(--bump-revision 1000000000 --mark-compacted) ;;
    esac
    [ -n "$etcd_bin" ] || { ctr -n k8s.io images unmount "$mnt" >/dev/null 2>&1 || true; die "neither etcdutl nor etcdctl found inside image $img"; }

    # 5. 按快照重建数据目录——member 参数必须与清单一致，否则 etcd 拒绝启动
    echo "Restoring etcd data from snapshot ..."
    "$etcd_bin" snapshot restore "$tmp" \
        --data-dir=/var/lib/etcd-restored \
        --name "$(manifest_arg "$mdir/etcd.yaml" name)" \
        --initial-advertise-peer-urls "$(manifest_arg "$mdir/etcd.yaml" initial-advertise-peer-urls)" \
        --initial-cluster "$(manifest_arg "$mdir/etcd.yaml" initial-cluster)" \
        --initial-cluster-token "$(manifest_arg "$mdir/etcd.yaml" initial-cluster-token)" \
        ${restore_flags[@]+"${restore_flags[@]}"} >/dev/null
    ctr -n k8s.io images unmount "$mnt" >/dev/null 2>&1 || true
    rmdir "$mnt" 2>/dev/null || true
    rm -f "$tmp"

    mv /var/lib/etcd-restored /var/lib/etcd
    chmod 700 /var/lib/etcd

    # 6. 分段放回清单：先只放 etcd.yaml 让本成员起来（HA 集群要所有节点都放回
    #    etcd.yaml 后才有 quorum），确认 etcd 容器起来后再放其余清单
    echo "Restoring etcd manifest, starting kubelet ..."
    mv "$mdir/etcd.yaml" "$manifests"/
    systemctl start kubelet
    local etcd_up=0
    for _ in $(seq 1 24); do
        if pgrep -x etcd >/dev/null 2>&1; then etcd_up=1; break; fi
        sleep 5
    done
    if [ "$etcd_up" -eq 1 ]; then
        echo "[ok] local etcd container is up"
    else
        echo "[WARN] local etcd container not detected within 120s; check: crictl ps, /var/log/pods/"
        echo "       continuing anyway; previous data kept at: $old_data"
    fi

    # 7. 放回其余清单（apiserver/CM/scheduler）、拉起 kubelet、等控制面回来
    echo "Restoring remaining manifests, starting kubelet ..."
    mv "$mdir"/*.yaml "$manifests"/
    rmdir "$mdir"
    systemctl start kubelet

    local ok=0
    for _ in $(seq 1 24); do
        if kubectl get nodes >/dev/null 2>&1; then ok=1; break; fi
        sleep 5
    done
    if [ "$ok" -eq 1 ]; then
        echo "[ok] control plane is back"
    else
        echo "[WARN] apiserver not reachable within 120s; check: journalctl -u kubelet -f, /var/log/pods/"
    fi
    echo "[ok] etcd restored from: $file"
    echo "     previous data kept at: $old_data (delete it yourself once verified)"
    if [ "$members" -gt 1 ]; then
        echo "[WARN] HA route A: repeat this procedure on EVERY control-plane node (same snapshot,"
        echo "       each node its own --name/peer-url). All nodes must move manifests & restore"
        echo "       BEFORE any etcd.yaml goes back; endpoint health needs full quorum."
    fi
    echo "[STATUS] changed"
}

# ============================================================
# 证书（仅控制面；kubeadm 默认一年期，到期 apiserver 整体趴窝）
# ============================================================
do_certs_check() {
    need_root
    need_control_plane
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    kubeadm certs check-expiration
    echo "[ok] see EXPIRES column; renew 30+ days before expiry: sudo bash $0 certs-renew"
    echo "[STATUS] ok"
}

do_certs_renew() {
    need_root
    need_control_plane
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    while [ $# -gt 0 ]; do
        case $1 in
            -y) ASSUME=1 ;;
            *)  die "certs-renew: unknown option $1 (usage: certs-renew [-y])" ;;
        esac
        shift
    done
    confirm_word renew "all kubeadm certificates will be renewed and the control plane restarted (brief outage)"

    local bak
    bak="/etc/kubernetes/pki.bak-$(date +%Y%m%d-%H%M%S)"
    cp -a /etc/kubernetes/pki "$bak"
    echo "[ok] pki backed up to $bak"

    kubeadm certs renew all
    echo "Restarting kubelet (static pods pick up renewed certs) ..."
    systemctl restart kubelet
    for _ in $(seq 1 24); do
        if kubectl get nodes >/dev/null 2>&1; then break; fi
        sleep 5
    done
    kubeadm certs check-expiration
    echo "[ok] certificates renewed; apiserver reachable: $(kubectl get nodes >/dev/null 2>&1 && echo yes || echo NO - check journalctl -u kubelet)"
    echo "[STATUS] changed"
}

# ============================================================
# 升级（kubeadm 官方流程: 先装新 kubeadm -> apply/node -> 再装 kubelet/kubectl）
# ============================================================
do_upgrade_plan() {
    need_root
    need_control_plane
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    detect_pkg
    case "$PKG" in
        apt)  log_try "apt-get update" apt_get update -qq ;;
        dnf)  log_swallow "dnf makecache" dnf makecache -q ;;
        yum)  log_swallow "yum makecache" yum makecache -q ;;
    esac
    log_net "kubeadm upgrade plan" kubeadm upgrade plan
    echo "[ok] plan generated from current package index"
    echo "[STATUS] ok"
}

# 公共前置: 解析目标版本；系列缺省取当前系列。已最新则输出 skipped 提示并退出
resolve_upgrade_target() { # $1=series(可能为空) -> 设置全局 UP/FULL/CURRENT
    CURRENT=$(kubeadm version -o short)   # e.g. v1.37.2
    local series=$1
    if [ -z "$series" ]; then
        series=$(printf '%s' "${CURRENT#v}" | awk -F. '{print $1"."$2}')
        echo "No series given; using current series: v$series"
    fi
    # 不能写成 `resolve_series_version | { read ... }`：管道右侧是子 shell，
    # UP/FULL 赋值带不回当前 shell，set -u 下直接 unbound；用命令替换收结果
    local parsed
    if ! parsed=$(resolve_series_version "$series"); then
        die "no package found for series v$series (pkgs.k8s.io keeps only the last 3 minors)"
    fi
    read -r UP FULL <<<"$parsed"
    if [ "v$UP" = "$CURRENT" ]; then
        echo "[ok] already at latest patch of v$series ($CURRENT)"
        echo "[STATUS] skipped"
        exit 0
    fi
    # 装 kubeadm 包之前先拦（手册第八节、改进文档 §7.3-4）：本脚本是先装目标版本的
    # kubeadm、再 upgrade apply——传更低的系列会先把 kubeadm 降级，传跳过 minor 的
    # 系列会让 kubelet 先越过 apiserver，等 apply 失败已经晚了。官方只支持逐 minor 升级。
    local c1 c2 c3 t1 t2 t3
    c1=$(printf '%s' "${CURRENT#v}" | awk -F. '{print $1}')
    c2=$(printf '%s' "${CURRENT#v}" | awk -F. '{print $2}')
    c3=$(printf '%s' "${CURRENT#v}" | awk -F. '{print $3}')
    t1=$(printf '%s' "$UP" | awk -F. '{print $1}')
    t2=$(printf '%s' "$UP" | awk -F. '{print $2}')
    t3=$(printf '%s' "$UP" | awk -F. '{print $3}')
    if [ "${t1:-0}" -lt "${c1:-0}" ] \
        || { [ "$t1" -eq "$c1" ] && [ "${t2:-0}" -lt "${c2:-0}" ]; } \
        || { [ "$t1" -eq "$c1" ] && [ "$t2" -eq "$c2" ] && [ "${t3:-0}" -lt "${c3:-0}" ]; }; then
        die "refusing to downgrade: current $CURRENT -> target v$UP (kubeadm packages would be rolled back before 'upgrade apply' rejects it)"
    fi
    if [ "${t1:-0}" -gt "${c1:-0}" ] || [ "${t2:-0}" -gt "$((c2 + 1))" ]; then
        die "refusing to skip minors: current $CURRENT -> target v$UP (upgrade one minor at a time: v$c1.$c2 -> v$c1.$((c2 + 1)); see 'upgrade-precheck' before crossing)"
    fi
    echo "Target: v$UP (from $CURRENT)"
}

# 首控制面 = 按 Node 创建时间最早的 control-plane 节点（kubeadm init 的那台）。
# 查询失败/无凭据时输出空串，调用方据此跳过校验。awk NR==1 读完全部输入。
first_control_plane() {
    kubectl get nodes -l node-role.kubernetes.io/control-plane \
        -o custom-columns=N:.metadata.name,C:.metadata.creationTimestamp --no-headers 2>/dev/null \
        | LC_ALL=C sort -k2 | awk 'NR == 1 { print $1 }'
}

# 本集群 control-plane 节点数（查不到时输出空串，调用方据此跳过）。awk END 输出，读完全部输入。
control_plane_count() {
    kubectl get nodes -l node-role.kubernetes.io/control-plane --no-headers 2>/dev/null \
        | awk 'END { print NR }'
}

# 升级后验收（手册 4.3 每批验证点、改进文档 §7.3-9）：节点回到 Ready、kubelet 版本到位。
# 不通过返回非零——调用方以 [STATUS] failed 收尾，不打 changed（升级已发生但验收没过，
# 不能让队列当成功推进）。Ready 等待有界：最长 12 x 5s。sleep 在桩测试里是 no-op。
verify_node_after_upgrade() { # $1=node $2=target_upstream(如 1.38.2)
    local node=$1 want=$2 try=0 ready="" ok=0
    if ! has_cluster_access; then
        echo "[WARN] no cluster credentials; skipped post-upgrade acceptance (verify manually: kubectl get node $node -o wide)"
        return 0
    fi
    setup_kube
    while [ "$try" -lt 12 ]; do
        try=$((try + 1))
        ready=$(kubectl get node "$node" --no-headers 2>/dev/null | awk '{print $2}')
        case "$ready" in
            Ready|Ready,*) ok=1; break ;;
        esac
        sleep 5
    done
    if [ "$ok" -ne 1 ]; then
        echo "[fail] node $node not Ready after upgrade (status: ${ready:-unreachable}); check: kubectl get node $node -o wide, crictl ps, journalctl -u kubelet"
        return 1
    fi
    local ver
    ver=$(kubectl get node "$node" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null)
    if [ "$ver" != "v$want" ]; then
        echo "[fail] kubelet on $node reports ${ver:-<none>}, expected v$want (package upgraded but restart failed? check: systemctl status kubelet)"
        return 1
    fi
    echo "[ok] acceptance: $node Ready, kubelet v$want"
    return 0
}

do_upgrade_control() {
    need_root
    need_control_plane
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    detect_pkg
    local series=""
    while [ $# -gt 0 ] ; do
        case $1 in
            -k) series=$2; shift ;;
            -y) ASSUME=1 ;;
            *)  die "upgrade-control: unknown option $1 (usage: upgrade-control [-k SERIES] [-y])" ;;
        esac
        shift
    done
    resolve_upgrade_target "$series"

    # upgrade apply 只允许在第一个控制平面节点执行（其余控制面走 upgrade-node）
    local first_cp node
    node=$(uname -n)
    first_cp=$(first_control_plane)
    if [ -n "$first_cp" ] && [ "$first_cp" != "$node" ]; then
        die "this node ($node) is NOT the first control plane ($first_cp is). \
'kubeadm upgrade apply' runs on the first control plane only; other control-plane nodes \
should use 'upgrade-node' instead (see manual section 5.2)"
    fi

    confirm_word upgrade "control-plane components will be upgraded to v$UP (apiserver restarts, cluster version goes with it)"

    # 升级前先备份 /etc/kubernetes/pki（手册 9.3 手工路线要求）：一条 tar 的事，
    # 失败要在动任何东西之前停下
    local pki_dir pki_stamp
    pki_dir="${K8S_PKI_BACKUP_DIR:-/var/backups/k8s-pki}"
    pki_stamp=$(date +%Y%m%d-%H%M%S)
    mkdir -p "$pki_dir"
    echo "Backing up /etc/kubernetes/pki -> $pki_dir/pki-pre-upgrade-$pki_stamp.tar.gz ..."
    tar -C "${K8S_ETC_DIR:-/etc/kubernetes}" -czf "$pki_dir/pki-pre-upgrade-$pki_stamp.tar.gz" pki \
        || die "pki backup failed (check $pki_dir); nothing has been changed yet"
    log_chg "backup" "${K8S_ETC_DIR:-/etc/kubernetes}/pki" "$pki_dir/pki-pre-upgrade-$pki_stamp.tar.gz"

    # 升级前 etcd 快照（手册第三节：次版本必须、补丁建议；回滚唯一依赖）。
    # 带 --pre-upgrade 标记：不参与日常轮转，观察窗口内不会被例行备份挤掉
    echo "Backing up etcd before upgrade ..."
    do_etcd_backup --pre-upgrade

    echo "Running preflight: kubeadm upgrade plan ..."
    log_net "kubeadm upgrade plan" kubeadm upgrade plan

    echo "Installing kubeadm v$UP ..."
    install_k8s_pkgs "$FULL" kubeadm
    echo "Applying control-plane upgrade ..."
    log_net "kubeadm upgrade apply v$UP" kubeadm upgrade apply "v$UP" --yes

    # 控制面 kubelet 升级前先 drain（官方要求；CoreDNS 等负载可能在控制面节点上）
    if has_cluster_access; then
        if [ "$(control_plane_count)" = "1" ]; then
            echo "[WARN] single control-plane cluster: draining evicts CoreDNS, cluster DNS goes down until uncordon (expected here)"
        fi
        echo "Draining self before kubelet upgrade ..."
        kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=5m \
            || die "drain failed (check PDB: kubectl get pdb -A); if you stop here, remember \
'kubectl uncordon $node' to make the node schedulable again"
    else
        echo "[WARN] no cluster credentials; skipped drain (drain $node from the control plane first if needed)"
    fi

    echo "Installing kubelet/kubectl v$UP ..."
    install_k8s_pkgs "$FULL" kubelet kubectl
    systemctl daemon-reload   # kubeadm 重写了 kubelet 的单元/环境文件，不 reload 重启的还是旧配置
    systemctl restart kubelet

    if has_cluster_access; then
        echo "Uncordoning self ..."
        kubectl uncordon "$node" || true
    fi
    echo "[ok] control plane upgraded: $(kubeadm version -o short)"
    if ! verify_node_after_upgrade "$node" "$UP"; then
        echo "[STATUS] failed"
        exit 1
    fi
    kubectl get node "$node" -o wide 2>/dev/null || true
    echo "[STATUS] changed"
}

do_upgrade_node() {
    need_root
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    detect_pkg
    # 默认 drain：手册 4.2/5.2 的节点顺序就是 drain -> 升级 -> uncordon。
    # --no-drain 给单节点集群 / 不需要排空的场景；--drain 保留为兼容旧调用（现在默认就是 drain）
    local series="" drain=1
    while [ $# -gt 0 ]; do
        case $1 in
            -k)         series=$2; shift ;;
            -y)         ASSUME=1 ;;
            --drain)    : ;;
            --no-drain) drain=0 ;;
            *)          die "upgrade-node: unknown option $1 (usage: upgrade-node [-k SERIES] [--no-drain] [-y])" ;;
        esac
        shift
    done
    resolve_upgrade_target "$series"

    # 角色顺序（手册 5.1/5.2）：upgrade apply 只跑在首控制面（走 upgrade-control）；
    # 在首控制面上误跑 upgrade-node 会在 apply 之前动 kubeadm 包，直接拦下
    local node first_cp
    node=$(uname -n)
    if has_cluster_access && is_control_plane; then
        first_cp=$(first_control_plane)
        if [ -n "$first_cp" ] && [ "$first_cp" = "$node" ]; then
            die "this node ($node) is the FIRST control plane: run 'upgrade-control' here \
(apply must come before anything else); upgrade-node is for the other control planes and workers"
        fi
    fi
    confirm_word upgrade "kubelet/kubeadm on this node will be upgraded to v$UP (kubelet restarts, local pods rescheduled by the cluster)"

    if [ "$drain" -eq 1 ]; then
        if has_cluster_access; then
            echo "Draining self before upgrade ..."
            setup_kube
            kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=5m \
                || die "drain failed (check PDB: kubectl get pdb -A); fix it, or rerun with --no-drain"
        else
            echo "[WARN] drain is the default but there are no cluster credentials on this node (no admin.conf/KUBECONFIG);"
            echo "       skipping drain (drain this node from the control plane first if needed)"
        fi
    fi

    echo "Installing kubeadm v$UP ..."
    install_k8s_pkgs "$FULL" kubeadm
    echo "Running kubeadm upgrade node ..."
    kubeadm upgrade node
    echo "Installing kubelet/kubectl v$UP ..."
    install_k8s_pkgs "$FULL" kubelet kubectl
    systemctl daemon-reload   # kubeadm upgrade node 重写了 kubelet 的单元/环境文件
    systemctl restart kubelet

    if [ "$drain" -eq 1 ] && has_cluster_access; then
        echo "Uncordoning self ..."
        setup_kube
        kubectl uncordon "$node" || true
    fi
    echo "[ok] node upgraded: kubelet $(kubelet --version | awk '{print $2}')"
    if ! verify_node_after_upgrade "$node" "$UP"; then
        echo "[STATUS] failed"
        exit 1
    fi
    echo "[STATUS] changed"
}

# ============================================================
# upgrade-precheck —— 跨 minor 升级前的本机前置检查（只读，不改系统）
# ============================================================
# 手册 5.0 + 改进文档 §7.3-1/2/11：cgroup v2、时间同步、containerd 按【目标系列】分档、
# CRI 实测、CNI 在位、版本偏差（不降级/不跳 minor）、目标镜像清单、pause 对齐。
# 汇总表：每项检查什么 / 实际值 / 结论；终端打一遍，文件里由日志模块留全量。
# 弃用 API 没有离线检查手段，打印提示人工对照 release notes。
# 用法顺序（手册 5.0.1）：repo-switch -k <目标> -> upgrade-precheck -k <目标> -> upgrade-control
do_upgrade_precheck() {
    need_root
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found (upgrade-precheck runs on an existing node)"
    command -v containerd >/dev/null 2>&1 || die "containerd not found"
    command -v crictl >/dev/null 2>&1 || die "crictl not found"
    detect_pkg
    local series=""
    while [ $# -gt 0 ]; do
        case $1 in
            -k) series=$2; shift ;;
            *)  die "upgrade-precheck: unknown option $1 (usage: upgrade-precheck [-k SERIES])" ;;
        esac
        shift
    done
    local cur cur_series
    cur=$(kubeadm version -o short) || die "cannot read kubeadm version"   # e.g. v1.37.2
    cur_series=$(printf '%s' "${cur#v}" | awk -F. '{print $1"."$2}')
    [ -n "$series" ] || series=$cur_series
    local t_minor
    t_minor=$(printf '%s' "$series" | awk -F. '{print $2}')
    [[ "$t_minor" =~ ^[0-9]+$ ]] || die "cannot parse series '$series' (expected e.g. 1.38)"

    echo "== upgrade preflight: $cur -> v$series.x =="
    local fails=0 warns=0

    # 1) cgroup v2：K8s 1.35 起官方弃用 cgroup v1，kubelet 默认拒启
    local cg
    cg=$(stat -fc %T /sys/fs/cgroup 2>/dev/null) || true   # stat 失败 = 拿不到，按缺失报
    if [ "$cg" = "cgroup2fs" ]; then
        echo "[ok]   cgroup v2 : cgroup2fs"
    else
        echo "[fail] cgroup v2 : got '${cg:-unknown}'; kubelet >= 1.35 needs cgroup2fs (migrate to cgroup v2 first)"
        fails=$((fails + 1))
    fi

    # 2) 时间同步（口径同 do_precheck：证书有效期 / bootstrap token 都吃时钟偏差）
    if command -v timedatectl >/dev/null 2>&1; then
        if [ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" = "yes" ]; then
            echo "[ok]   time sync : NTP synchronized"
        else
            echo "[warn] time sync : not reported synchronized (check chrony/timesyncd)"
            warns=$((warns + 1))
        fi
    fi

    # 3) containerd 按目标系列分档（kubeadm >= 1.36 只配 containerd 2.x；不是按已装 kubeadm）
    local cv cmaj cmin need_desc cd_ok=0
    cv=$(containerd --version 2>/dev/null | awk 'NR==1 {print $3}' | tr -d ',v')   # "v1.7.27" -> 1.7.27
    cmaj=${cv%%.*}
    cmin=${cv#*.}; cmin=${cmin%%.*}
    if [ "$t_minor" -ge 36 ]; then
        need_desc=">= 2.0 (k8s v$series requires containerd 2.x)"
        case "$cmaj" in 2|3) cd_ok=1 ;; esac
    else
        need_desc=">= 1.7"
        if [ "${cmaj:-0}" -gt 1 ] || { [ "$cmaj" -eq 1 ] && [ "${cmin:-0}" -ge 7 ]; }; then cd_ok=1; fi
    fi
    if [ -n "$cv" ] && [ "$cd_ok" -eq 1 ]; then
        echo "[ok]   containerd: $cv ($need_desc)"
        if [ "$cmaj" -eq 1 ]; then
            echo "[warn] containerd: 1.x is EOL upstream; plan a move to containerd.io 2.x"
            warns=$((warns + 1))
        fi
    else
        echo "[fail] containerd: ${cv:-not found} but v$series needs containerd $need_desc"
        fails=$((fails + 1))
    fi

    # 4) CRI 实测：插件状态不代表 runtime 服务已注册（AGENTS 高频坑），以 crictl info 为准
    if crictl info >/dev/null 2>&1; then
        echo "[ok]   CRI       : crictl info ok"
    else
        echo "[fail] CRI       : crictl info failed (containerd down? config broken? journalctl -u containerd)"
        fails=$((fails + 1))
    fi

    # 5) CNI 在位：二进制（缺失=非 hostNetwork Pod 全卡 ContainerCreating）+ flannel DaemonSet
    #    目录与 rhel 家族 cni_binaries 的 CNI_BIN_DIR/CNI_SRC_DIR 同名，可环境变量重定向（测试用）
    if [ -x "${CNI_BIN_DIR:-/opt/cni/bin}/loopback" ] || [ -x "${CNI_SRC_DIR:-/usr/libexec/cni}/loopback" ]; then
        echo "[ok]   CNI bin   : loopback plugin present"
    else
        echo "[fail] CNI bin   : ${CNI_BIN_DIR:-/opt/cni/bin}/loopback missing (cni binaries not installed?)"
        fails=$((fails + 1))
    fi
    if has_cluster_access; then
        setup_kube
        if kubectl -n kube-flannel get ds kube-flannel-ds >/dev/null 2>&1; then
            echo "[ok]   CNI ds    : kube-flannel-ds present"
        else
            echo "[warn] CNI ds    : kube-flannel-ds not found (a different CNI? confirm its v$series compatibility yourself)"
            warns=$((warns + 1))
        fi
    fi

    # 6) 版本偏差：不降级、不跳 minor（与 resolve_upgrade_target 的闸同一口径，这里先报给人看）
    local c_min
    c_min=$(printf '%s' "${cur#v}" | awk -F. '{print $2}')
    if [ "$t_minor" -lt "$c_min" ]; then
        echo "[fail] version   : v$series is OLDER than running $cur (downgrade is not supported)"
        fails=$((fails + 1))
    elif [ "$t_minor" -gt "$((c_min + 1))" ]; then
        echo "[fail] version   : v$series skips minors from $cur (upgrade one minor at a time)"
        fails=$((fails + 1))
    else
        echo "[ok]   version   : $cur -> v$series.x (in-window)"
    fi

    # 7) 目标镜像清单：kubeadm 会预拉的新 tag 是否在本地镜像库里（§7.3-1）
    local parsed t_up imgs="" have="" repo img total=0 missing=0
    t_up=""
    if parsed=$(resolve_series_version "$series"); then
        read -r t_up _ <<<"$parsed"
    else
        echo "[fail] images    : cannot resolve latest patch of v$series (repo still on the old series? run repo-switch -k $series first)"
        fails=$((fails + 1))
    fi
    if [ -n "$t_up" ]; then
        # || true：无凭据时 kubectl 空、grep -m1 无匹配 rc 1，pipefail 下会让整条赋值中止
        repo=$(kubectl -n kube-system get cm kubeadm-config -o jsonpath='{.data.ClusterConfiguration}' 2>/dev/null \
            | grep -m1 'imageRepository' | awk '{gsub(/"/, "", $2); print $2}') || true
        [ -n "$repo" ] || repo="registry.k8s.io"
        imgs=$(kubeadm config images list --kubernetes-version "v$t_up" --image-repository "$repo" 2>/dev/null) || true
        if [ -n "$imgs" ]; then
            have=$(ctr -n k8s.io images ls -q 2>/dev/null) || true
            while IFS= read -r img; do
                [ -n "$img" ] || continue
                total=$((total + 1))
                if ! grep -qxF -- "$img" <<<"$have"; then
                    missing=$((missing + 1))
                    echo "       [warn] not in local image store: $img"
                fi
            done <<<"$imgs"
            if [ "$missing" -eq 0 ]; then
                echo "[ok]   images    : all $total target images already in the local store"
            else
                echo "[warn] images    : $missing of $total missing locally ('upgrade apply' will pull them; \
private registry? sync the new tags first: sync-images.sh push --pull-missing)"
                warns=$((warns + 1))
            fi
            # pause 对齐（§7.3-2）：containerd 的 sandbox_image 应与目标版本的 pause 一致
            local pause_want sandbox pt st
            pause_want=$(printf '%s\n' "$imgs" | awk '/\/pause:/ {p=$0} END {if (p != "") print p}')
            # -m1 单独写：合成短选项里 -m 会把后面的 oE 吃成计数参数（invalid max count）
            sandbox=$(grep -hE -o -m1 '(sandbox_image|pinned_images\.sandbox)[[:space:]]*=[[:space:]]*"[^"]+"' \
                "${CONTAINERD_CONFIG_FILE:-/etc/containerd/config.toml}" 2>/dev/null \
                | sed -E 's/^.*"([^"]+)"$/\1/') || true   # 配置里没有该字段时 grep rc 1，兜掉
            if [ -n "$pause_want" ] && [ -n "$sandbox" ]; then
                pt=${pause_want##*/pause:}
                st=${sandbox##*/pause:}
                if [ "$pt" = "$st" ]; then
                    echo "[ok]   pause     : sandbox_image matches target ($sandbox)"
                else
                    echo "[warn] pause     : sandbox_image is $sandbox, target needs pause:$pt \
(run containerd-config after the upgrade to align)"
                    warns=$((warns + 1))
                fi
            fi
        else
            echo "[warn] images    : 'kubeadm config images list' produced nothing (verify manually)"
            warns=$((warns + 1))
        fi
    fi

    echo "[info] deprecated API: no offline check — scan the v$series release notes before upgrade-control"

    if [ "$fails" -gt 0 ]; then
        echo "== preflight FAILED: $fails check(s) failed, $warns warning(s) =="
        echo "[STATUS] failed"
        exit 1
    fi
    echo "== preflight PASS: $warns warning(s) =="
    echo "[STATUS] ok"
}

# ============================================================
# 主流程
# ============================================================
usage() {
    echo "k8s-ops.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash k8s-ops.sh <action> [options]

Actions:
  status                        cluster health check (nodes/pods/kubelet/etcd/certs/security)
  harden                        apply security baseline (apiserver audit log, kubelet readOnlyPort=0; anonymous-auth is left alone)
  pods [-n NS]                  list pods, all namespaces unless -n given
  describe TYPE NAME [-n NS]    describe a resource (pod/svc/deploy/node/...)
  logs POD [-n NS] [-c CTR] [--tail N] [--previous]   pod logs (bounded tail; no follow mode)
  delete TYPE NAME [-n NS] [-y]     DANGEROUS: delete a resource (confirm word delete)
  drain NODE [--force] [-y]     cordon + drain (evict non-DaemonSet pods)
  uncordon NODE                 make node schedulable again
  smoke-test                    scheduling / Service / DNS test (auto cleanup)
  image-source [REF]            trace which registry/mirror serves an image (default nginx:1.31-alpine)
  etcd-backup [DIR] [-k N] [--pre-upgrade]   etcd snapshot (default keep 5; --pre-upgrade snapshots are never rotated)
  etcd-verify FILE              validate a snapshot file
  etcd-restore FILE [-y] [--force]  DANGEROUS: stop control plane and restore etcd
  certs-check                   certificate expiry overview (control plane)
  certs-renew [-y]              renew all certificates (pki backed up first)
  upgrade-plan                  kubeadm upgrade plan (read-only)
  upgrade-precheck [-k 1.38]    preflight checks for a minor upgrade (read-only; run AFTER repo-switch)
  upgrade-control [-k 1.34] [-y]    upgrade FIRST control plane only (pki/etcd backup + apply + drain)
  upgrade-node [-k 1.34] [--no-drain] [-y]  upgrade this node (drain by default; NOT on the first control plane)
  help                          this help

Notes:
  * control-plane actions need /etc/kubernetes/admin.conf (or KUBECONFIG)
  * destructive actions: type the confirm word on a TTY, or pass -y
  * -k accepts a minor series like 1.34; pkgs.k8s.io keeps the last 3 minors
EOF
}

main() {
    log_init k8s-ops
    log_diag_register k8s net
    [ $# -lt 1 ] && { usage; exit 1; }
    local action=$1
    shift
    case "$action" in
        status)          do_status "$@" ;;
        harden)          do_harden "$@" ;;
        pods)            do_pods "$@" ;;
        describe)        do_describe "$@" ;;
        logs)            do_logs "$@" ;;
        delete)          do_delete "$@" ;;
        drain)           do_drain "$@" ;;
        uncordon)        do_uncordon "$@" ;;
        workload-on)     do_workload_on ;;
        workload-off)    do_workload_off ;;
        smoke-test)      do_smoke_test ;;
        image-source)    need_root; smoke_image_source "${1:-}" ;;
        etcd-backup)     do_etcd_backup "$@" ;;
        etcd-verify)     do_etcd_verify "$@" ;;
        etcd-restore)    do_etcd_restore "$@" ;;
        certs-check)     do_certs_check "$@" ;;
        certs-renew)     do_certs_renew "$@" ;;
        upgrade-plan)    do_upgrade_plan "$@" ;;
        upgrade-precheck) do_upgrade_precheck "$@" ;;
        upgrade-control) do_upgrade_control "$@" ;;
        upgrade-node)    do_upgrade_node "$@" ;;
        help|-h|--help)  usage ;;
        *)               die "unknown action: $action (see: bash $0 help)" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
