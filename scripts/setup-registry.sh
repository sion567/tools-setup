#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# 内网镜像私服部署工具 —— 在汇总机/服务器上运行
# 版本: v1.1.0
# 修复说明(v1.1.0):
#   - 默认镜像 registry:2 → registry:3.1.4：2.8 已 EOL 不再收安全修复；
#     3.1.2+ 含缓存模式的 CVE-2026-85747 修复。v3 对本工具的最小化用法
#     （http + filesystem 存储 + env 代理）完全兼容：默认端口 5000、
#     存储根 /var/lib/registry、REGISTRY_PROXY_REMOTEURL 均不变
#   - 镜像名可用环境变量 REGISTRY_IMAGE 覆盖
#   - 探活/看目录的 curl 全部加 --noproxy '*'：机器配置了 http_proxy 时，
#     localhost/内网地址被代理劫持必 502（实测），导致部署后 wait 误报、
#     test 误判不可达；no_proxy 的 CIDR 写法大多数 curl 不认，只能显式绕开
#   - host 实例加 REGISTRY_STORAGE_DELETE_ENABLED=true：不开的话 DELETE
#     manifest 返回 405，GUI 私服面板的"删 tag"不可用（registry 默认禁删）
# 用途: 解决"每台机器重复从公网拉同一批镜像"—— 一台机器拉一次，全内网共享
#
#   ./setup-registry.sh host [端口]        # registry 托管实例（存镜像，可 push）
#   ./setup-registry.sh cache [端口]       # registry 代理缓存实例（透明缓存 docker.io）
#   ./setup-registry.sh harbor [安装包]    # Harbor（UI/权限/回收，2C4G+，需自备离线安装包）
#   ./setup-registry.sh show               # 查看实例状态、镜像目录、磁盘占用
#   ./setup-registry.sh test [地址]        # 私服连通性自检（默认 127.0.0.1:5000）
#   ./setup-registry.sh remove host|cache|harbor  # 停止并删除实例（数据目录保留）
#
# 三个实例互不冲突，可并存：
#   host  : 私有镜像仓库。import-images.sh registry / push-images.sh 把镜像推进来，
#           各组机器 docker pull <私服>/<镜像> 拉走
#   cache : pull-through 缓存。客户端 registry-mirrors 指它后，docker.io 镜像
#           不用改名即可透明缓存。注意：①registry-mirrors 只对 docker.io 生效，
#           gcr.io 等其他源不走缓存 ②只能拉不能推，私有镜像必须用 host
#           上游默认 docker.1ms.run，可用环境变量 REG_CACHE_UPSTREAM 修改
#   harbor: 需要自备 harbor-offline-installer-*.tgz（内网拉不了在线安装器）
#
# 客户端（各组机器）配置见 setup-registry-client.sh。
# 端口/目录/镜像默认值可用环境变量覆盖：
#   REGISTRY_IMAGE(registry:3.1.4) REGISTRY_PORT(5000) CACHE_PORT(5001)
#   REGISTRY_DATA_DIR(/data/registry) CACHE_DATA_DIR(/data/registry-cache)
#   REG_CACHE_UPSTREAM(docker.1ms.run) REG_CACHE_PROXY(缺省继承当前 shell 的
#   http(s)_proxy——cache 进程拉上游镜像站要走代理，内网无直连出网时必需)
#   HARBOR_DATA_DIR(/data/harbor) HARBOR_HOST(registry.internal)
#   HARBOR_HTTP_PORT(80) HARBOR_ADMIN_PASSWORD(不设则自动生成并打印)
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

# registry 镜像 tag：钉具体版本（2.8 EOL；3.1.2 前的缓存模式有 CVE-2026-85747）
REGISTRY_IMAGE="${REGISTRY_IMAGE:-registry:3.1.4}"
REGISTRY_PORT="${REGISTRY_PORT:-5000}"
CACHE_PORT="${CACHE_PORT:-5001}"
REGISTRY_DATA_DIR="${REGISTRY_DATA_DIR:-/data/registry}"
CACHE_DATA_DIR="${CACHE_DATA_DIR:-/data/registry-cache}"
REG_CACHE_UPSTREAM="${REG_CACHE_UPSTREAM:-https://docker.1ms.run}"
HARBOR_DATA_DIR="${HARBOR_DATA_DIR:-/data/harbor}"
HARBOR_HOST="${HARBOR_HOST:-registry.internal}"
HARBOR_HTTP_PORT="${HARBOR_HTTP_PORT:-80}"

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
    echo "# date: $(date '+%F %T %z')   host: $(hostname 2>/dev/null)"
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

