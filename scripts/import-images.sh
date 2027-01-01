#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# Docker 镜像批量导入工具
# 版本: v1.3.0
# 用途: 接收各组导出的包，校验 -> load -> push 到仓库
#   ./import-images.sh check [目录]              # 只校验
#   ./import-images.sh load-only [目录]          # 校验 + load
#   ./import-images.sh registry [目录] [URL]     # load + push 到 registry 私服
#   ./import-images.sh harbor [目录] [URL/项目]  # load + push 到 Harbor
# 修复说明(v1.3.0):
#   - 脚本改名为 import-images.sh（与 export-images/gen-images/check-images 同族）
#   - 主流程包进 main() 并加执行守卫：可被测试框架 source 而不误执行
# 修复说明(v1.2.3):
#   - registry 模式兜底推送的套娃跳过从 registry:2 扩到 registry:3（私服默认
#     镜像升到 registry:3.1.4，见 setup-registry.sh v1.1.0）；不可达提示的
#     启动命令同步更新
#   - registry 可达性检查的 curl 加 --noproxy '*'：机器配了 http_proxy 时
#     内网地址走代理必 502，误报"Registry 不可达"
# 修复说明(v1.2.2):
#   - 逐镜像 tar 识别兼容 OCI 归档（oci-layout / index.json）：containerd image
#     store 的 docker save 产出 OCI 格式、无 manifest.json，旧判定会把这种 tar
#     当成非镜像文件静默跳过
# 修复说明(v1.2.1):
#   - Harbor URL 自动剥离 http:// / https:// 前缀及尾部斜杠
#   - 递归收集逐镜像 tar（find），用 tar -tf 判断是否 docker save 格式，
#     合并包/分片（*-full-export-* / *-images-* / *-part-*）先解压再递归找，
#     不再把合并包当逐镜像 tar 直接 docker load
#   - load 模式补上 *-exported/*.tar 查找，与 check 模式一致
#   - check 模式 here-string 解析，统计不丢；NO_CHECKSUM 单独计数
#   - Harbor 模式非交互环境不再 read -p 阻塞
#   - docker load 成功判定匹配行首 "Loaded image"
# ============================================================

VERSION="v1.3.0"
shopt -s globstar nullglob 2>/dev/null

RUN_DIR="$(pwd)"

if [ -t 1 ]; then
  GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
else
  GREEN=''; YELLOW=''; RED=''; CYAN=''; NC=''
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

log()   { printf '%b[OK] %s%b\n' "$GREEN" "$1" "$NC" | tee -a "$RUN_DIR/import.log"; }
warn()  { printf '%b[WARN] %s%b\n' "$YELLOW" "$1" "$NC" | tee -a "$RUN_DIR/import.log"; }
err()   { printf '%b[ERR] %s%b\n' "$RED" "$1" "$NC" | tee -a "$RUN_DIR/import.log"; }
die() {
    err "$*"
    log_on_die "$@"
    exit 1
}

info()  { printf '%b[..] %s%b\n' "$CYAN" "$1" "$NC" | tee -a "$RUN_DIR/import.log"; }

check_sha256sum() {
  if ! command -v sha256sum &>/dev/null; then
    die "sha256sum 未找到，请安装 coreutils"
  fi
}

check_docker() {
  if ! command -v docker &>/dev/null; then
    die "docker 未安装"
  fi
}

is_registry_logged_in() {
  local host="$1"
  local cfg="$HOME/.docker/config.json"
  [ -f "$cfg" ] && grep -q "\"${host}\"" "$cfg"
}

# 递归找逐镜像 tar（docker save 格式），排除合并包/分片
find_image_tars() {
  local dir="$1"
  find "$dir" -type f -name '*.tar' 2>/dev/null | while IFS= read -r f; do
    local base
    base="$(basename "$f")"
    case "$base" in
      *-full-export-*.tar|*-images-*.tar|*-part-*) continue ;;
    esac
    # 经典 docker save 含 manifest.json；containerd image store / OCI 归档含 oci-layout 与 index.json
    if tar -tf "$f" 2>/dev/null | grep -qE '^(manifest\.json|oci-layout|index\.json)$'; then
      echo "$f"
    fi
  done
}

