#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# redact.sh — 日志脱敏（S6，2027-01-01 台账）：日志外发（包括发给 AI 助手）前打码
# 代理口令、token/secret 类键值、IPv4 地址。
#
# 用法：
#   bash redact.sh FILE... [-o DIR]        # 逐个文件脱敏 -> FILE.redacted（或 DIR/原相对路径）
#   bash redact.sh DIR [-o DIR]            # 递归处理目录下的普通文件（-o 保留子目录结构）
#   bash redact.sh - <<'EOF'               # stdin -> stdout（管道用法）
#   ...日志...
# EOF
#
# 规则（按序套用）：
#   1. Authorization / Proxy-Authorization: Bearer|Basic <token> -> 保留头名与方案，值打码
#   2. scheme://user:pass@host        -> scheme://REDACTED:REDACTED@（代理/带凭据的 URL）
#   3. sshpass -p <pass>              -> sshpass -p REDACTED
#   4. --password/--token/--secret 等带空格取值 -> --password REDACTED
#   5. password/passwd/pass/passphrase/token/secret/api_key/private-key、
#      client-key-data/client-certificate-data/certificate-authority-data 等 key[=:] 值
#      -> key=REDACTED（带引号的多词值整段打码；含脚本日志的 `login pass : xxx` 形态）
#   6. IPv4 -> <ip1>/<ip2>/... 稳定占位（同一 IP 同一占位，保留对应关系便于排查）；
#      127.0.0.1 与 0.0.0.0 保留。
#
# 输入永不修改；原文件与脱敏副本并存，比对无忧。-o 与输入同目录会拒绝（防覆盖原文件）；
# 目录输出保留相对路径（子目录同名文件不互相覆盖）；含 NUL 的二进制文件跳过并告警
# （按文本处理会改写字节却脱不了敏）。IPv6 不在本工具范围（按需手工复核）。
# 离线工具：无 root、无网络、只依赖 awk（mawk/gawk/busybox awk 均可——只用了
# match()/substr()/数组这些 POSIX 特性，没用 IGNORECASE 与替换串反向引用）。
set -Eeuo pipefail
VERSION="1.0"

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

usage() {
    cat <<EOF
redact.sh v$VERSION - mask proxy passwords, tokens and IPs before sharing logs
                  (offline tool; inputs are never modified)

Usage: bash redact.sh FILE|DIR... [-o OUTDIR]   files -> <file>.redacted (or OUTDIR/<relpath>)
       bash redact.sh -                          stdin -> stdout

Masks:
  Authorization / Proxy-Authorization: Bearer|Basic <token> -> <scheme> REDACTED
  scheme://user:pass@host             -> scheme://REDACTED:REDACTED@
  sshpass -p <pass>                   -> sshpass -p REDACTED
  --password/--token/--secret <value> -> REDACTED
  password/passphrase/token/secret/api_key/private-key/client-key-data [=:] value -> REDACTED
  (quoted multi-word values are masked as a whole)
  IPv4 addresses                      -> <ip1>/<ip2>/... (stable per run; 127.0.0.1 and 0.0.0.0 kept)

Notes: -o must differ from the input dir (inputs are never modified); directory output keeps
relative paths; binary files (NUL bytes) are skipped with a warning.
Tips: review the output before sending; redaction is best-effort, not a security boundary.
EOF
}