log_cmd() { # log_cmd <标签> <命令…>：命令照常前台直跑（输出原样、可 Ctrl-C）；外层记起止与耗时，
            # 静默过久打心跳，失败时终端 [warn] 并原样返回退出码（set -e 下与直跑一样中止脚本）
    local label="$1"; shift
    local t0=$SECONDS rc=0 took
    _log_evt "run   [$label] $*"
    _log_hb_start "$label"
    "$@" || rc=$?
    _log_hb_stop
    took=$((SECONDS - t0))
    _log_evt "done  [$label] rc=$rc ${took}s"
    if [ "$rc" -ne 0 ]; then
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

check_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    err "未找到 docker 命令，请先安装或加入 PATH。"; exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    err "docker daemon 不可用（未启动 / 无权限），已中止。"; exit 1
  fi
}

# registry 镜像本机必须已有（内网通常拉不动 docker.io）；
# 本工具的备份流程（export/import）或 1ms.run 等可达源都能把它弄进来
ensure_image() {
  if docker image inspect "$REGISTRY_IMAGE" >/dev/null 2>&1; then
    ok "$REGISTRY_IMAGE 镜像已存在"
    return
  fi
  warn "本机没有 $REGISTRY_IMAGE 镜像，尝试拉取（内网拉不动属正常）..."
  if ! log_net "docker pull $REGISTRY_IMAGE" retry_run "docker pull $REGISTRY_IMAGE" docker pull "$REGISTRY_IMAGE"; then
    err "拉取失败。请先从可达源获取 $REGISTRY_IMAGE 再重跑，例如："
    err "  docker pull docker.1ms.run/library/registry:3.1.4 && docker tag docker.1ms.run/library/registry:3.1.4 $REGISTRY_IMAGE"
    err "  或从其他机器 docker save $REGISTRY_IMAGE 传包过来 docker load"
    exit 1
  fi
}

# 容器名冲突检查：同名容器（含已停止的）会让 docker run 直接失败
ensure_no_container() {
  local name="$1"
  if docker ps -a --format '{{.Names}}' | grep -qx "$name"; then
    err "已存在同名容器 $name。若要重建：./setup-registry.sh remove host 先删，再重跑。"
    exit 1
  fi
}

wait_registry() {
  # --noproxy '*'：机器配了 http_proxy 时，localhost 也可能被代理劫持成 502
  local url="$1"
  log_env_proxy "wait_registry $url"
  for _ in $(seq 1 10); do
    code="$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 3 "$url" 2>/dev/null || true)"
    [ "$code" = "200" ] && return 0
    sleep 1
  done
  return 1
}

gen_random() {
  # 优先 openssl，没有则用 /dev/urandom 兜底（tr 去掉不可见字符）
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 12
  else
    tr -dc 'a-zA-Z0-9' </dev/urandom | head -c 24
  fi
}

# 探测本机主 IP（多网卡取第一个），探测不到退回主机名；给客户端提示用
detect_ip() {
  local ip=""
  if command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  [ -n "$ip" ] || ip="$(hostname 2>/dev/null || echo '<本机IP>')"
  printf '%s' "$ip"
}