# 找合并包/完整包（需要先解压再递归找逐镜像 tar）
find_big_tars() {
  local dir="$1"
  find "$dir" -maxdepth 2 -type f \( -name '*-full-export-*.tar' -o -name '*-images-*.tar' \) 2>/dev/null
}

# 收集某组可 load 的逐镜像 tar：先直接找，找不到再解压合并包递归找
collect_group_tars() {
  local group_dir="$1"
  local tars
  tars=$(find_image_tars "$group_dir")
  if [ -n "$tars" ]; then
    echo "$tars"
    return
  fi
  local big_tars
  big_tars=$(find_big_tars "$group_dir")
  [ -z "$big_tars" ] && return
  local extract_dir="$group_dir/extracted"
  mkdir -p "$extract_dir"
  while IFS= read -r bt; do
    [ -f "$bt" ] || continue
    info "  从合并包解压: $(basename "$bt")"
    tar -xf "$bt" -C "$extract_dir" >> "$RUN_DIR/import.log" 2>&1
  done <<< "$big_tars"
  find_image_tars "$extract_dir"
}

# ============================================================
# 模式1: check — 只校验，不碰 docker
# ============================================================
mode_check() {
  local base_dir="${1:-./submissions}"

  echo "" | tee "$RUN_DIR/import.log"
  info "========================================"
  info "  导入工具 $VERSION - 校验模式"
  info "  目录: $base_dir"
  info "  时间: $(date)"
  info "========================================"
  echo "" | tee -a "$RUN_DIR/import.log"

  check_sha256sum

  if [ ! -d "$base_dir" ]; then
    die "目录不存在: $base_dir"
  fi

  local all_ok=true
  local total=0
  local passed=0
  local failed=0
  local nocheck=0
  local groups=0

  local SUMMARY_CSV
  SUMMARY_CSV="$RUN_DIR/check-summary-$(date +%Y%m%d-%H%M%S).csv"
  echo "组名,文件名,状态,备注" > "$SUMMARY_CSV"

  for group_dir in "$base_dir"/*/; do
    [ ! -d "$group_dir" ] && continue
    groups=$((groups + 1))
    local gname
    gname=$(basename "$group_dir")

    info "----------------------------------------"
    info "组: $gname"
    info "----------------------------------------"

    local cs=""
    for f in "$group_dir"/*checksum*.txt "$group_dir"/exported/*checksum*.txt; do
      [ -f "$f" ] && cs="$f" && break
    done

    if [ -z "$cs" ]; then
      warn "  无 checksum 文件，扫描逐镜像 tar 文件..."
      local tars
      tars=$(collect_group_tars "$group_dir")
      if [ -z "$tars" ]; then
        warn "  未找到可校验的 tar"
        continue
      fi
      while IFS= read -r tarf; do
        [ -f "$tarf" ] || continue
        local hash
        hash=$(sha256sum "$tarf" | awk '{print $1}')
        info "  $(basename "$tarf"): $hash"
        echo "$gname,$(basename "$tarf"),NO_CHECKSUM,无校验文件，已计算hash" >> "$SUMMARY_CSV"
        total=$((total + 1))
        nocheck=$((nocheck + 1))
      done <<< "$tars"
      continue
    fi

    info "  校验文件: $(basename "$cs")"

    local cs_dir
    cs_dir=$(dirname "$cs")
    local cs_base
    cs_base=$(basename "$cs")
    cd "$cs_dir" || return 1

    local check_output
    check_output=$(sha256sum -c "$cs_base" 2>&1)
    echo "$check_output" >> "$RUN_DIR/import.log"

    while IFS= read -r line; do
      local fname result
      case "$line" in
        *": OK")      fname="${line%%: *}"; result="OK" ;;
        *": FAILED"*) fname="${line%%: *}"; result="FAILED" ;;
        *) continue ;;
      esac
      if [ "$result" = "OK" ]; then
        log "  $fname: 通过"
        echo "$gname,$fname,OK," >> "$SUMMARY_CSV"
        passed=$((passed + 1))
      else
        err "  $fname: 失败"
        echo "$gname,$fname,FAILED,文件可能损坏" >> "$SUMMARY_CSV"
        failed=$((failed + 1))
        all_ok=false
      fi
      total=$((total + 1))
    done <<< "$check_output"

    cd "$RUN_DIR" > /dev/null || return 1
  done

  echo "" | tee -a "$RUN_DIR/import.log"
  info "========================================"
  info "  校验汇总"
  info "========================================"
  info "  扫描组数: $groups"
  info "  总文件数: $total"
  info "  通过:     $passed"
  info "  失败:     $failed"
  info "  未校验:   $nocheck (无 checksum 文件)"
  info "  汇总 CSV: $SUMMARY_CSV"
  info "========================================"

  if $all_ok; then
    if [ "$nocheck" -gt 0 ]; then
      warn "已校验文件无失败，但有 $nocheck 个文件缺 checksum 未校验"
    else
      log "全部校验通过"
    fi
  else
    err "有文件校验失败，请检查上述输出"
  fi

  log "日志: $RUN_DIR/import.log"
}

# ============================================================
# 模式2: load-only — 校验 + docker load
# ============================================================
mode_load_only() {
  local base_dir="${1:-./submissions}"

  echo "" | tee -a "$RUN_DIR/import.log"
  info "========================================"
  info "  导入工具 $VERSION - Load 模式"
  info "  目录: $base_dir"
  info "========================================"
  echo "" | tee -a "$RUN_DIR/import.log"

  check_sha256sum
  check_docker

  if [ ! -d "$base_dir" ]; then
    die "目录不存在: $base_dir"
  fi

  local SUMMARY_CSV
  SUMMARY_CSV="$RUN_DIR/load-summary-$(date +%Y%m%d-%H%M%S).csv"
  echo "组名,镜像文件,load状态,docker镜像名,备注" > "$SUMMARY_CSV"

  local total=0
  local loaded=0
  local failed=0

  for group_dir in "$base_dir"/*/; do
    [ ! -d "$group_dir" ] && continue
    local gname
    gname=$(basename "$group_dir")
    info "========================================"
    info "组: $gname"
    info "========================================"

    local cs=""
    for f in "$group_dir"/*checksum*.txt "$group_dir"/exported/*checksum*.txt; do
      [ -f "$f" ] && cs="$f" && break
    done

    if [ -n "$cs" ]; then
      info "  校验中..."
      local cs_dir
      cs_dir=$(dirname "$cs")
      local cs_base
      cs_base=$(basename "$cs")
      cd "$cs_dir" || return 1
      if ! sha256sum -c "$cs_base" >> "$RUN_DIR/import.log" 2>&1; then
        warn "  校验有失败，仍尝试继续 load..."
      else
        log "  校验通过"
      fi
      cd "$RUN_DIR" > /dev/null || return 1
    fi

    local tars
    tars=$(collect_group_tars "$group_dir")
    if [ -z "$tars" ]; then
      warn "  未找到任何可 load 的逐镜像 tar，跳过"
      continue
    fi

    while IFS= read -r tar_file; do
      [ -f "$tar_file" ] || continue
      total=$((total + 1))
      info "  Load: $(basename "$tar_file")"

      local load_output
      load_output=$(docker load -i "$tar_file" 2>&1)
      echo "$load_output" >> "$RUN_DIR/import.log"

      if echo "$load_output" | grep -Eq '^Loaded image'; then
        log "    load 成功"
        loaded=$((loaded + 1))
        local loaded_img
        loaded_img=$(echo "$load_output" | sed -n 's/^Loaded image.*: //p' | head -1)
        [ -z "$loaded_img" ] && loaded_img="unknown"
        echo "$gname,$(basename "$tar_file"),OK,$loaded_img," >> "$SUMMARY_CSV"
      else
        err "    load 失败"
        failed=$((failed + 1))
        echo "$gname,$(basename "$tar_file"),FAILED,,$(echo "$load_output" | tail -1)" >> "$SUMMARY_CSV"
      fi
    done <<< "$tars"
  done

  echo "" | tee -a "$RUN_DIR/import.log"
  info "========================================"
  info "  Load 汇总"
  info "========================================"
  info "  总文件: $total"
  info "  成功:   $loaded"
  info "  失败:   $failed"
  info "  汇总:   $SUMMARY_CSV"
  info "========================================"
  log "日志: $RUN_DIR/import.log"
}

# ============================================================
# 模式3: registry — load + push 到 registry 私服
# ============================================================
mode_registry() {
  local base_dir="${1:-./submissions}"
  local registry_url="${2:-localhost:5000}"

  echo "" | tee -a "$RUN_DIR/import.log"
  info "========================================"
  info "  导入工具 $VERSION - Registry 模式"
  info "  目录: $base_dir"
  info "  目标: $registry_url"
  info "========================================"
  echo "" | tee -a "$RUN_DIR/import.log"

  check_docker

  if ! log_probe "probe registry $registry_url" curl --noproxy '*' -s "http://$registry_url/v2/"; then
    warn "Registry $registry_url 不可达，请确认已启动 registry 容器"
    info "启动命令参考："
    info "  docker run -d -p 5000:5000 -v /data/registry:/var/lib/registry --name mirror registry:3.1.4"
  fi

  local SUMMARY_CSV
  SUMMARY_CSV="$RUN_DIR/registry-push-summary-$(date +%Y%m%d-%H%M%S).csv"
  echo "组名,原镜像,push后地址,load状态,push状态,备注" > "$SUMMARY_CSV"

  # ---- 第一步：加载所有镜像 ----
  info "第一步：加载所有镜像..."
  local load_total=0
  local load_ok=0
  for group_dir in "$base_dir"/*/; do
    [ ! -d "$group_dir" ] && continue
    local tars
    tars=$(collect_group_tars "$group_dir")
    [ -z "$tars" ] && continue
    while IFS= read -r tf; do
      [ -f "$tf" ] || continue
      load_total=$((load_total + 1))
      info "  Load: $(basename "$tf")"
      local load_output
      load_output=$(docker load -i "$tf" 2>&1)
      echo "$load_output" >> "$RUN_DIR/import.log"
      if echo "$load_output" | grep -Eq '^Loaded image'; then
        log "    load 成功"
        load_ok=$((load_ok + 1))
      else
        warn "    load 失败: $(echo "$load_output" | tail -1)"
      fi
    done <<< "$tars"
  done
  info "  加载完成: $load_ok/$load_total"

  # ---- 第二步：打 tag 并 push ----
  info "第二步：打 tag 并 push 到 $registry_url ..."

  local csv_files=""
  for group_dir in "$base_dir"/*/; do
    [ ! -d "$group_dir" ] && continue
    for cf in "$group_dir"/*images*.csv "$group_dir"/*digest*.csv; do
      [ -f "$cf" ] && csv_files="$csv_files $cf"
    done
  done

  if [ -n "$csv_files" ]; then
    for csvf in $csv_files; do
      local gname
      gname=$(basename "$(dirname "$csvf")")
      while IFS=',' read -r _ _ img _ _ _ _ _ status _; do
        [ "$status" != "OK" ] && continue
        [ -z "$img" ] && continue

        info "  处理: $img"
        local remote_tag="$registry_url/$img"
        if docker tag "$img" "$remote_tag" 2>>"$RUN_DIR/import.log"; then
          log "    tag: $remote_tag"
          if log_net "docker push $remote_tag" docker push "$remote_tag" 2>>"$RUN_DIR/import.log"; then
            log "    push 成功"
            echo "$gname,$img,$remote_tag,OK,OK," >> "$SUMMARY_CSV"
          else
            warn "    push 失败"
            echo "$gname,$img,$remote_tag,OK,FAILED,push失败" >> "$SUMMARY_CSV"
          fi
        else
          warn "    tag 失败"
          echo "$gname,$img,$remote_tag,FAILED_TAG,,tag失败" >> "$SUMMARY_CSV"
        fi
      done < <(tail -n +2 "$csvf")
    done
  else
    warn "未找到 CSV 清单，尝试从 docker images 中推断..."
    while read img; do
      case "$img" in registry:2|registry:3) continue ;; esac
      local remote_tag="$registry_url/$img"
      if docker tag "$img" "$remote_tag" 2>>"$RUN_DIR/import.log"; then
        if log_net "docker push $remote_tag" docker push "$remote_tag" 2>>"$RUN_DIR/import.log"; then
          log "  push: $remote_tag"
          echo "unknown,$img,$remote_tag,OK,OK," >> "$SUMMARY_CSV"
        else
          warn "  push failed: $remote_tag"
          echo "unknown,$img,$remote_tag,OK,FAILED,push失败" >> "$SUMMARY_CSV"
        fi
      fi
    done < <(docker images --format '{{.Repository}}:{{.Tag}}' | grep -v '<none>')
  fi

  info "========================================"
  info "  Registry 模式完成"
  info "  加载成功: $load_ok/$load_total"
  info "  汇总: $SUMMARY_CSV"
  info "========================================"
  log "日志: $RUN_DIR/import.log"
}

# ============================================================
# 模式4: harbor — load + push 到 Harbor
# ============================================================
mode_harbor() {
  local base_dir="${1:-./submissions}"
  local harbor_url="${2:-registry.internal:443/base}"

  echo "" | tee -a "$RUN_DIR/import.log"
  info "========================================"
  info "  导入工具 $VERSION - Harbor 模式"
  info "  目录: $base_dir"
  info "  目标: $harbor_url"
  info "========================================"
  echo "" | tee -a "$RUN_DIR/import.log"

  check_docker

  # 剥离用户可能粘贴的 scheme 前缀及尾部斜杠
  harbor_url="${harbor_url#http://}"
  harbor_url="${harbor_url#https://}"
  harbor_url="${harbor_url%/}"

  local registry_host
  registry_host=$(echo "$harbor_url" | cut -d'/' -f1)
  local project
  project=$(echo "$harbor_url" | cut -d'/' -f2-)

  info "  Registry: $registry_host"
  info "  Project:  $project"

  if ! is_registry_logged_in "$registry_host"; then
    warn "未检测到 $registry_host 的登录信息"
    if [ -t 0 ]; then
      info "请先执行: docker login $registry_host"
      read -p "是否现在登录? (y/n) " -n 1 -r
      echo
      if [[ $REPLY =~ ^[Yy]$ ]]; then
        docker login "$registry_host" || { err "登录失败"; exit 1; }
      else
        die "未登录，无法 push"
      fi
    else
      die "非交互环境未登录 $registry_host，请先执行 docker login $registry_host"
    fi
  fi

  local SUMMARY_CSV
  SUMMARY_CSV="$RUN_DIR/harbor-push-summary-$(date +%Y%m%d-%H%M%S).csv"
  echo "组名,原镜像,Harbor地址,load状态,push状态,日期tag,备注" > "$SUMMARY_CSV"

  # ---- 先 load ----
  info "第一步：加载所有镜像..."
  local load_total=0
  local load_ok=0
  for group_dir in "$base_dir"/*/; do
    [ ! -d "$group_dir" ] && continue
    local tars
    tars=$(collect_group_tars "$group_dir")
    [ -z "$tars" ] && continue
    while IFS= read -r tf; do
      [ -f "$tf" ] || continue
      load_total=$((load_total + 1))
      info "  Load: $(basename "$tf")"
      local load_output
      load_output=$(docker load -i "$tf" 2>&1)
      echo "$load_output" >> "$RUN_DIR/import.log"
      if echo "$load_output" | grep -Eq '^Loaded image'; then
        log "    load 成功"
        load_ok=$((load_ok + 1))
      else
        warn "    load 失败: $(echo "$load_output" | tail -1)"
      fi
    done <<< "$tars"
  done
  info "  加载完成: $load_ok/$load_total"

  local csv_files=""
  for group_dir in "$base_dir"/*/; do
    [ ! -d "$group_dir" ] && continue
    for cf in "$group_dir"/*images*.csv "$group_dir"/*digest*.csv; do
      [ -f "$cf" ] && csv_files="$csv_files $cf"
    done
  done

  info "第二步：打 tag 并 push 到 $registry_host/$project ..."

  if [ -z "$csv_files" ]; then
    warn "未找到镜像清单 CSV，尝试从 docker images 推断..."
    while read img; do
      local safe_img
      safe_img=$(echo "$img" | tr '/:@' '__-')
      local remote_tag="$registry_host/$project/$safe_img"
      if docker tag "$img" "$remote_tag" 2>>"$RUN_DIR/import.log"; then
        if log_net "docker push $remote_tag" docker push "$remote_tag" 2>>"$RUN_DIR/import.log"; then
          log "  push: $remote_tag"
          echo "unknown,$img,$remote_tag,OK,OK,," >> "$SUMMARY_CSV"
        else
          warn "  push failed: $remote_tag"
          echo "unknown,$img,$remote_tag,OK,FAILED,,push失败" >> "$SUMMARY_CSV"
        fi
      fi
    done < <(docker images --format '{{.Repository}}:{{.Tag}}' | grep -v '<none>')
  else
    for csvf in $csv_files; do
      local gname
      gname=$(basename "$(dirname "$csvf")")
      info "处理组: $gname ($(basename "$csvf"))"

      while IFS=',' read -r _ _ img _ _ _ _ _ status _; do
        [ "$status" != "OK" ] && continue
        [ -z "$img" ] && continue

        info "  处理: $img"

        local safe_img
        safe_img=$(echo "$img" | tr '/:@' '__-')
        local remote_tag="$registry_host/$project/$safe_img"
        local date_tag
        date_tag="$registry_host/$project/${safe_img}-$(date +%Y%m%d)"

        if docker tag "$img" "$remote_tag" 2>>"$RUN_DIR/import.log"; then
          log "    tag: $remote_tag"

          local push_ok=true
          if log_net "docker push $remote_tag" docker push "$remote_tag" 2>>"$RUN_DIR/import.log"; then
            log "    push 成功"
          else
            warn "    push 失败"
            push_ok=false
          fi

          if [ "$push_ok" = true ]; then
            docker tag "$img" "$date_tag" 2>>"$RUN_DIR/import.log"
            log_net "docker push $date_tag" docker push "$date_tag" 2>>"$RUN_DIR/import.log"
            log "    日期tag: $date_tag"
          fi

          if $push_ok; then
            echo "$gname,$img,$remote_tag,OK,OK,$date_tag," >> "$SUMMARY_CSV"
          else
            echo "$gname,$img,$remote_tag,OK,FAILED,,push失败" >> "$SUMMARY_CSV"
          fi
        else
          warn "    tag 失败"
          echo "$gname,$img,$remote_tag,FAILED_TAG,,,tag失败" >> "$SUMMARY_CSV"
        fi
      done < <(tail -n +2 "$csvf")
    done
  fi

  info "========================================"
  info "  Harbor 模式完成"
  info "  加载成功: $load_ok/$load_total"
  info "  汇总: $SUMMARY_CSV"
  info "========================================"
  log "日志: $RUN_DIR/import.log"
}

# ============================================================
# 主入口
# ============================================================
main() {
  log_init import-images
  log_diag_register docker
  case "${1:-}" in
    check)      shift; mode_check "${1:-}" ;;
    load-only)  shift; mode_load_only "${1:-}" ;;
    registry)   shift; mode_registry "${1:-}" "${2:-}" ;;
    harbor)     shift; mode_harbor "${1:-}" "${2:-}" ;;
    --version|-v)
      echo "import-images.sh $VERSION"
      ;;
    --help|-h|"")
      echo ""
      echo "Docker 镜像批量导入工具 $VERSION"
      echo ""
      echo "用法:"
      echo "  $0 check [目录]                    # 只校验文件完整性"
      echo "  $0 load-only [目录]                # 校验 + docker load"
      echo "  $0 registry [目录] [URL]           # load + push 到 registry 私服"
      echo "  $0 harbor [目录] [URL/项目]        # load + push 到 Harbor"
      echo ""
      echo "示例:"
      echo "  $0 check ./submissions"
      echo "  $0 load-only ./submissions"
      echo "  $0 registry ./submissions localhost:5000"
      echo "  $0 harbor ./submissions registry.internal:443/base"
      echo ""
      echo "目录默认为 ./submissions"
      echo "registry URL 默认为 localhost:5000"
      echo "harbor URL 默认为 registry.internal:443/base"
      echo ""
      ;;
    *)
      err "未知模式: $1"
      echo "用法: $0 {check|load-only|registry|harbor} [参数]"
      echo "运行 $0 --help 查看详情"
      exit 1
      ;;
  esac
}

# 只在直接执行时跑主流程（被测试框架 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