# 单行脱敏（stdin -> stdout）。规则顺序：Authorization -> URL -> sshpass -> flag 空格取值 -> 键值 -> IP。
redact_stream() {
    awk '
        # 从 pos 起吃掉一个值（引号包住的多词串整段吃；否则吃到空白/分隔符），返回值之后的 pos
        function skip_value(line, pos,    q, ch) {
            if (pos > length(line)) return pos
            ch = substr(line, pos, 1)
            if (ch == "\"" || ch == "\047") {
                q = ch
                pos++
                while (pos <= length(line) && substr(line, pos, 1) != q) pos++
                if (pos <= length(line)) pos++
                return pos
            }
            while (pos <= length(line)) {
                ch = substr(line, pos, 1)
                if (ch == " " || ch == "\t" || ch == "\"" || ch == "\047" || ch == ";" || ch == "|" || ch == "&" || ch == ")") break
                pos++
            }
            return pos
        }
        function redact_auth(line,    out, pos, low, m, vpos, ch, q, vend) {
            # 保留头名与方案（Bearer/Basic），只打码值；支持 JSON 引号形态（"Authorization": "Bearer x"）
            # 且不吞掉值尾部的闭合引号（引号在值前时原样保留，值自身带引号则连引号一起打码）
            # 大小写不敏感（AUTHORIZATION / BEARER 全大写同样打码）：用 tolower 匹配、原串取值
            out = ""
            pos = 1
            low = tolower(line)
            while (match(substr(low, pos), /(proxy-)?authorization["]?[[:space:]]*:[[:space:]]*["]?(bearer|basic)[[:space:]]+/)) {
                m = substr(line, pos + RSTART - 1, RLENGTH)
                out = out substr(line, pos, RSTART - 1) m
                vpos = pos + RSTART - 1 + RLENGTH
                ch = substr(line, vpos, 1)
                if (ch == "\"" || ch == "\047") {
                    q = ch
                    vend = vpos + 1
                    while (vend <= length(line) && substr(line, vend, 1) != q) vend++
                    if (vend <= length(line)) vend++
                    out = out q "REDACTED" q
                    pos = vend
                } else {
                    out = out "REDACTED"
                    pos = skip_value(line, vpos)
                }
            }
            return out substr(line, pos)
        }
        function redact_url(line,    out, pos, m, scheme) {
            # 同上：scheme 保留、凭据打码；pos 推进防止替换文本被重扫
            out = ""
            pos = 1
            while (match(substr(line, pos), /[A-Za-z][A-Za-z0-9+.-]*:\/\/[^\/@[:space:]]*(:[^\/@[:space:]]*)?@/)) {
                out = out substr(line, pos, RSTART - 1)
                m = substr(line, pos + RSTART - 1, RLENGTH)
                scheme = substr(m, 1, index(m, "://") - 1)
                out = out scheme "://REDACTED:REDACTED@"
                pos = pos + RSTART - 1 + RLENGTH
            }
            return out substr(line, pos)
        }
        function redact_sshpass(line,    out, pos, low, m) {
            out = ""
            pos = 1
            low = tolower(line)
            while (match(substr(low, pos), /sshpass[[:space:]]+-p[[:space:]]+/)) {
                m = substr(line, pos + RSTART - 1, RLENGTH)
                out = out substr(line, pos, RSTART - 1) m "REDACTED"
                pos = pos + RSTART - 1 + RLENGTH
                pos = skip_value(line, pos)
            }
            return out substr(line, pos)
        }
        function redact_flag_space(line,    re, out, pos, low, m) {
            # 旗标与取值用空格分隔（--token abc / --password S3cret）；键名大小写不敏感
            re = "--(password|passwd|pass|token|secret|api[-_]?key|private[-_]?key|client[-_]?key[-_]?data|client[-_]?certificate[-_]?data|certificate[-_]?authority[-_]?data)[[:space:]]+"
            out = ""
            pos = 1
            low = tolower(line)
            while (match(substr(low, pos), re)) {
                m = substr(line, pos + RSTART - 1, RLENGTH)
                out = out substr(line, pos, RSTART - 1) m "REDACTED"
                pos = pos + RSTART - 1 + RLENGTH
                pos = skip_value(line, pos)
            }
            return out substr(line, pos)
        }
        function redact_kv(line,    re, out, pos, low, mstart, prev, first, camel, key) {
            # key 可选引号 + 分隔符 [: =] 后跟值：带引号的多词值整段吃，否则吃到空白/引号
            # 键名大小写不敏感（PASSWORD / TOKEN / API_KEY 等全大写同样打码，用 tolower 匹配、原串取值）
            # 键前要求词边界：绕过 bypass=1 / compass=2 里的小写 pass；下划线算边界（KUBE_TOKEN）、
            # CamelCase 新词也算边界（AuthToken 打码）
            re = "(pass(word|wd|phrase)?|passphrase|authtoken|token|secret[_-]?key|secret|api[_-]?key|ssl[_-]?key|private[_-]?key|client[_-]?key[_-]?data|client[_-]?certificate[_-]?data|certificate[_-]?authority[_-]?data|pw|sshpass)[\"\047]?[[:space:]]*[:=][[:space:]]*"
            out = ""
            pos = 1
            low = tolower(line)
            while (match(substr(low, pos), re)) {
                mstart = pos + RSTART - 1
                prev = (mstart > 1) ? substr(line, mstart - 1, 1) : ""
                first = substr(line, mstart, 1)
                camel = (prev ~ /[a-z]/ && first ~ /[A-Z]/)
                if (prev ~ /[A-Za-z0-9]/ && !camel) {
                    out = out substr(line, pos, mstart - pos + 1)
                    pos = mstart + 1
                    continue
                }
                key = substr(line, mstart, RLENGTH)
                out = out substr(line, pos, mstart - pos) key "REDACTED"
                pos = mstart + RLENGTH
                pos = skip_value(line, pos)
            }
            return out substr(line, pos)
        }
        function redact_ips(line,    out, pos, ip) {
            out = ""
            pos = 1
            while (match(substr(line, pos), /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
                out = out substr(line, pos, RSTART - 1)
                ip = substr(line, pos + RSTART - 1, RLENGTH)
                if (ip == "127.0.0.1" || ip == "0.0.0.0") {
                    out = out ip
                } else {
                    if (!(ip in ipmap)) { ipseq++; ipmap[ip] = "<ip" ipseq ">" }
                    out = out ipmap[ip]
                }
                pos = pos + RSTART - 1 + RLENGTH
            }
            return out substr(line, pos)
        }
        {
            n_auth += 0; n_url += 0; n_flag += 0; n_kv += 0; n_ip += 0
            line = $0
            after = redact_auth(line);       if (after != line) { n_auth++; line = after }
            after = redact_url(line);        if (after != line) { n_url++;  line = after }
            after = redact_sshpass(line);    if (after != line) { n_flag++; line = after }
            after = redact_flag_space(line); if (after != line) { n_flag++; line = after }
            after = redact_kv(line);         if (after != line) { n_kv++;   line = after }
            after = redact_ips(line);        if (after != line) { n_ip++;   line = after }
            print line
        }
        END {
            # 统计打到 stderr：不污染脱敏正文，给人看「打了多少」
            printf "[ok] redacted lines: auth=%d url=%d flag=%d kv=%d ip=%d\n", n_auth, n_url, n_flag, n_kv, n_ip > "/dev/stderr"
        }
    '
}

# 二进制探测：前 8KB 含 NUL 即视为二进制（当文本处理会改字节却脱不了敏）
is_binary_file() { # $1=file
    local n
    n=$(LC_ALL=C head -c 8192 "$1" | LC_ALL=C tr -cd '\000' | LC_ALL=C wc -c) || n=0
    [ "${n:-0}" -gt 0 ]
}

# 规范化绝对路径（目标本身可不存在；父目录尽量解析真实路径）
abs_path() { # $1=path
    local p=$1 d b
    if [ -d "$p" ]; then (cd "$p" && pwd -P); return 0; fi
    d=$(dirname -- "$p"); b=$(basename -- "$p")
    if [ -d "$d" ]; then printf '%s/%s\n' "$(cd "$d" && pwd -P)" "$b"; else printf '%s\n' "$p"; fi
}

# 单文件脱敏：$1=输入文件 $2=可选输出目录（缺省写 <file>.redacted） $3=输出相对路径（目录模式保留子目录）
# 输入永不修改：dst 与 src 是同一文件时拒绝；输出先写临时文件再原子替换；二进制文件跳过并告警。
redact_file() { # $1=input $2=outdir(optional) $3=relpath(optional)
    local src="$1" outdir="${2:-}" rel="${3:-}"
    [ -f "$src" ] || { echo "[ERROR] input file not found: $src" >&2; return 1; }
    # 同名输出跳过 .redacted 二次处理（redact_dir 已过滤，直接调用时兜底）
    case "$src" in *.redacted) echo "[skip] $src (already redacted)" >&2; return 0 ;; esac
    local dst
    if [ -n "$outdir" ]; then
        [ -d "$outdir" ] || { echo "[ERROR] output dir not found: $outdir" >&2; return 1; }
        if [ -z "$rel" ]; then rel=$(basename -- "$src"); fi
        dst="$outdir/$rel"
        mkdir -p -- "$(dirname -- "$dst")" || return 1
    else
        dst="$src.redacted"
    fi
    # -o 指向输入自己的目录 -> dst == src：重定向会先截断输入，直接拒绝
    if [ "$(abs_path "$src")" = "$(abs_path "$dst")" ]; then
        echo "[ERROR] output would overwrite input: $src (choose a different -o dir)" >&2
        return 1
    fi
    if is_binary_file "$src"; then
        echo "[warn] skip binary file: $src (not redacted - handle manually or archive as-is)" >&2
        return 0
    fi
    local tmp
    tmp=$(mktemp "$(dirname -- "$dst")/.redact.XXXXXX") || return 1
    if ! redact_stream < "$src" > "$tmp"; then
        rm -f -- "$tmp"
        return 1
    fi
    mv -f -- "$tmp" "$dst"
    echo "[ok] $src -> $dst" >&2
}