# ============================================================
# host: registry 托管实例 —— 私有镜像仓库（可 push）
# ============================================================
deploy_host() {
  local port="${1:-$REGISTRY_PORT}"
  check_docker
  ensure_no_container "registry"
  ensure_image
  mkdir -p "$REGISTRY_DATA_DIR"
  info_run "docker run -d --restart=always -p ${port}:5000 -e REGISTRY_STORAGE_DELETE_ENABLED=true -v ${REGISTRY_DATA_DIR}:/var/lib/registry --name registry $REGISTRY_IMAGE"
  if ! log_cmd "start registry container" docker run -d --restart=always -p "${port}:5000" \
      -e "REGISTRY_STORAGE_DELETE_ENABLED=true" \
      -v "$REGISTRY_DATA_DIR:/var/lib/registry" \
      --name registry "$REGISTRY_IMAGE"; then
    err "registry 容器启动失败，看 docker logs registry"; exit 1
  fi
  log_chg "start" "registry container" "port=$port"
  if wait_registry "http://127.0.0.1:${port}/v2/"; then
    ok "私服已就绪: http://127.0.0.1:${port} （数据目录 ${REGISTRY_DATA_DIR}）"
  else
    warn "容器已启动但 /v2/ 暂未响应（10s 内），稍后用 test 子命令复查"
  fi
  echo ""
  local host_ip
  host_ip="$(detect_ip)"
  echo "接下来（本机 IP 探测为 ${host_ip}，多网卡请自行确认）："
  echo "  1. 各组机器执行: sudo bash setup-registry-client.sh ${host_ip}:${port}"
  echo "     （客户端要加 insecure-registries，脚本会自动改 /etc/docker/daemon.json）"
  echo "  2. 推镜像: ./push-images.sh ${host_ip}:${port} 或 ./import-images.sh registry submissions ${host_ip}:${port}"
  echo "  3. 其他机器拉取: docker pull ${host_ip}:${port}/redis:7-alpine"
  echo "  4. 别忘了防火墙放行 ${port}/tcp（firewalld/ufw/云安全组）"
}

# ============================================================
# cache: registry 代理缓存实例 —— 只读透明缓存 docker.io
# ============================================================
deploy_cache() {
  local port="${1:-$CACHE_PORT}"
  check_docker
  ensure_no_container "registry-cache"
  ensure_image
  mkdir -p "$CACHE_DATA_DIR"
  # cache 进程拉上游镜像站需要出网：优先显式 REG_CACHE_PROXY，
  # 否则继承当前 shell 的代理变量（setup-proxy apply 后登录 shell/ sudo -E 都有）
  local p="${REG_CACHE_PROXY:-${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}}"
  local -a proxy_args=()
  if [ -n "$p" ]; then
    proxy_args=(-e "HTTP_PROXY=$p" -e "HTTPS_PROXY=$p" -e "NO_PROXY=localhost,127.0.0.1,::1")
    ok "cache 走上游 $REG_CACHE_UPSTREAM 时带代理: $p"
  else
    warn "没有检测到代理变量；若本机不能直连上游 $REG_CACHE_UPSTREAM，缓存将拉不到镜像"
    warn "（用 REG_CACHE_PROXY=代理URL ./setup-registry.sh cache 显式指定）"
  fi
  info_run "docker run -d --restart=always -p ${port}:5000 -e REGISTRY_PROXY_REMOTEURL=${REG_CACHE_UPSTREAM} ${proxy_args[*]:-} -v ${CACHE_DATA_DIR}:/var/lib/registry --name registry-cache $REGISTRY_IMAGE"
  if ! log_cmd "start registry-cache container" docker run -d --restart=always -p "${port}:5000" \
      -e "REGISTRY_PROXY_REMOTEURL=${REG_CACHE_UPSTREAM}" \
      ${proxy_args[@]+"${proxy_args[@]}"} \
      -v "$CACHE_DATA_DIR:/var/lib/registry" \
      --name registry-cache "$REGISTRY_IMAGE"; then
    err "registry-cache 容器启动失败，看 docker logs registry-cache"; exit 1
  fi
  if wait_registry "http://127.0.0.1:${port}/v2/"; then
    ok "缓存实例已就绪: http://127.0.0.1:${port} （上游 ${REG_CACHE_UPSTREAM}，数据目录 ${CACHE_DATA_DIR}）"
  else
    warn "容器已启动但 /v2/ 暂未响应（10s 内），稍后用 test 子命令复查"
  fi
  echo ""
  local host_ip
  host_ip="$(detect_ip)"
  echo "接下来（本机 IP 探测为 ${host_ip}，多网卡请自行确认）："
  echo "  1. 各组机器执行: sudo bash setup-registry-client.sh <私服host:port> --mirror ${host_ip}:${port}"
  echo "     （registry-mirrors 只对 docker.io 生效；gcr.io/quay.io 等不缓存）"
  echo "  2. 缓存实例只能拉不能推，私有镜像请推 host 实例"
  echo "  3. 别忘了防火墙放行 ${port}/tcp"
}

# ============================================================
# harbor: 离线安装包部署 Harbor —— UI/权限/垃圾回收
# ============================================================
deploy_harbor() {
  local pkg="${1:-}"
  check_docker
  if ! docker compose version >/dev/null 2>&1; then
    err "未找到 docker compose 插件（Harbor 安装器依赖），先装 docker-compose-plugin。"; exit 1
  fi
  if [ -z "$pkg" ]; then
    pkg="$(ls -t harbor-offline-installer-*.tgz 2>/dev/null | head -1 || true)"
  fi
  if [ -z "$pkg" ] || [ ! -f "$pkg" ]; then
    err "未找到 Harbor 离线安装包 harbor-offline-installer-*.tgz"
    err "请从 goharbor.io releases 下载后传入，或将包放到当前目录再重跑。"; exit 1
  fi
  ok "使用安装包: $pkg"

  local workdir="harbor-installer"
  rm -rf "$workdir"; mkdir -p "$workdir"
  tar -xzf "$pkg" -C "$workdir" || { err "安装包解压失败"; exit 1; }
  [ -f "$workdir/harbor/install.sh" ] || { err "解压后未见 harbor/install.sh，安装包不完整？"; exit 1; }

  local admin_pw
  admin_pw="${HARBOR_ADMIN_PASSWORD:-$(gen_random)}"
  local db_pw
  db_pw="$(gen_random)"

  if [ -f "$workdir/harbor/harbor.yml" ]; then
    warn "harbor.yml 已存在（可能是上次的配置），沿用不覆盖；如需重配请删除后重跑"
  else
    cat > "$workdir/harbor/harbor.yml" <<EOF
# 由 setup-registry.sh v${VERSION} 生成的最小配置（http 直连，内网够用）
hostname: ${HARBOR_HOST}
http:
  port: ${HARBOR_HTTP_PORT}
harbor_admin_password: ${admin_pw}
database:
  password: ${db_pw}
data_volume: ${HARBOR_DATA_DIR}
EOF
    ok "已生成 harbor.yml: hostname=${HARBOR_HOST} http端口=${HARBOR_HTTP_PORT} 数据目录=${HARBOR_DATA_DIR}"
    warn "admin 初始密码: ${admin_pw}   （首次登录后请修改；写在了 harbor.yml 里）"
  fi

  cd "$workdir/harbor" || { err "进入安装目录失败"; exit 1; }
  # --with-trivy 需要额外拉镜像，内网首次装不带上；要扫描功能后续单独处理
  if ./install.sh; then
    ok "Harbor 安装完成: http://${HARBOR_HOST}:${HARBOR_HTTP_PORT}"
  else
    err "install.sh 失败，看上方输出与 ${workdir}/harbor/common/logs"; cd - >/dev/null || true; exit 1
  fi
  cd - >/dev/null || return 1

  echo ""
  echo "接下来："
  echo "  1. 各组机器执行: sudo bash setup-registry-client.sh ${HARBOR_HOST}:${HARBOR_HTTP_PORT}"
  echo "  2. docker login ${HARBOR_HOST}:${HARBOR_HTTP_PORT} （admin / 上面的初始密码）"
  echo "  3. 推镜像: ./import-images.sh harbor submissions ${HARBOR_HOST}:${HARBOR_HTTP_PORT}/<项目名>"
  echo "  4. 如果 ${HARBOR_HOST} 不是真实域名，在每台机器的 /etc/hosts 里加一条解析"
  echo "  5. 想换 https：自行签发证书后改 harbor.yml 的 https 段，./install.sh 重跑"
}

# ============================================================
# show / test / remove
# ============================================================
list_catalog() {
  local url="$1"
  log_env_proxy "list_catalog $url"
  curl --noproxy '*' -s --max-time 5 "${url}/v2/_catalog" 2>/dev/null || true
}

do_show() {
  echo "=== 私服容器状态 ==="
  docker ps -a --filter "name=registry" --filter "name=harbor" \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || true
  echo ""
  echo "=== 数据目录占用 ==="
  local d
  for d in "$REGISTRY_DATA_DIR" "$CACHE_DATA_DIR" "$HARBOR_DATA_DIR"; do
    if [ -d "$d" ]; then
      echo "  $(du -sh "$d" 2>/dev/null | cut -f1)  $d"
    else
      echo "  (未创建)  $d"
    fi
  done
  echo ""
  echo "=== host 实例镜像目录（http://127.0.0.1:${REGISTRY_PORT}） ==="
  local catalog
  catalog="$(list_catalog "http://127.0.0.1:${REGISTRY_PORT}")"
  if echo "$catalog" | grep -q '"repositories"'; then
    # 用 tr 剥 JSON 标点（GNU sed 对括号表达式里的 \{ 会报 Invalid content of \{\}）
    echo "$catalog" | tr ',' '\n' | tr -d '[]{}"' | sed -E 's/^repositories://' | grep -v '^[[:space:]]*$' | sed 's/^/  /'
  else
    echo "  (目录为空或实例未启动)"
  fi
}