# 目录递归：普通文件逐个脱敏（-o 时保留相对路径，子目录同名文件不覆盖），
# 跳过已有的 .redacted；输出目录不能与输入同目录。
redact_dir() { # $1=目录 $2=可选输出目录
    local d="$1" outdir="${2:-}" f rel
    [ -d "$d" ] || { echo "[ERROR] input dir not found: $d" >&2; return 1; }
    if [ -n "$outdir" ]; then
        [ -d "$outdir" ] || { echo "[ERROR] output dir not found: $outdir" >&2; return 1; }
        if [ "$(abs_path "$d")" = "$(abs_path "$outdir")" ]; then
            echo "[ERROR] output dir is the input dir itself: $outdir (would overwrite inputs)" >&2
            return 1
        fi
    fi
    while IFS= read -r f; do
        [ -f "$f" ] || continue
        case "$f" in *.redacted) continue ;; esac
        rel="${f#"$d"/}"
        redact_file "$f" "$outdir" "$rel" || return 1
    done < <(LC_ALL=C find "$d" -type f)
}

main() {
    # 离线脱敏工具默认不落盘：LOG_DIR 置空 = log_init 直接返回，stdout 保持纯净
    # （stdin 模式的输出就是脱敏正文，不能混进日志路径行）；要留运行痕迹时
    # 显式 export LOG_DIR=/tmp 再跑
    LOG_DIR="${LOG_DIR:-}"
    log_init redact
    local out="" args=()
    while [ $# -gt 0 ]; do
        case $1 in
            -o) out="${2:-}"; shift ;;
            -h|--help) usage; return 0 ;;
            *) args+=("$1") ;;
        esac
        shift
    done
    [ "${#args[@]}" -gt 0 ] || { usage >&2; return 1; }
    local rc=0 item
    for item in "${args[@]}"; do
        if [ "$item" = "-" ]; then
            redact_stream
        elif [ -d "$item" ]; then
            redact_dir "$item" "$out" || rc=1
        else
            redact_file "$item" "$out" || rc=1
        fi
    done
    return "$rc"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