do_test() {
  local addr="${1:-127.0.0.1:${REGISTRY_PORT}}"
  echo "== 1/2  /v2/ 基础接口"
  log_env_proxy "registry test $addr"
  code="$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${addr}/v2/" 2>/dev/null || true)"
  case "$code" in
    200) ok "  /v2/ 正常 (HTTP 200)" ;;
    401) ok "  /v2/ 响应但要求认证 (HTTP 401，Harbor 未登录属正常)" ;;
    "")  err "  ${addr} 无响应（实例没起？防火墙？地址写错？）"; exit 1 ;;
    *)   warn "  /v2/ 返回 HTTP ${code}（异常，但端口通了）" ;;
  esac
  echo "== 2/2  /v2/_catalog 镜像目录"
  local catalog
  catalog="$(list_catalog "http://${addr}")"
  if echo "$catalog" | grep -q '"repositories"'; then
    local n
    n="$(echo "$catalog" | grep -o '"' | wc -l)"
    ok "  目录可读（当前约 $((n / 4)) 个仓库）"
  else
    warn "  目录为空或需要认证（Harbor 登录后再看）"
  fi
}

do_remove() {
  local what="${1:-}"
  case "$what" in
    host)  remove_container "registry" "$REGISTRY_DATA_DIR" ;;
    cache) remove_container "registry-cache" "$CACHE_DATA_DIR" ;;
    harbor)
      warn "Harbor 用 compose 编排（含多个容器），请在安装目录执行: docker compose down"
      warn "数据在 ${HARBOR_DATA_DIR}，down 不删数据；彻底清除需自行删除该目录"
      ;;
    "")    err "用法: ./setup-registry.sh remove host|cache|harbor"; exit 1 ;;
    *)     err "未知实例: $what（可选 host / cache / harbor）"; exit 1 ;;
  esac
}

remove_container() {
  local name="$1" data_dir="$2"
  check_docker
  if docker ps -a --format '{{.Names}}' | grep -qx "$name"; then
    docker rm -f "$name" >/dev/null && ok "已停止并删除容器 $name"
  else
    warn "容器 $name 不存在，跳过"
  fi
  if [ -d "$data_dir" ]; then
    warn "数据目录保留: $data_dir（确认不要了再手动删）"
  fi
}

info_run() { echo "${YELLOW}\$ ${1}${NC}" >&2; }

usage() {
  echo "setup-registry.sh $VERSION"
  cat <<'EOF'
用法: ./setup-registry.sh <子命令> [参数]

  host [端口]        部署 registry 托管实例（默认端口 5000，可 push）
  cache [端口]       部署 registry 代理缓存实例（默认端口 5001，只读缓存 docker.io）
  harbor [安装包]    用离线安装包部署 Harbor（需 harbor-offline-installer-*.tgz）
  show               查看实例状态、镜像目录、磁盘占用
  test [地址]        私服连通性自检（默认 127.0.0.1:5000）
  remove <实例>      停止并删除实例（host|cache|harbor，数据目录保留）

环境变量可覆盖默认值: REGISTRY_IMAGE(默认 registry:3.1.4) REGISTRY_PORT
  CACHE_PORT REGISTRY_DATA_DIR CACHE_DATA_DIR REG_CACHE_UPSTREAM
  HARBOR_DATA_DIR HARBOR_HOST HARBOR_HTTP_PORT HARBOR_ADMIN_PASSWORD
EOF
}

main() {
  log_init setup-registry
  log_diag_register registry
  local action="${1:-help}"
  case "$action" in
    host)   shift; deploy_host "$@" ;;
    cache)  shift; deploy_cache "$@" ;;
    harbor) shift; deploy_harbor "$@" ;;
    show)   do_show ;;
    test)   shift; do_test "$@" ;;
    remove) shift; do_remove "$@" ;;
    --version|-v) echo "setup-registry.sh $VERSION" ;;
    --help|-h|help|"") usage ;;
    *)      usage; err "未知子命令: $action"; exit 1 ;;
  esac
}

# 只在直接执行时跑主流程（被 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
