#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# setup-security.sh —— 主机安全基线：口令策略 / SSH 加固 / 公钥生命周期 / 应急账号 / 审计
#
# 设计文档: docs/环境运维安全手册.md（第九章是本脚本的产品化改造清单）
# 与 setup-time.sh 同一套家族判定: 只看机器上实际存在的包管理器，不查 os-release ID 表。
#
# 子命令:
#   password [-l N] [-y]           口令复杂度(pwquality) + 有效期(login.defs) + 失败锁定(faillock)
#                                  + 口令历史(pwhistory/opasswd)
#   ssh [-g GROUP] [--disable-password] [--force] [-y]
#                                  SSH 加固: 建 AllowGroups 组、下发 sshd_config.d/40-*.conf、
#                                  sshd -t 不过即回滚、reload(不 restart)。防锁死顺序内建
#   keys add -u USER [-c 注释] [-y] 追加公钥(从 stdin 读 __SECRET__pubkey= 行) + 700/600 + restorecon
#   keys revoke [-u USER] <标识>    按标识删公钥: 备份 -> 只删匹配行 -> 复核残留（默认全部本地家目录）
#   breakglass -a CIDR[,CIDR...] [-u NAME] [--pass-stdin] [-y]
#                                  应急账号 + 仅带外/跳板网段口令登录（sshd_config.d/50-*.conf）；
#                                  --pass-stdin 从 stdin 读 __SECRET__bgpass= 行（GUI 通道）
#   firewall CIDR[,CIDR...] [-y]    22 端口限运维网段: firewalld rich rule / ufw
#   auditd [-y]                     公钥/账号/权限文件改写监控（auditd 规则按家目录逐个生成）
#   logship <server> [port] [--tcp] [-y]
#                                  认证日志实时外送(rsyslog)，防本机日志被删
#   audit                           只读: 基线核对(表A) + 公钥指纹盘点
#   sweep                           只读: 回扫 UID0 / 全量 authorized_keys / cron / timer / NOPASSWD
#   status                          只读: 基线各组件是否已就位
#
# 防锁死红线（改 sshd 的两条子命令都走这一套，见 apply_sshd_safe）:
#   备份带日期副本 -> 写配置 -> sshd -t（失败先换旧参数名重试）-> 仍失败回滚全部改动 ->
#   systemctl reload（不断已有连接，绝不 restart）-> 回显生效值
#
# GUI 远端执行语义: 脚本以 `sudo bash setup-security.sh <子命令> ... -y` 直跑；
# 公钥/口令类敏感值经 stdin 的 "__SECRET__<key>=<值>" 行传入，不落命令行（远端 ps 可见）。
# ============================================================
set -Eeuo pipefail

VERSION="1.1"

if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

TIMESTAMP=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="${SECURITY_BACKUP_DIR:-/var/backups/security-config/$TIMESTAMP}"
ASSUME=0

# ---------- 路径覆盖（测试用；运行时不设即用发行版默认） ----------
SSHD_MAIN="${SSHD_MAIN:-/etc/ssh/sshd_config}"
SSHD_CONF_DIR="${SSHD_CONF_DIR:-/etc/ssh/sshd_config.d}"
SSHD_BIN="${SSHD_BIN:-}"                # 空则按 command -v sshd -> /usr/sbin/sshd 顺序探测
SSHD_SERVICE="${SSHD_SERVICE:-}"        # 空则按家族: deb=ssh / rhel=sshd
PWQUALITY_CONF="${PWQUALITY_CONF:-/etc/security/pwquality.conf}"
LOGIN_DEFS="${LOGIN_DEFS:-/etc/login.defs}"
FAILLOCK_CONF="${FAILLOCK_CONF:-/etc/security/faillock.conf}"
OPASSWD_FILE="${OPASSWD_FILE:-/etc/security/opasswd}"
PAM_DIR="${PAM_DIR:-/etc/pam.d}"
PAM_CONFIGS_DIR="${PAM_CONFIGS_DIR:-/usr/share/pam-configs}"
AUDIT_RULES="${AUDIT_RULES:-/etc/audit/rules.d/50-setup-security.rules}"
RSYSLOG_CONF="${RSYSLOG_CONF:-/etc/rsyslog.d/50-setup-security.conf}"
PASSWD_FILE="${PASSWD_FILE:-/etc/passwd}"
SUDOERS_FILE="${SUDOERS_FILE:-/etc/sudoers}"
SUDOERS_D="${SUDOERS_D:-/etc/sudoers.d}"
SWEEP_ROOT="${SWEEP_ROOT:-/}"           # sweep/audit 找 authorized_keys 的扫描根（测试指到临时目录）

DROPIN_HARDEN="40-setup-security.conf"
DROPIN_BREAKGLASS="50-breakglass.conf"

# 受管块的起止标记：块内内容整段归本脚本管，重复跑不叠加
BLOCK_BEGIN="# >>> SETUP-SECURITY-BEGIN (managed by setup-security.sh; do not edit inside) >>>"
BLOCK_END="# <<< SETUP-SECURITY-END <<<"

# 备份台账：本 run 改过的文件逐对记 "<备份副本> <原路径>"；新建文件记进 CREATED_FILES。
# sshd -t 不过时 restore_backups() 按它整体回滚。
BACKUP_MANIFEST=""
CREATED_FILES=""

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
    echo "[ERROR] setup-security.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    echo "Debug: sudo DEBUG=1 bash $0 ...  (full trace)" >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() { [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"; }

have() { # have CMD —— 存在性检查：command -v 的输出被 $() 吞掉，不写 >/dev/null（log-gaps swallow 棘轮）
    [ -n "$(command -v "$1")" ]
}

usage() {
    echo "setup-security.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-security.sh <action> [options]

Actions:
  password [-l N] [-y]                    password quality + aging + faillock + history
  ssh [-g GROUP] [--disable-password]
      [--force] [-y]                      sshd hardening via sshd_config.d drop-in
  keys add -u USER [-c COMMENT] [-y]      append a public key (key arrives on stdin as
                                          "__SECRET__pubkey=<key line>")
  keys revoke [-u USER] ID                remove authorized_keys lines matching ID
                                          (backup -> delete matching lines -> verify)
  breakglass -a CIDR[,CIDR...] [-u NAME] [--pass-stdin] [-y]
                                          emergency account: password login ONLY from the
                                          listed admin/OOB networks (sshd_config.d Match).
                                          --pass-stdin reads the password from a
                                          "__SECRET__bgpass=" line on stdin (GUI path);
                                          without it a random password is generated and
                                          printed once
  firewall CIDR[,CIDR...] [-y]            restrict ssh(22) to the given source cidrs
  port add <p[/proto]> <CIDR[,..]|--any> [-y]
                                          open a port on firewalld/ufw restricted to the
                                          listed sources (--any = everywhere; never for 22)
  port remove <p[/proto>] [-y]            remove every allow rule for that port/proto
  ports                                   read-only: exposure inventory (listeners, DNAT,
                                          K8s NodePort, NAT VMs) as a ---PORTS--- block
  auditd [-y]                              auditd watches for authorized_keys / account
                                          / sshd_config changes
  logship <server> [port] [--tcp] [-y]    ship auth logs to a central rsyslog server
  audit                                   read-only: baseline check + key fingerprints
  sweep                                   read-only: hunt stale/hidden access (UID0,
                                          all authorized_keys, cron, timers, sudoers)
  status                                  read-only: which baseline pieces are in place

Shared options: -y = non-interactive (the GUI always passes it)

Safety notes:
  * Every sshd change: dated backup -> write -> sshd -t (fall back to the legacy
    ChallengeResponseAuthentication name on old OpenSSH) -> reload (never restart);
    any failure restores every file touched in this run.
  * "ssh --disable-password" locks out password logins: deploy and verify a key first
    (keys add) and make sure the operator console authenticates by key.
EOF
}

# ---------- 家族判定（与 setup-time.sh 同一套：只认机器上真实存在的包管理器） ----------
detect_family() {
    if command -v apt-get >/dev/null 2>&1; then
        echo deb; return 0
    fi
    if command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        echo rhel; return 0
    fi
    if command -v zypper >/dev/null 2>&1; then
        die "openSUSE is not supported yet - install libpam-pwquality/auditd/rsyslog manually"
    fi
    return 1
}

# ---------- 通用小件 ----------

write_file() { # $1=路径；stdin=内容。统一出口：建目录 + 写入 + 台账一行（log-gaps 的改动函数必须有日志）
    local path=$1
    mkdir -p "$(dirname "$path")"
    cat > "$path"
    log_chg "write" "$path" "backup: $BACKUP_DIR"
}

backup_file() { # $1=路径：本 run 只备份第一次（保住改前原貌，失败回滚靠它）
    local f=$1 dest
    [ -f "$f" ] || return 0
    mkdir -p "$BACKUP_DIR"
    dest="$BACKUP_DIR/$(printf '%s' "${f#/}" | tr '/' '_')"
    if [ -e "$dest" ]; then
        return 0
    fi
    cp -a "$f" "$dest"
    BACKUP_MANIFEST="$BACKUP_MANIFEST$dest $f
"
    log_info "backup: $f -> $dest"
}

track_created() { # $1=本 run 新建的文件：原文件不存在、没有可还原的备份，失败回滚时直接删
    CREATED_FILES="$CREATED_FILES$1
"
}

restore_backups() { # 整体回滚：还原全部备份副本 + 删除本 run 新建的文件
    local pair dest src
    while IFS=' ' read -r dest src; do
        [ -n "$dest" ] || continue
        log_warn "restoring $src from backup"
        cp -a "$dest" "$src"
    done <<< "$BACKUP_MANIFEST"
    while IFS= read -r pair; do
        [ -n "$pair" ] || continue
        log_warn "removing created file $pair"
        rm -f "$pair"
    done <<< "$CREATED_FILES"
    BACKUP_MANIFEST=""
    CREATED_FILES=""
}

apply_managed_block() { # $1=目标文件；stdin=块内容（不含标记行）。已有受管块=整段替换；否则追加；新文件=带标记创建
    local file=$1 tmp="$1.block.$$"
    mkdir -p "$(dirname "$tmp")"
    cat > "$tmp"
    if [ -f "$file" ] && grep -qF -- "$BLOCK_BEGIN" "$file"; then
        backup_file "$file"
        awk -v begin="$BLOCK_BEGIN" -v end="$BLOCK_END" -v src="$tmp" '
            index($0, begin) == 1 { print; while ((getline l < src) > 0) print l; skip = 1; next }
            skip && index($0, end) == 1 { skip = 0; print; next }
            !skip { print }
        ' "$file" > "$file.new.$$"
        mv "$file.new.$$" "$file"
    elif [ -f "$file" ]; then
        backup_file "$file"
        {
            cat "$file"
            printf '%s\n' "$BLOCK_BEGIN"
            cat "$tmp"
            printf '%s\n' "$BLOCK_END"
        } > "$file.new.$$"
        mv "$file.new.$$" "$file"
    else
        mkdir -p "$(dirname "$file")"
        {
            printf '%s\n' "$BLOCK_BEGIN"
            cat "$tmp"
            printf '%s\n' "$BLOCK_END"
        } > "$file"
        log_chg "create" "$file" "managed block"
    fi
    rm -f "$tmp"
    log_chg "write" "$file" "managed block; backup: $BACKUP_DIR"
}

confirm_or_die() { # $1=动作摘要：tty 上确认；非 tty 必须显式 -y（GUI 模板永远带 -y）
    echo "============================================"
    echo " $1"
    echo "============================================"
    if [ "$ASSUME" -eq 1 ]; then
        return 0
    fi
    if [[ -t 0 ]]; then
        local reply
        read -r -p "Proceed? [y/N]: " reply
        case $reply in y|Y) ;; *) die "Cancelled" ;; esac
    else
        die "Non-interactive: pass -y"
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

apt_install() {
    apt_get install -y "$@"
}

apt_update() {
    apt_wait_idle
    apt-get -o DPkg::Lock::Timeout=600 \
            -o Acquire::Retries=3 \
            -o Acquire::http::Timeout=60 \
            -o Acquire::https::Timeout=60 \
            update
}

install_pkgs() { # $@=包名：deb 索引为空时 update 后重试一次（与 setup-time install_chrony 同口径）
    local family pm
    family=$(detect_family) || die "cannot tell the package family of this host (no apt-get/dnf/yum in PATH) - install [$*] manually, then re-run"
    if [ "$family" = deb ]; then
        if log_cmd "apt-get install $*" apt_install "$@"; then
            return 0
        fi
        # 注意: log_cmd … || die 保持在同一物理行——出网统计按行匹配，拆行会误报（log-gaps 棘轮）
        log_cmd "apt-get update" apt_update || die "apt-get update failed (another apt process may hold the lock; retry after it finishes)"
        echo "Retrying install after apt-get update ..."
        log_cmd "apt-get install $* (retry)" apt_install "$@" || die "packages [$*] still not installable after 'apt-get update' - install them manually, then re-run"
    else
        if command -v dnf >/dev/null 2>&1; then pm=dnf; else pm=yum; fi
        log_cmd "install $* ($pm)" env DEBIAN_FRONTEND=noninteractive "$pm" install -y "$@"
    fi
}

# ---------- GUI ↔ 脚本约定：密钥经 stdin（与 kvm-setup 的 secret_from_stdin 同语义） ----------
# 只认 "__SECRET__<key>=<值>" 行，其余行读出来就丢——sudo -S 的凭据行不会被误当密钥。
STDIN_SECRET_PREFIX="__SECRET__"

secret_from_stdin() { # $1=key，值打到 stdout；交互终端下提示输入；EOF 或 30s 静默未找到则 rc 1
    local key=$1 line
    if [[ -t 0 ]]; then
        local secret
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

# ---------- 用户 / 家目录 ----------

home_of() { # $1=用户名：从 getent passwd 解析家目录（sudo 下别用 $HOME 展开，RHEL 会强制指到 /root）
    local h
    h=$(getent passwd "$1" 2>/dev/null | awk -F: '{print $6}')
    if [ -n "$h" ]; then
        printf '%s\n' "$h"
        return 0
    fi
    return 1
}

uidgid_of() { # $1=用户名：回显 "uid:gid"（chown 用）
    getent passwd "$1" 2>/dev/null | awk -F: '{print $3":"$4}'
}

SEC_HOME_ALLOW="${SEC_HOME_ALLOW:-^/home/|^/root$}"  # 家目录白名单（枚举口径；测试指到临时目录）

local_home_entries() { # 全部「家目录真实存在」的本地账号，每行 "user home"；keys revoke / auditd 按它枚举
    local u h
    while IFS=' ' read -r u h; do
        [ -n "$u" ] || continue
        printf '%s\n' "$h" | grep -qE -- "$SEC_HOME_ALLOW" || continue
        [ -d "$h" ] || continue
        printf '%s %s\n' "$u" "$h"
    done < <(awk -F: '{print $1" "$6}' "$PASSWD_FILE" 2>/dev/null)
}

revoke_scope() { # $1=用户名（空=全部本地家目录）：回显 "user home" 行；用户不存在 rc 1（报错已回显），
                 # 调用方必须 || die——这个函数会进命令替换，die 在 $() 里不中止主流程
    local u=$1 h
    if [ -n "$u" ]; then
        h=$(home_of "$u")
        if [ -z "$h" ]; then
            echo "[ERROR] no such user: $u" >&2
            return 1
        fi
        printf '%s %s\n' "$u" "$h"
    else
        local_home_entries
    fi
}

fix_selinux_context() { # $1=.ssh 目录：RHEL 系 SELinux 启用时补上下文（上下文不对 sshd 直接拒公钥认证）
    local dir=$1
    command -v restorecon >/dev/null 2>&1 || return 0
    if command -v getenforce >/dev/null 2>&1 && [ "$(getenforce 2>/dev/null || echo Disabled)" = "Disabled" ]; then
        return 0
    fi
    log_cmd "restorecon $dir" restorecon -RFv "$dir"
}

# ---------- sshd 公共件（do_ssh / do_breakglass 共用） ----------

sshd_bin() {
    if [ -n "$SSHD_BIN" ]; then
        printf '%s\n' "$SSHD_BIN"
        return 0
    fi
    if command -v sshd >/dev/null 2>&1; then
        command -v sshd
        return 0
    fi
    if [ -x /usr/sbin/sshd ]; then
        echo /usr/sbin/sshd
        return 0
    fi
    die "sshd binary not found (openssh-server installed? or set SSHD_BIN=/path/to/sshd)"
}

ssh_service() { # deb=ssh / rhel=sshd；SSHD_SERVICE 可覆盖（socket 激活等非常规布局）
    if [ -n "$SSHD_SERVICE" ]; then
        printf '%s\n' "$SSHD_SERVICE"
        return 0
    fi
    case "$(detect_family 2>/dev/null || echo deb)" in
        rhel) echo sshd ;;
        *)    echo ssh ;;
    esac
}

sshd_validate() { # 只校验不重载：错误输出进事件文件（log_probe），终端安静
    local bin
    bin=$(sshd_bin)
    log_probe "sshd -t" "$bin" -t
}

swap_kbd_auth_name() { # $1=drop-in：新参数名是 OpenSSH 8.7+ 才认的（RHEL8/OpenSSH 8.0 只认旧名）；
                       # sshd -t 失败时换旧名再校验——这是「写完必过 sshd -t」的第二道兜底
    local f=$1
    [ -f "$f" ] || return 0
    if grep -q '^KbdInteractiveAuthentication' "$f"; then
        sed -i 's/^KbdInteractiveAuthentication/ChallengeResponseAuthentication/' "$f"
        log_warn "sshd rejected KbdInteractiveAuthentication (OpenSSH < 8.7); rewrote as ChallengeResponseAuthentication"
    fi
}

reload_sshd() { # 只 reload 不 restart：reload 不断已有连接——防锁死的关键一步
    local svc
    svc=$(ssh_service)
    log_cmd "reload $svc" systemctl reload "$svc" || die "systemctl reload $svc failed; configs are valid (sshd -t ok) but not loaded - check journalctl -u $svc"
}

apply_sshd_safe() { # $1=本次要生效的主 drop-in。校验失败先换旧参数名再试，仍失败整体回滚后 die
    local primary=$1
    if ! sshd_validate; then
        swap_kbd_auth_name "$primary"
        if ! sshd_validate; then
            restore_backups
            die "sshd -t failed after writing drop-ins; every file touched in this run was restored - inspect $SSHD_CONF_DIR manually"
        fi
    fi
    reload_sshd
}

ensure_sshd_include() { # 主配置缺 Include 行时补在第 1 行：d 文件里的加固值要压过主文件旧值，必须最先解析
    [ -f "$SSHD_MAIN" ] || die "missing $SSHD_MAIN (is openssh-server installed?)"
    if grep -qiE '^[[:space:]]*Include[[:space:]]+.*sshd_config' "$SSHD_MAIN"; then
        return 0
    fi
    backup_file "$SSHD_MAIN"
    sed -i "1iInclude $SSHD_CONF_DIR/*.conf" "$SSHD_MAIN"
    log_chg "include" "$SSHD_MAIN" "$SSHD_CONF_DIR/*.conf"
}

# ---------- password ----------

set_login_defs() { # $1=key $2=value：login.defs 里已有该键就地替换，没有就追加（幂等）
    local key=$1 val=$2
    backup_file "$LOGIN_DEFS"
    if grep -qE "^${key}[[:space:]]" "$LOGIN_DEFS" 2>/dev/null; then
        sed -i "s/^${key}[[:space:]].*/${key} ${val}/" "$LOGIN_DEFS"
    else
        printf '%s %s\n' "$key" "$val" >> "$LOGIN_DEFS"
    fi
    log_chg "set" "$LOGIN_DEFS:$key" "$val"
}

ensure_opasswd() { # pam_pwhistory 的历史库必须预建，否则历史静默不生效
    if [ -e "$OPASSWD_FILE" ]; then
        return 0
    fi
    : > "$OPASSWD_FILE"
    chmod 600 "$OPASSWD_FILE"
    chown root:root "$OPASSWD_FILE"
    log_chg "create" "$OPASSWD_FILE" "pam_pwhistory backend (600 root)"
}

write_pam_profiles_deb() { # deb 系正门：投递 pam-configs profile 再 pam-auth-update --package。
                           # 优先级: pwquality(1024) > pwhistory(512) > unix(256) —— pwhistory 要卡在
                           # pwquality 之后、pam_unix 落库之前；faillock 用 -Initial/-Final 段插两头
    write_file "$PAM_CONFIGS_DIR/setup-security-faillock" <<'PROFILE'
Name: Faillock brute-force protection (setup-security)
Default: yes
Priority: 0
Auth-Type: Additional
Auth-Initial:
	required			pam_faillock.so preauth audit silent deny=5 unlock_time=600 fail_interval=900
Auth-Final:
	[default=die]			pam_faillock.so authfail audit deny=5 unlock_time=600 fail_interval=900
PROFILE
    write_file "$PAM_CONFIGS_DIR/setup-security-pwhistory" <<'PROFILE'
Name: Password history (setup-security)
Default: yes
Priority: 512
Password-Type: Additional
Password:
	required			pam_pwhistory.so use_authtok remember=5 enforce_for_root
PROFILE
    log_cmd "pam-auth-update --package" pam-auth-update --package \
        || die "pam-auth-update failed - check $PAM_DIR/common-auth manually"
    if ! grep -q 'pam_faillock.so' "$PAM_DIR/common-auth" 2>/dev/null; then
        die "pam_faillock missing from $PAM_DIR/common-auth after pam-auth-update - run 'pam-auth-update' interactively and enable 'Faillock brute-force protection (setup-security)'"
    fi
    if ! grep -q 'pam_pwhistory.so' "$PAM_DIR/common-password" 2>/dev/null; then
        die "pam_pwhistory missing from $PAM_DIR/common-password after pam-auth-update - run 'pam-auth-update' interactively and enable 'Password history (setup-security)'"
    fi
}

insert_pam_line() { # $1=文件 $2=插入位置正则（首个匹配行之前） $3=行内容。RHEL 系 pwhistory 用：
                    # 追加到末尾会在 pam_unix(sufficient) 成功后被短路，必须插在它前面
    local f=$1 re=$2 line=$3 tmp="$1.new.$$"
    backup_file "$f"
    awk -v re="$re" -v line="$line" '
        !done && $0 ~ re { print line; done = 1 }
        { print }
    ' "$f" > "$tmp"
    mv "$tmp" "$f"
    log_chg "pam" "$f" "inserted before /$re/"
}

enable_faillock_pam_rhel() { # authselect 正门开 with-faillock；pwhistory 无现成 feature，插当前栈文件
    if ! command -v authselect >/dev/null 2>&1 || ! authselect current >/dev/null 2>&1; then
        die "authselect not available/active - add pam_faillock + pam_pwhistory lines to $PAM_DIR/system-auth manually (keep them before the pam_unix password line)"
    fi
    log_cmd "authselect enable-feature with-faillock" authselect enable-feature with-faillock \
        || die "authselect enable-feature with-faillock failed - enable it manually, then re-run"
    log_cmd "authselect apply-changes" authselect apply-changes
    if ! grep -q 'pam_faillock.so' "$PAM_DIR/system-auth" 2>/dev/null; then
        die "pam_faillock missing from $PAM_DIR/system-auth after authselect - run 'authselect enable-feature with-faillock' manually"
    fi
    # [warn] 语义：这组手插行会被下一次 authselect apply-changes 冲掉，重跑本子命令即可恢复
    local f
    for f in system-auth password-auth; do
        [ -f "$PAM_DIR/$f" ] || continue
        if grep -q 'pam_pwhistory.so' "$PAM_DIR/$f"; then
            continue
        fi
        if grep -qE '^password[[:space:]].*pam_unix' "$PAM_DIR/$f"; then
            insert_pam_line "$PAM_DIR/$f" '^password[[:space:]].*pam_unix' \
                'password    required     pam_pwhistory.so    use_authtok remember=5 enforce_for_root'
        else
            printf 'password    required     pam_pwhistory.so    use_authtok remember=5 enforce_for_root\n' >> "$PAM_DIR/$f"
            log_warn "no pam_unix password line found in $PAM_DIR/$f; pwhistory appended at end - verify the stack order manually"
        fi
        log_chg "pam" "$PAM_DIR/$f" "pam_pwhistory enabled (authselect apply-changes will revert this; re-run to restore)"
    done
}

do_password() { # password [-l N] [-y]
    need_root "$@"
    local minlen="${SEC_MINLEN:-12}" opt OPTIND=1
    while getopts ":l:yh" opt; do
        case $opt in
            l) minlen=$OPTARG ;;
            y) ASSUME=1 ;;
            h) usage; exit 0 ;;
            \?) die "unknown option: -$OPTARG" ;;
        esac
    done
    case "$minlen" in ''|*[!0-9]*) die "-l expects a number, got: $minlen" ;; esac
    if [ "$minlen" -lt 12 ]; then
        log_warn "minlen=$minlen is below the 12-char baseline; kept as requested"
    fi

    confirm_or_die "Password baseline: minlen=$minlen, 4 char classes, PASS_MAX_DAYS=90/MIN=7/WARN=14, faillock deny=5/600s, pwhistory remember=5"

    # 复杂度（pwquality 受管块；retry=3 与 pam 行一致）
    apply_managed_block "$PWQUALITY_CONF" <<PWQ
# 口令复杂度: 长度 >= $minlen，四类字符各至少 1 个，禁字典词
minlen = $minlen
dcredit = -1
ucredit = -1
lcredit = -1
ocredit = -1
dictcheck = 1
retry = 3
PWQ

    # 有效期（login.defs 全局默认；存量用户的生效口径用 chage 单独处理，本命令不批量改）
    set_login_defs PASS_MAX_DAYS 90
    set_login_defs PASS_MIN_DAYS 7
    set_login_defs PASS_WARN_AGE 14
    set_login_defs PASS_MIN_LEN "$minlen"

    # 失败锁定参数（PAM 栈的接线在下面按家族走正门）
    apply_managed_block "$FAILLOCK_CONF" <<'FL'
# 连续 5 次失败锁 10 分钟（900s 窗口内计数）；root 不豁免时另配 even_deny_root
deny = 5
unlock_time = 600
fail_interval = 900
FL
    ensure_opasswd

    local family
    family=$(detect_family) || die "cannot tell the package family (no apt-get/dnf/yum in PATH) - wire pam_faillock/pam_pwhistory into PAM manually"
    if [ "$family" = deb ]; then
        write_pam_profiles_deb
    else
        enable_faillock_pam_rhel
    fi

    echo ""
    echo "Password baseline applied. Existing users keep their current chage values;"
    echo "per-user aging: chage -M 90 -m 7 -W 14 <user>"
    echo "Verify: setup-security.sh status"
    echo "[STATUS] ok"
}

# ---------- ssh ----------

build_ssh_hardening_conf() { # $1=AllowGroups 组名(可空=不写白名单) $2=1=关密码登录
    local group=$1 closepw=$2
    cat <<EOF
# setup-security.sh v$VERSION sshd hardening
# 防锁死: 改前备份在 \$BACKUP_DIR -> sshd -t -> reload（不 restart）-> 新开连接验证
PermitRootLogin no
PubkeyAuthentication yes
KbdInteractiveAuthentication no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
LogLevel VERBOSE
UsePAM yes
EOF
    if [ "$closepw" = 1 ]; then
        echo "PasswordAuthentication no"
    fi
    if [ -n "$group" ]; then
        echo "AllowGroups $group"
    fi
}

do_ssh() { # ssh [-g GROUP] [--disable-password] [--force] [-y]
    need_root "$@"
    local group="" closepw=0 force=0
    while [ $# -gt 0 ]; do
        case $1 in
            -g) group=${2:-}; shift 2 ;;
            --disable-password) closepw=1; shift ;;
            --force) force=1; shift ;;
            -y) ASSUME=1; shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "unknown option: $1" ;;
        esac
    done
    [ -f "$SSHD_MAIN" ] || die "missing $SSHD_MAIN (is openssh-server installed?)"

    local dropin="$SSHD_CONF_DIR/$DROPIN_HARDEN"
    local summary="sshd hardening: PermitRootLogin=no, MaxAuthTries=3, LogLevel=VERBOSE"
    if [ "$closepw" -eq 1 ]; then
        summary="$summary, PasswordAuthentication=no"
    fi
    if [ -n "$group" ]; then
        summary="$summary, AllowGroups=$group (members only!)"
    fi

    confirm_or_die "$summary"

    if [ -n "$group" ]; then
        # AllowGroups 指向不存在的组时 sshd -t 照样通过，但运行期所有人被拒——先建组是硬前置
        log_cmd "groupadd -f $group" groupadd -f "$group"
    fi
    ensure_sshd_include

    if [ -e "$dropin" ] && [ "$force" -ne 1 ]; then
        log_warn "$dropin already exists - keeping it (pass --force to overwrite); will still validate + reload"
    else
        local existed=0 tmpconf="$dropin.$$"
        if [ -e "$dropin" ]; then
            existed=1
        fi
        backup_file "$dropin"
        build_ssh_hardening_conf "$group" "$closepw" > "$tmpconf"
        mkdir -p "$SSHD_CONF_DIR"
        mv "$tmpconf" "$dropin"
        log_chg "write" "$dropin" "backup: $BACKUP_DIR"
        if [ "$existed" -eq 0 ]; then
            track_created "$dropin"
        fi
    fi

    apply_sshd_safe "$dropin"

    echo ""
    echo "Effective sshd values (sshd -T):"
    local bin
    bin=$(sshd_bin)
    if "$bin" -T >/dev/null 2>&1; then
        "$bin" -T 2>/dev/null | grep -E '^(permitrootlogin|passwordauthentication|pubkeyauthentication|maxauthtries|loglevel|allowgroups|usepam|kbdinteractiveauthentication) '
    else
        echo "[warn] sshd -T failed (host keys?); run it manually to confirm effective values"
    fi
    echo "Keep this session open and verify a NEW login before closing it."
    echo "[STATUS] ok"
}

# ---------- keys ----------

KEY_TYPES='ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp256|ecdsa-sha2-nistp384|ecdsa-sha2-nistp521|sk-ssh-ed25519@openssh.com|sk-ecdsa-sha2-nistp256@openssh.com'

is_pubkey_line() { # $1=候选行：公钥类型前缀 + 空格 + base64 体
    case $1 in
        ssh-ed25519\ *|ssh-rsa\ *|ecdsa-sha2-*\ *|sk-ssh-ed25519@openssh.com\ *|sk-ecdsa-sha2-*\ *) return 0 ;;
        *) return 1 ;;
    esac
}

do_keys_add() { # keys add -u USER [-c 注释] [-y]；公钥从 stdin 的 __SECRET__pubkey= 行来（可多把）
    need_root "$@"
    local user="" comment="" opt OPTIND=1
    while getopts ":u:c:yh" opt; do
        case $opt in
            u) user=$OPTARG ;;
            c) comment=$OPTARG ;;
            y) ASSUME=1 ;;
            h) usage; exit 0 ;;
            \?) die "unknown option: -$OPTARG" ;;
        esac
    done
    [ -n "$user" ] || die "keys add: -u <user> is required"

    local home ak dir uidgid
    home=$(home_of "$user") || die "no such user: $user"
    dir="$home/.ssh"
    ak="$dir/authorized_keys"
    uidgid=$(uidgid_of "$user")

    confirm_or_die "append public key(s) to $ak (owner comment: ${comment:-<none>})"

    mkdir -p "$dir"
    chmod 700 "$dir"
    chown "$uidgid" "$dir"
    log_chg "perm" "$dir" "700 $uidgid"
    local ak_existed=0
    if [ -f "$ak" ]; then
        ak_existed=1
    fi
    backup_file "$ak"
    if [ "$ak_existed" -eq 0 ]; then
        track_created "$ak"     # 新文件没有备份可还原，失败回滚时要删掉；旧文件走备份还原
    fi

    local keyline added=0 skipped=0 rejected=0
    local secret
    if secret=$(secret_from_stdin pubkey); then
        # stdin 语义：值是一整行公钥；也可能一次投多行（GUI 逐行下发时只认带前缀的行）
        while IFS= read -r keyline; do
            [ -n "$keyline" ] || continue
            if ! is_pubkey_line "$keyline"; then
                rejected=$((rejected + 1))
                log_warn "skipped non-publickey line on stdin (not one of: $KEY_TYPES)"
                continue
            fi
            if [ -f "$ak" ] && grep -qxF -- "$keyline" "$ak"; then
                skipped=$((skipped + 1))
                continue
            fi
            if [ -n "$comment" ]; then
                printf '# owner: %s added: %s\n' "$comment" "$(date +%F)" >> "$ak"
            fi
            printf '%s\n' "$keyline" >> "$ak"
            added=$((added + 1))
        done <<< "$secret"
    else
        die "keys add: no '__SECRET__pubkey=' line arrived on stdin - pass the key via stdin, not argv"
    fi

    if [ "$added" -gt 0 ]; then
        chmod 600 "$ak"
        chown "$uidgid" "$ak"
        log_chg "perm" "$ak" "600 $uidgid"
        fix_selinux_context "$dir"
    fi
    if [ "$added" -eq 0 ] && [ "$skipped" -eq 0 ]; then
        die "keys add: no usable public key on stdin (rejected $rejected line(s); expected a line starting with ssh-ed25519/ssh-rsa/ecdsa-sha2-*/sk-*)"
    fi
    log_ok "keys add: $added added, $skipped already present, $rejected rejected ($ak)"
    if [ "$added" -gt 0 ]; then
        log_try "fingerprint" ssh-keygen -lf "$ak"
    fi
    echo "[STATUS] ok"
}

do_keys_revoke() { # keys revoke [-u USER] <标识>：备份 -> 只删匹配行 -> 复核残留；不重建文件
    need_root "$@"
    local user="" opt ident="" OPTIND=1
    while getopts ":u:yh" opt; do
        case $opt in
            u) user=$OPTARG ;;
            y) ASSUME=1 ;;
            h) usage; exit 0 ;;
            \?) die "unknown option: -$OPTARG" ;;
        esac
    done
    shift $((OPTIND - 1))
    ident=${1:-}
    [ -n "$ident" ] || die "usage: keys revoke [-u user] <identifier>   e.g. keys revoke ops-zhangsan-laptop"
    # 标识要嵌入 sed /…/：先过字符白名单，杜绝注入
    case "$ident" in
        *[!A-Za-z0-9_@.-]*) die "invalid identifier: $ident (allowed: A-Z a-z 0-9 _ @ . -)" ;;
    esac

    local scope
    scope=$(revoke_scope "$user") || die "no such user: $user"
    local u h ak removed n_ok=0 n_skip=0 n_total=0
    while read -r u h; do
        ak="$h/.ssh/authorized_keys"
        [ -f "$ak" ] || continue
        if ! grep -q -- "$ident" "$ak"; then
            n_skip=$((n_skip + 1))
            continue
        fi
        backup_file "$ak"
        removed=$(grep -c -- "$ident" "$ak")
        sed -i "/$ident/d" "$ak"
        if grep -q -- "$ident" "$ak"; then
            log_warn "residual lines matching '$ident' remain in $ak - inspect manually"
        else
            n_ok=$((n_ok + 1))
        fi
        n_total=$((n_total + removed))
        log_chg "revoke" "$ak" "removed $removed line(s) matching '$ident'; backup: $BACKUP_DIR"
    done <<< "$scope"

    log_ok "keys revoke: $n_ok file(s) cleaned, $n_skip file(s) had no match, $n_total line(s) removed"
    if [ "$n_ok" -eq 0 ]; then
        log_warn "no authorized_keys contained '$ident' - check the identifier against the key ledger"
    fi
    echo "[STATUS] ok"
}

do_keys() { # keys add|revoke ...
    case "${1:-help}" in
        add)    shift; do_keys_add "$@" ;;
        revoke) shift; do_keys_revoke "$@" ;;
        *)      die "keys: unknown action '${1:-}' (use: keys add | keys revoke)" ;;
    esac
}

# ---------- breakglass ----------

build_breakglass_conf() { # $1=空格分隔的网段列表（validate_cidr_list 归一后）-> sshd Match 用逗号分隔
    local cidrs
    cidrs=$(printf '%s' "$1" | tr ' ' ',')
    cat <<EOF
# setup-security.sh v$VERSION break-glass account:
# 口令登录只对带外/跳板网段开放，其余来源一律密钥（防"全员密钥失效"的唯一后门）
Match Address $cidrs
    PasswordAuthentication yes
Match all
    PasswordAuthentication no
    PubkeyAuthentication yes
EOF
}

# ---------- 随机口令生成 ----------
# 字节流与游标是全局的（gen_random_password 每次调用重置）；sec_rand_mod 从中拒绝采样取均匀数
SEC_RAND_BYTES=()
SEC_RAND_I=0
SEC_RAND_B=0

sec_rand_mod() { # $1=结果变量名 $2=模数：拒绝采样取均匀 [0,mod)。crypto 字节直接 % 会有偏
                 # （如 %72 时，字节值 216-255 会让部分字符多采 ~2%），口令生成器不留这个偏。
                 # 注意 m 与 limit 分两条语句：同一 local 里写 limit=$((...m...)) 时，
                 # 算术展开先于赋值执行，set -u 下 m 还是未绑定（local 声明同行的坑）。
                 # 中间字节用全局 SEC_RAND_B：若声明成 local，printf -v "$1" 写的是本函数
                 # 的局部，调用方拿不到（调用方的 b 仍是未绑定）
    local m=$2 limit
    limit=$(( 256 / m * m ))
    while :; do
        SEC_RAND_B=${SEC_RAND_BYTES[SEC_RAND_I]:-0}
        SEC_RAND_I=$((SEC_RAND_I + 1))
        if [ "$SEC_RAND_B" -lt "$limit" ]; then
            printf -v "$1" '%s' "$(( SEC_RAND_B % m ))"
            return 0
        fi
    done
}

gen_random_password() { # 20 位：大小写/数字/安全特殊字符四类各至少 1——与本脚本 pwquality
                        # 的四类策略自洽（轮换用同风格口令能过自己的校验）。
                        # 特殊字符集刻意避开 shell/JSON/信封转写的高危与易混字符：
                        # $ ` \ | ; ' " / < > ( ) { } [ ] : 空格 一律不收。
                        # 随机源 openssl 优先、退回 /dev/urandom（head 先定量，不 SIGPIPE）。
    local lower="abcdefghijklmnopqrstuvwxyz"
    local upper="ABCDEFGHIJKLMNOPQRSTUVWXYZ"
    local digit="0123456789"
    local special="!@%^*_-+=."
    local pool="$lower$upper$digit$special"
    local hex i b j idx
    hex=""
    if command -v openssl >/dev/null 2>&1; then
        hex=$(openssl rand -hex 128) || hex=""
    fi
    if [ "${#hex}" -lt 256 ]; then
        hex=$(head -c 128 /dev/urandom | od -An -tx1 | tr -d ' \n')
    fi
    SEC_RAND_BYTES=()
    for ((i = 0; i < ${#hex}; i += 2)); do
        SEC_RAND_BYTES+=("$(( 16#${hex:i:2} ))")
    done
    SEC_RAND_I=0
    local -a cs=()
    # 头 4 位四类各一（保底），位置随机性靠末尾 Fisher-Yates 洗牌打散
    for idx in "$lower" "$upper" "$digit" "$special"; do
        sec_rand_mod b "${#idx}"
        cs+=("${idx:b:1}")
    done
    for ((i = 0; i < 16; i++)); do
        sec_rand_mod b "${#pool}"
        cs+=("${pool:b:1}")
    done
    for ((i = 19; i > 0; i--)); do
        sec_rand_mod j $(( i + 1 ))
        b=${cs[i]}
        cs[i]=${cs[j]}
        cs[j]=$b
    done
    local pw=""
    for ((i = 0; i < 20; i++)); do
        pw+="${cs[i]}"
    done
    printf '%s\n' "$pw"
}

do_breakglass() { # breakglass -a CIDR[,CIDR...] [-u NAME] [--pass-stdin] [-y] [--force]
    need_root "$@"
    local name="breakglass" cidrs="" force=0 pass_stdin=0
    while [ $# -gt 0 ]; do
        case $1 in
            -a) cidrs=${2:-}; shift 2 ;;
            -u) name=${2:-}; shift 2 ;;
            --pass-stdin) pass_stdin=1; shift ;;
            --force) force=1; shift ;;
            -y) ASSUME=1; shift ;;
            -h|--help) usage; exit 0 ;;
            *) die "unknown option: $1" ;;
        esac
    done
    [ -n "$cidrs" ] || die "breakglass: -a <cidr[,cidr...]> is required (the admin/OOB networks allowed to password-login)"
    # $() 里的报错不会中止主流程：validate 失败必须显式 return
    cidrs=$(validate_cidr_list "$cidrs") || return 1

    local dropin="$SSHD_CONF_DIR/$DROPIN_BREAKGLASS"
    confirm_or_die "break-glass account '$name' + sshd password login ONLY from: $cidrs"

    if id "$name" >/dev/null 2>&1; then
        log_info "user exists: $name"
    else
        log_cmd "useradd $name" useradd -m -s /bin/bash "$name"
    fi
    log_cmd "chage $name" chage -M 90 -m 7 -W 14 "$name"

    local pw
    if [ "$pass_stdin" -eq 1 ]; then
        # GUI 通道：口令经 stdin（__SECRET__bgpass= 行），不落命令行
        pw=$(secret_from_stdin bgpass) \
            || die "breakglass: --pass-stdin given, but no '__SECRET__bgpass=' line arrived on stdin"
        if [ "${#pw}" -lt 12 ]; then
            die "provided breakglass password is shorter than 12 chars - generate a strong one (e.g. openssl rand -base64 18)"
        fi
    else
        pw=$(gen_random_password)
        if [ "${#pw}" -lt 16 ]; then
            die "random password generation failed (got ${#pw} chars) - set one manually with 'passwd $name'"
        fi
    fi
    # 经管道直喂 chpasswd：口令不落临时文件、不进 argv（远端 ps 与日志都看不到）
    printf '%s:%s\n' "$name" "$pw" | log_cmd "set password for $name" chpasswd \
        || die "chpasswd failed - set one manually with 'passwd $name'"

    if [ -e "$dropin" ] && [ "$force" -ne 1 ]; then
        log_warn "$dropin already exists - keeping it (pass --force to overwrite)"
    else
        local existed=0 tmpconf="$dropin.$$"
        if [ -e "$dropin" ]; then
            existed=1
        fi
        backup_file "$dropin"
        build_breakglass_conf "$cidrs" > "$tmpconf"
        mkdir -p "$SSHD_CONF_DIR"
        mv "$tmpconf" "$dropin"
        log_chg "write" "$dropin" "break-glass match block; backup: $BACKUP_DIR"
        if [ "$existed" -eq 0 ]; then
            track_created "$dropin"
        fi
    fi
    ensure_sshd_include
    apply_sshd_safe "$dropin"

    echo ""
    echo "Emergency account ready. Record these once, then seal the password:"
    echo "     login user : $name"
    if [ "$pass_stdin" -eq 1 ]; then
        echo "[info] password taken from stdin - seal it now (two envelopes / vault with dual approval)"
    else
        # GUI 的日志面板会把本行打码（SecretFilter），CLI 场景当场可见
        echo "     login pass : $pw"
    fi
    echo "[warn] seal the password in two envelopes with separate custodians (or a vault with dual approval);"
    echo "       rotate every 90 days and drill the emergency login twice a year -"
    echo "       an untested break-glass account will fail exactly when you need it"
    echo "[STATUS] ok"
}

# ---------- firewall ----------

validate_cidr_list() { # $1=逗号/空格分隔的 CIDR/裸IP -> 归一为空格分隔回显；非法回显报错并 rc 1
                      # （die 不能用在 $() 里：命令替换不中止主流程，调用方必须 || die）
    local raw=$1 c out=""
    # shellcheck disable=SC2086
    for c in ${raw//,/ }; do
        case "$c" in
            */*|*.*|*:*) ;;          # CIDR / 裸 IPv4 / IPv6 都收（手册示例的 192.168.122.1 是裸地址）
            *) echo "[ERROR] invalid cidr: $c (expected e.g. 10.0.9.0/24)" >&2; return 1 ;;
        esac
        case "$c" in
            *[!0-9A-Fa-f./:]*) echo "[ERROR] invalid cidr: $c (bad characters)" >&2; return 1 ;;
        esac
        out="$out $c"
    done
    if [ -z "$out" ]; then
        echo "[ERROR] no cidr given" >&2
        return 1
    fi
    printf '%s\n' "${out# }"
}

do_firewall() { # firewall CIDR[,CIDR...] [-y]（手工解析：-y 放在网段前后都可以）
    need_root "$@"
    local cidrs=""
    local -a pos=()
    while [ $# -gt 0 ]; do
        case $1 in
            -y) ASSUME=1; shift ;;
            -h|--help) usage; exit 0 ;;
            --) shift; pos+=("$@"); break ;;
            *) pos+=("$1"); shift ;;
        esac
    done
    set -- ${pos[@]+"${pos[@]}"}
    cidrs=${1:-}
    [ -n "$cidrs" ] || die "usage: firewall <cidr>[,...]   e.g. firewall 192.168.122.0/24,10.0.9.0/24"
    # $() 里的报错不会中止主流程：validate 失败必须显式 return
    cidrs=$(validate_cidr_list "$cidrs") || return 1

    confirm_or_die "restrict ssh(22) to: $cidrs  (make sure this session's source is inside the list!)"

    if command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
        # firewalld 是 active 才动——init 步骤默认关 firewalld（K8s 装机铺路），这里绝不擅自拉起
        local c fam rule
        for c in $cidrs; do
            case "$c" in *:*) fam="ipv6" ;; *) fam="ipv4" ;; esac
            rule="rule family=\"$fam\" source address=\"$c\" port port=\"22\" protocol=\"tcp\" accept"
            if firewall-cmd --permanent --query-rich-rule="$rule" >/dev/null 2>&1; then
                log_info "rich rule already present: $c"
            else
                log_cmd "rich-rule add $c" firewall-cmd --permanent --add-rich-rule="$rule" \
                    || die "firewalld add-rich-rule failed for $c"
            fi
        done
        log_try "remove-service ssh" firewall-cmd --permanent --remove-service=ssh
        log_cmd "firewalld reload" firewall-cmd --reload \
            || die "firewalld reload failed - check 'firewall-cmd --list-all' before closing this session"
        echo "[ok] firewalld: ssh(22) now restricted to:$cidrs"
    elif command -v ufw >/dev/null 2>&1; then
        if ! ufw status 2>/dev/null | grep -q "Status: active"; then
            die "ufw is inactive - enabling it with default-deny may cut other ports; enable it manually first, then re-run"
        fi
        # ufw 首条命中即生效：deny 22 插在最前，allow-from 再逐条插到它前面，最终序 = [allow…] [deny]
        log_try "ufw deny 22/tcp" ufw insert 1 deny 22/tcp
        local c
        for c in $cidrs; do
            log_cmd "ufw allow from $c" ufw insert 1 allow from "$c" to any port 22 proto tcp \
                || die "ufw allow failed for $c"
        done
        ufw status verbose 2>/dev/null || true
        echo "[ok] ufw: ssh(22) now restricted to:$cidrs"
    else
        die "neither firewalld nor ufw found - apply the port-22 source restriction in your cloud security group / nftables manually"
    fi
    echo "Reminder: keep the bastion/OOB network inside the allow list, or the next reboot locks everyone out."
    echo "[STATUS] ok"
}

# ---------- port（放行/撤销，与 firewall 同族：firewalld rich rule / ufw，绝不擅自拉起） ----------

do_port() { # port add <port[/proto]> <CIDR[,..]|--any> [-y] | port remove <port[/proto]> [-y]
            # 手工解析：-y/--any 位置无关（与 do_firewall 同风格）
    need_root "$@"
    local action spec port proto any=0 cidrs="" src_desc="" qout added existing uout c fam rule s
    local changed=0
    local -a pos=()
    while [ $# -gt 0 ]; do
        case $1 in
            -y) ASSUME=1 ;;
            --any) any=1 ;;
            -h|--help) usage; exit 0 ;;
            --) shift; pos+=("$@"); break ;;
            *) pos+=("$1") ;;
        esac
        shift
    done
    set -- ${pos[@]+"${pos[@]}"}
    action=${1:-}
    spec=${2:-}
    [ "$action" = add ] || [ "$action" = remove ] \
        || die "usage: port add <port[/proto]> <cidr[,..]|--any> | port remove <port[/proto]>   e.g. port add 8080/tcp 192.168.122.0/24"
    [ -n "$spec" ] || die "usage: port $action <port[/proto]> [...]   e.g. port add 8080/tcp 192.168.122.0/24"
    port=${spec%%/*}
    proto=tcp
    case "$spec" in */*) proto=${spec#*/} ;; esac
    case "$proto" in tcp|udp) ;; *) die "bad protocol in '$spec' (tcp|udp)" ;; esac
    case "$port" in ''|*[!0-9]*) die "bad port in '$spec' (expected e.g. 8080 or 53/udp)" ;; esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "port out of range in '$spec' (1-65535)"

    if [ "$action" = add ]; then
        local rest=""
        shift 2
        while [ $# -gt 0 ]; do
            rest="${rest:+$rest,}$1"
            shift
        done
        if [ -n "$rest" ] && [ "$any" -eq 1 ]; then
            die "give a CIDR list or --any, not both"
        fi
        if [ -n "$rest" ]; then
            # $() 里报错不中止主流程：validate 失败必须显式 return（do_firewall 同款）
            cidrs=$(validate_cidr_list "$rest") || return 1
        elif [ "$any" -ne 1 ]; then
            die "port add needs a source CIDR list or --any - restrict sources whenever you can"
        fi
        if [ "$any" -eq 1 ] && [ "$port" = 22 ]; then
            die "port 22 is baseline-managed by the 'firewall' action (source-restricted) - use: firewall <cidr,...>"
        fi
        if [ -n "$cidrs" ]; then src_desc="from: $cidrs"; else src_desc="everywhere"; fi
        confirm_or_die "allow ${proto}/${port} ${src_desc} on firewalld/ufw (inactive backends stay untouched)"
    else
        if [ "$any" -eq 1 ] || [ "$#" -gt 2 ]; then
            die "port remove takes no source arguments (it drops every allow rule for ${proto}/${port})"
        fi
        confirm_or_die "remove every allow rule for ${proto}/${port} from firewalld/ufw (services behind it may become unreachable)"
    fi

    # firewalld active 判定不写 >/dev/null（log-gaps swallow 棘轮）：--state 输出进变量、看退出码
    # （与 do_firewall 的 rc 语义一致：active=rc 0，inactive/未运行=非 0；缺省 1 = 工具不存在）
    local fw_state="" fw_rc=1
    if have firewall-cmd; then
        if fw_state=$(firewall-cmd --state 2>&1); then
            fw_rc=0
        else
            fw_rc=$?
        fi
    fi

    if [ "$fw_rc" -eq 0 ]; then
        # firewalld 是 active 才动——init 步骤默认关 firewalld（K8s 装机铺路），这里绝不擅自拉起
        if [ "$action" = add ]; then
            local -a rules=()
            if [ -n "$cidrs" ]; then
                # shellcheck disable=SC2086
                for c in $cidrs; do
                    case "$c" in *:*) fam="ipv6" ;; *) fam="ipv4" ;; esac
                    rules+=("rule family=\"$fam\" source address=\"$c\" port port=\"$port\" protocol=\"$proto\" accept")
                done
            else
                # --any：不带 family/source 段，对 zone 内全部来源生效
                rules+=("rule port port=\"$port\" protocol=\"$proto\" accept")
            fi
            for rule in "${rules[@]}"; do
                # --query-rich-rule：规则不存在时 rc 1；真报错也走 add 分支，由 add 失败兜底报错
                if qout=$(firewall-cmd --permanent --query-rich-rule="$rule" 2>&1) && [ "$qout" = "yes" ]; then
                    log_info "rich rule already present, skip"
                else
                    log_cmd "rich-rule add [$rule]" firewall-cmd --permanent --add-rich-rule="$rule" \
                        || die "firewalld add-rich-rule failed - check 'firewall-cmd --list-all'"
                    changed=1
                fi
            done
            if [ "$changed" -eq 1 ]; then
                log_cmd "firewalld reload" firewall-cmd --reload \
                    || die "firewalld reload failed - check 'firewall-cmd --list-all' before closing this session"
                echo "[ok] firewalld: ${proto}/${port} now allowed (${src_desc})"
            else
                echo "[ok] firewalld: ${proto}/${port} already allowed - nothing to do"
            fi
        else
            existing=$(firewall-cmd --permanent --list-rich-rules 2>&1) || existing=""
            # 端口+协议匹配、来源不限：rich rule 文本里的 port port="<p>" protocol="<proto>"
            while IFS= read -r rule; do
                [ -n "$rule" ] || continue
                log_cmd "rich-rule remove" firewall-cmd --permanent --remove-rich-rule="$rule" \
                    || die "firewalld remove-rich-rule failed for: $rule"
                changed=1
            done < <(printf '%s\n' "$existing" | grep -F -- "port port=\"$port\" protocol=\"$proto\"")
            if [ "$changed" -eq 1 ]; then
                log_cmd "firewalld reload" firewall-cmd --reload \
                    || die "firewalld reload failed - check 'firewall-cmd --list-all' before closing this session"
                echo "[ok] firewalld: every allow rule for ${proto}/${port} removed"
            else
                echo "[ok] firewalld: no rich rule matches ${proto}/${port} - nothing to do"
            fi
        fi
        if [ "$changed" -eq 1 ]; then echo "[STATUS] changed"; else echo "[STATUS] skipped"; fi

    elif have ufw; then
        uout=$(ufw status 2>&1) || uout=""
        if ! printf '%s\n' "$uout" | grep -q "Status: active"; then
            die "ufw is inactive - enabling it with default-deny may cut other ports; enable it manually first, then re-run"
        fi
        # show added 是幂等检查的真源；老 ufw 不支持该子命令时退化为"靠 ufw 自身的 skip"
        added=$(ufw show added 2>&1) || added=""
        if [ "$action" = add ]; then
            local -a specs=()
            if [ -n "$cidrs" ]; then
                # shellcheck disable=SC2086
                for c in $cidrs; do
                    specs+=("allow from $c to any port $port proto $proto")
                done
            else
                specs+=("allow $port/$proto")
            fi
            for s in "${specs[@]}"; do
                # 幂等：ufw show added 逐字比对（do_firewall 的 ufw 分支没做这个检查，这里补上）
                if printf '%s\n' "$added" | grep -Fqx "ufw $s"; then
                    log_info "ufw rule already present, skip: ufw $s"
                else
                    # shellcheck disable=SC2086  # 规则串按词拆给 ufw
                    log_cmd "ufw $s" ufw $s || die "ufw failed for: ufw $s"
                    changed=1
                fi
            done
            if [ "$changed" -eq 1 ]; then
                echo "[ok] ufw: ${proto}/${port} now allowed (${src_desc})"
            else
                echo "[ok] ufw: ${proto}/${port} already allowed - nothing to do"
            fi
        else
            # 该端口的规则行 = "ufw allow <p>/<proto>" 或 "ufw allow from <c> to any port <p> proto <proto>"
            # \$ 锚定行尾，防 80/8080 子串误匹配
            while IFS= read -r s; do
                [ -n "$s" ] || continue
                s=${s#ufw }
                # shellcheck disable=SC2086  # 规则串按词拆给 ufw delete
                log_cmd "ufw delete" ufw --force delete $s || die "ufw delete failed for: $s"
                changed=1
            done < <(printf '%s\n' "$added" | grep -E "allow ${port}/${proto}\$|to any port ${port} proto ${proto}\$")
            if [ "$changed" -eq 1 ]; then
                echo "[ok] ufw: every allow rule for ${proto}/${port} removed"
            else
                echo "[ok] ufw: no allow rule matches ${proto}/${port} - nothing to do"
            fi
        fi
        if [ "$changed" -eq 1 ]; then echo "[STATUS] changed"; else echo "[STATUS] skipped"; fi

    else
        die "neither firewalld nor ufw found - apply the ${proto}/${port} allow rule in your cloud security group / nftables manually${fw_state:+ (firewalld probe: $fw_state)}"
    fi
}

# ---------- ports（只读端口面盘点） ----------
# 降级契约与 kvm-setup.sh do_inventory 同口径：任一段取不到只 [warn] + 空段，整份盘点不失败——
# "没有"和"失败"是两回事。GUI 解析 ---PORTS--- 与 ---END--- 之间的 kind|key|val 行，
# 缺 ---END--- 视为输出截断、整体丢弃。全程零新增 >/dev/null 与 || true（log-gaps 坏指标棘轮），
# 探测失败一律 2>&1 捕获后 log_warn（诊断见 AGENTS.md §给脚本加诊断）。

do_ports() {
    need_root
    local out names vm state mac ip line
    echo "port exposure audit (read-only): listeners / DNAT / K8s NodePort / NAT VMs"
    echo "---PORTS---"

    # ---- 本机监听（tcp/udp 各查一次，列布局一致：State Recv-Q Send-Q Local Peer Process） ----
    # 管理端口监听在 0.0.0.0/*/[::] 时在进程列打标记，分两级：
    #   [RISK]  2379/2375/10255 —— 本来就不该对外监听（etcd 无认证口、只读口该关）；
    #   [LIMIT] 6443/10250 —— apiserver/kubelet 默认就监听所有接口，靠防火墙限源即可
    #           （setup-security.sh port add ... <CIDR>）。每台节点都有，所以不叫 RISK，免得让人麻木
    if have ss; then
        out=$(ss -H -lntp 2>&1) || { log_warn "ss -lntp failed: $out"; out=""; }
        printf '%s\n' "$out" | awk '
            function tag(addr) {
                if (addr !~ /^0\.0\.0\.0:/ && addr !~ /^\*:/ && addr !~ /^\[::\]:/ && addr !~ /^:::/) return ""
                if (addr ~ /:(2379|2375|10255)$/) return "RISK"
                if (addr ~ /:(6443|10250)$/) return "LIMIT"
                return ""
            }
            {
                n = split($0, a, "\"")
                proc = (n >= 2 ? a[2] : "")
                t = tag($4)
                if (t != "") proc = (proc == "" ? "[" t "]" : proc " [" t "]")
                printf "listen|tcp|%s|%s\n", $4, proc
            }'
        out=$(ss -H -lnup 2>&1) || { log_warn "ss -lnup failed: $out"; out=""; }
        printf '%s\n' "$out" | awk '
            function tag(addr) {
                if (addr !~ /^0\.0\.0\.0:/ && addr !~ /^\*:/ && addr !~ /^\[::\]:/ && addr !~ /^:::/) return ""
                if (addr ~ /:(2379|2375|10255)$/) return "RISK"
                if (addr ~ /:(6443|10250)$/) return "LIMIT"
                return ""
            }
            {
                n = split($0, a, "\"")
                proc = (n >= 2 ? a[2] : "")
                t = tag($4)
                if (t != "") proc = (proc == "" ? "[" t "]" : proc " [" t "]")
                printf "listen|udp|%s|%s\n", $4, proc
            }'
    else
        log_warn "ss not found - listen section skipped"
    fi

    # ---- 已有入向映射（-j DNAT/REDIRECT；libvirt 的 MASQUERADE 是出向 SNAT，不列） ----
    if have iptables; then
        out=$(iptables -t nat -S 2>&1) || { log_warn "iptables -t nat -S failed: $out"; out=""; }
        printf '%s\n' "$out" | awk '/-j (DNAT|REDIRECT)/ {print "dnat|" $0}'
    elif have nft; then
        out=$(nft list ruleset 2>&1) || { log_warn "nft list ruleset failed: $out"; out=""; }
        printf '%s\n' "$out" | sed 's/^[[:space:]]*//' \
            | awk '/dnat|redirect/ && $1 !~ /^(table|chain|#|})/ {print "dnat|" $0}'
    else
        log_warn "neither iptables nor nft found - DNAT section skipped"
    fi

    # ---- K8s NodePort（kube-proxy 把它们开在本机所有接口上，和本地服务抢同一层网络栈） ----
    if have kubectl; then
        if [ -z "${KUBECONFIG:-}" ] && [ ! -f /etc/kubernetes/admin.conf ]; then
            log_warn "kubectl found but no credentials (no KUBECONFIG, no /etc/kubernetes/admin.conf) - NodePort section skipped"
        else
            # kubectl 是 Go 工具，直连 apiserver：NO_PROXY 必须覆盖集群网段（同 k8s-ops.sh setup_kube）
            local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
            export no_proxy="$np" NO_PROXY="$np"
            [ -n "${KUBECONFIG:-}" ] || export KUBECONFIG=/etc/kubernetes/admin.conf
            out=$(kubectl --request-timeout=10s get svc -A \
                    -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,TYPE:.spec.type,PORTS:.spec.ports[*].port,NODEPORT:.spec.ports[*].nodePort,PROTO:.spec.ports[*].protocol' 2>&1) \
                || { log_warn "kubectl get svc failed: $out"; out=""; }
            # 列: NS NAME TYPE PORTS NODEPORT PROTO（-A 自动前置命名空间列）；多端口逗号连在同一字段
            printf '%s\n' "$out" | awk -F'  +' '$3 == "NodePort" { print "nodeport|" $1 "/" $2 "|" $5 ":" $4 "/" $6 }'
        fi
    else
        log_warn "kubectl not found - NodePort section skipped"
    fi

    # ---- NAT VM（domifaddr 与 kvm-setup.sh inventory 同口径） ----
    if have virsh; then
        names=$(virsh list --all --name 2>&1) \
            || { log_warn "'virsh list' failed (libvirt not running?) - VM section left empty"; names=""; }
        while IFS= read -r vm; do
            [ -n "$vm" ] || continue
            state=$(virsh domstate "$vm" 2>&1) || state=unknown
            mac=""; ip=""
            if line=$(virsh domifaddr "$vm" 2>&1 | awk '/ipv4/ {print $2, $4; exit}'); then
                # shellcheck disable=SC2086
                read -r mac ip <<< "$line"
            fi
            printf 'vm|%s|%s|%s|%s\n' "$vm" "$state" "$ip" "$mac"
        done < <(printf '%s\n' "$names")
    else
        log_warn "virsh not found - KVM VM section skipped"
    fi

    echo "---END---"
    echo "[ok] port exposure audit finished (parsed table shows up in the GUI properties panel)"
    echo "[STATUS] ok"
}

# ---------- auditd ----------

do_auditd() { # auditd [-y]
    need_root "$@"
    local opt OPTIND=1
    while getopts ":yh" opt; do
        case $opt in
            y) ASSUME=1 ;;
            h) usage; exit 0 ;;
            \?) die "unknown option: -$OPTARG" ;;
        esac
    done

    confirm_or_die "auditd: watch authorized_keys / sshd_config / passwd / shadow / sudoers writes"

    if ! command -v augenrules >/dev/null 2>&1 && ! command -v auditctl >/dev/null 2>&1; then
        local family pkg
        family=$(detect_family) || die "cannot tell the package family - install auditd manually"
        case "$family" in
            deb)  pkg=auditd ;;
            rhel) pkg=audit ;;
        esac
        install_pkgs "$pkg"
    else
        echo "[info] auditd already installed"
    fi

    # -w 不递归：/home 只盯目录项本身，深层 authorized_keys 必须逐文件生成规则
    local tmp="$AUDIT_RULES.rules.$$"
    mkdir -p "$(dirname "$tmp")"
    {
        echo "-w $SSHD_MAIN -p wa -k sshcfg"
        echo "-w /etc/passwd -p wa -k acct"
        echo "-w /etc/shadow -p wa -k acct"
        echo "-w $SUDOERS_FILE -p wa -k sudo"
        echo "-w $SUDOERS_D/ -p wa -k sudo"
        local u h ak
        while read -r u h; do
            ak="$h/.ssh/authorized_keys"
            if [ -f "$ak" ]; then
                echo "-w $ak -p wa -k sshauth"
            fi
        done < <(local_home_entries)
    } > "$tmp"
    apply_managed_block "$AUDIT_RULES" < "$tmp"
    rm -f "$tmp"

    log_try "augenrules --load" augenrules --load
    log_cmd "enable auditd" systemctl enable --now auditd

    if auditctl -l 2>/dev/null | grep -qm1 sshauth; then
        echo "[ok] audit rules active in the kernel"
    else
        echo "[warn] rules file written but not confirmed in the kernel (container? run 'auditctl -l' manually)"
    fi
    echo "[STATUS] ok"
}

# ---------- logship ----------

do_logship() { # logship <server> [port] [--tcp] [-y]（手工解析：-y/--tcp 放在位置参数前后都可以）
    need_root "$@"
    local tcp=0
    local -a pos=()
    while [ $# -gt 0 ]; do
        case $1 in
            -y) ASSUME=1; shift ;;
            --tcp) tcp=1; shift ;;
            -h|--help) usage; exit 0 ;;
            --) shift; pos+=("$@"); break ;;
            *) pos+=("$1"); shift ;;
        esac
    done
    set -- ${pos[@]+"${pos[@]}"}
    local server="${1:-}" port="${2:-514}"
    [ -n "$server" ] || die "usage: logship <log-server> [port] [--tcp]"
    case "$port" in ''|*[!0-9]*) die "port must be a number, got: $port" ;; esac

    # 注意 ${tcp:-udp} 这类写法不行：tcp=0 也算"已设置"，会替成 0——用显式分支
    local proto="@" lbl="udp"
    if [ "$tcp" -eq 1 ]; then
        proto="@@"
        lbl="tcp"
    fi

    confirm_or_die "ship auth logs to $lbl $server:$port (real-time, survives local log deletion)"

    if ! command -v rsyslogd >/dev/null 2>&1; then
        install_pkgs rsyslog
    else
        echo "[info] rsyslog already installed"
    fi

    apply_managed_block "$RSYSLOG_CONF" <<RSYS
# 认证日志实时外送（防本机日志被删；等保口径 >= 180 天集中存储）
# server 侧需监听 $lbl $port（rsyslog: module(load="imtcp") / imudp）
auth,authpriv.*		${proto}${server}:${port}
RSYS
    log_cmd "restart rsyslog" systemctl restart rsyslog \
        || die "systemctl restart rsyslog failed - check 'rsyslogd -N1' for config errors"

    if systemctl is-active --quiet rsyslog; then
        echo "[ok] rsyslog active, forwarding auth logs to $server:$port"
    else
        log_warn "rsyslog is not active after restart - check journalctl -u rsyslog"
    fi
    echo "Verify on the collector: tcpdump/rgrep for this host's auth events."
    echo "[STATUS] ok"
}

# ---------- audit（只读：表A核对 + 指纹盘点） ----------

audit_print_kv() { # $1=key $2=value：机器可读行，GUI 后续按它解析
    printf 'sec: %s = %s\n' "$1" "${2:-<unknown>}"
}

audit_chk() { # $1=名称 $2=实际 $3=期望：对得上一行 ok，对不上一行 FAIL
    if [ "$2" = "$3" ]; then
        printf '[ok]   %-26s %s\n' "$1" "$2"
    else
        printf '[FAIL] %-26s %s (want %s)\n' "$1" "$2" "$3"
    fi
}

do_audit() {
    local bin="" eff=""
    if [ -n "$SSHD_BIN" ]; then bin=$SSHD_BIN
    elif command -v sshd >/dev/null 2>&1; then bin=$(command -v sshd)
    elif [ -x /usr/sbin/sshd ]; then bin=/usr/sbin/sshd
    fi
    if [ -n "$bin" ]; then
        eff=$("$bin" -T 2>/dev/null || true)
    fi
    if [ -n "$eff" ]; then
        local v
        v=$(awk '$1 == "permitrootlogin" {print $2}' <<< "$eff")
        audit_chk "sshd.PermitRootLogin" "$v" "no"
        audit_print_kv "sshd.permitrootlogin" "$v"
        v=$(awk '$1 == "maxauthtries" {print $2}' <<< "$eff")
        audit_chk "sshd.MaxAuthTries" "$v" "3"
        audit_print_kv "sshd.maxauthtries" "$v"
        v=$(awk '$1 == "loglevel" {print $2}' <<< "$eff")
        audit_chk "sshd.LogLevel" "$v" "VERBOSE"
        audit_print_kv "sshd.loglevel" "$v"
        v=$(awk '$1 == "passwordauthentication" {print $2}' <<< "$eff")
        printf '[info] %-26s %s (no = password login closed)\n' "sshd.PasswordAuthentication" "$v"
        audit_print_kv "sshd.passwordauthentication" "$v"
        v=$(awk '$1 == "allowgroups" {$1=""; sub(/^ /,""); print}' <<< "$eff")
        printf '[info] %-26s %s\n' "sshd.AllowGroups" "${v:-<none>}"
        audit_print_kv "sshd.allowgroups" "$v"
    else
        echo "[warn] sshd -T unavailable (no binary / no host keys / not root) - sshd items reported as unknown"
        audit_print_kv "sshd.effective" "<unavailable>"
    fi

    local v
    v=$(grep -E '^PASS_MAX_DAYS' "$LOGIN_DEFS" 2>/dev/null | awk '{print $2}')
    audit_chk "login.defs PASS_MAX_DAYS" "${v:-<unset>}" "90"
    audit_print_kv "password.pass_max_days" "$v"
    v=$(grep -E '^minlen' "$PWQUALITY_CONF" 2>/dev/null | awk '{print $3}')
    audit_chk "pwquality minlen" "${v:-<unset>}" "12"
    audit_print_kv "password.minlen" "$v"

    if grep -qs 'pam_faillock.so' "$PAM_DIR/common-auth" 2>/dev/null || grep -qs 'pam_faillock.so' "$PAM_DIR/system-auth" 2>/dev/null; then
        echo "[ok]   faillock wired into PAM"
        audit_print_kv "password.faillock" "yes"
    else
        echo "[FAIL] faillock not wired into PAM"
        audit_print_kv "password.faillock" "no"
    fi
    if grep -qs 'pam_pwhistory.so' "$PAM_DIR/common-password" 2>/dev/null || grep -qs 'pam_pwhistory.so' "$PAM_DIR/system-auth" 2>/dev/null; then
        echo "[ok]   pwhistory wired into PAM"
        audit_print_kv "password.pwhistory" "yes"
    else
        echo "[FAIL] pwhistory not wired into PAM"
        audit_print_kv "password.pwhistory" "no"
    fi

    if [ -f "$SSHD_CONF_DIR/$DROPIN_HARDEN" ]; then
        echo "[ok]   drop-in $SSHD_CONF_DIR/$DROPIN_HARDEN"
        audit_print_kv "ssh.dropin" "$SSHD_CONF_DIR/$DROPIN_HARDEN"
    else
        echo "[FAIL] drop-in $SSHD_CONF_DIR/$DROPIN_HARDEN missing"
        audit_print_kv "ssh.dropin" "<missing>"
    fi
    if [ -f "$SSHD_CONF_DIR/$DROPIN_BREAKGLASS" ]; then
        echo "[ok]   break-glass drop-in present"
        audit_print_kv "ssh.breakglass_dropin" "$SSHD_CONF_DIR/$DROPIN_BREAKGLASS"
    else
        echo "[info] break-glass drop-in not configured"
        audit_print_kv "ssh.breakglass_dropin" "<none>"
    fi
    if id breakglass >/dev/null 2>&1; then
        echo "[ok]   break-glass account exists (breakglass)"
        audit_print_kv "account.breakglass" "present"
    else
        echo "[info] break-glass account not created"
        audit_print_kv "account.breakglass" "<none>"
    fi

    if [ -f "$AUDIT_RULES" ]; then
        echo "[ok]   audit rules: $AUDIT_RULES"
        audit_print_kv "audit.rules" "$AUDIT_RULES"
    else
        echo "[FAIL] audit rules missing"
        audit_print_kv "audit.rules" "<missing>"
    fi
    if [ -f "$RSYSLOG_CONF" ] && grep -qs 'auth,authpriv' "$RSYSLOG_CONF"; then
        echo "[ok]   log shipping configured"
        audit_print_kv "audit.logship" "yes"
    else
        echo "[info] auth log shipping not configured"
        audit_print_kv "audit.logship" "<none>"
    fi

    echo ""
    echo "Authorized keys inventory (fingerprint = ledger material, table B):"
    local u h ak
    while read -r u h; do
        ak="$h/.ssh/authorized_keys"
        [ -f "$ak" ] || continue
        echo "-- $ak"
        ssh-keygen -lf "$ak" 2>/dev/null || log_warn "ssh-keygen -lf failed for $ak"
    done < <(local_home_entries)
    echo "[STATUS] ok"
}

# ---------- sweep（只读回扫） ----------

do_sweep() {
    local flag=0

    echo "== UID 0 accounts (expect only root)"
    local uid0
    uid0=$(awk -F: '($3==0){printf "%s ",$1}' "$PASSWD_FILE" 2>/dev/null)
    echo "  uid0: ${uid0:-<none>}"
    case " $uid0 " in
        *" root "*) ;;
        *) echo "  [warn] no root account?!"; flag=1 ;;
    esac
    # shellcheck disable=SC2086
    set -- $uid0
    if [ "$#" -gt 1 ]; then
        echo "  [warn] extra UID-0 accounts beyond root - inspect immediately"
        flag=1
    fi

    echo "== all authorized_keys on this host (find, non-recursive per-dir is fine for listing)"
    local found
    found=$(find "$SWEEP_ROOT" -name authorized_keys -not -path '*/proc/*' 2>/dev/null)
    if [ -n "$found" ]; then
        printf '  %s\n' "$found"
    else
        echo "  (none found under $SWEEP_ROOT)"
    fi

    echo "== accounts not logged in for 60+ days (lastlog -b 60)"
    if command -v lastlog >/dev/null 2>&1; then
        lastlog -b 60 2>/dev/null | grep -v 'Never' | grep -v '^Login' || echo "  (none)"
    else
        echo "  (lastlog unavailable)"
    fi

    echo "== per-user crontab"
    local u2 h
    while read -r u2 h; do
        if command -v crontab >/dev/null 2>&1; then
            crontab -l -u "$u2" 2>/dev/null | sed "s/^/  $u2: /" || true
        fi
    done < <(local_home_entries)

    echo "== cron spool & systemd timers"
    ls -l /etc/cron.d /etc/cron.daily /var/spool/cron 2>/dev/null | sed 's/^/  /' || true
    ls -l /etc/systemd/system/*.timer 2>/dev/null | sed 's/^/  /' || true

    echo "== sudo NOPASSWD grants"
    local nop
    nop=$(grep -R "NOPASSWD" "$SUDOERS_FILE" "$SUDOERS_D" 2>/dev/null || true)
    if [ -n "$nop" ]; then
        printf '  %s\n' "$nop"
    else
        echo "  (none)"
    fi

    echo "== recent accepted logins (last 200)"
    local logf printed=0
    # shellcheck disable=SC2086
    for logf in ${SEC_AUTH_LOGS:-"/var/log/secure /var/log/auth.log"}; do
        if [ -f "$logf" ]; then
            awk '/Accepted (publickey|password)/{l[n++]=$0} END{for(i=(n>200?n-200:0);i<n;i++) print "  " l[i]}' "$logf"
            printed=1
            break
        fi
    done
    if [ "$printed" -eq 0 ] && command -v journalctl >/dev/null 2>&1; then
        journalctl -u ssh -u sshd --since "-7 days" --no-pager 2>/dev/null \
            | awk '/Accepted (publickey|password)/{l[n++]=$0} END{for(i=(n>200?n-200:0);i<n;i++) print "  " l[i]}' \
            || true
        printed=1
    fi
    if [ "$printed" -eq 0 ]; then
        echo "  (no auth log source found: neither /var/log/secure, /var/log/auth.log nor journalctl)"
    fi

    if [ "$flag" -eq 1 ]; then
        echo "[warn] sweep flagged suspicious items above - review before closing"
    else
        echo "[ok] sweep finished, no flags"
    fi
    echo "[STATUS] ok"
}

# ---------- status（只读） ----------

# 待装安全更新数量：apt security pocket / dnf --security；与 k8s-ops.sh 同口径。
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

do_status() {
    local v n
    echo "sshd main config : $SSHD_MAIN $([ -f "$SSHD_MAIN" ] && echo found || echo missing)"
    echo "drop-in harden   : $SSHD_CONF_DIR/$DROPIN_HARDEN $([ -f "$SSHD_CONF_DIR/$DROPIN_HARDEN" ] && echo found || echo missing)"
    echo "drop-in breakglass: $SSHD_CONF_DIR/$DROPIN_BREAKGLASS $([ -f "$SSHD_CONF_DIR/$DROPIN_BREAKGLASS" ] && echo found || echo missing)"
    v=$(grep -E '^PASS_MAX_DAYS' "$LOGIN_DEFS" 2>/dev/null | awk '{print $2}') || v=""
    echo "PASS_MAX_DAYS    : ${v:-unset}"
    v=$(grep -E '^minlen' "$PWQUALITY_CONF" 2>/dev/null | awk '{print $3}') || v=""
    echo "pwquality minlen : ${v:-unset}"
    grep -qs 'pam_faillock.so' "$PAM_DIR/common-auth" 2>/dev/null || grep -qs 'pam_faillock.so' "$PAM_DIR/system-auth" 2>/dev/null \
        && echo "faillock (PAM)   : wired" || echo "faillock (PAM)   : not wired"
    grep -qs 'pam_pwhistory.so' "$PAM_DIR/common-password" 2>/dev/null || grep -qs 'pam_pwhistory.so' "$PAM_DIR/system-auth" 2>/dev/null \
        && echo "pwhistory (PAM)  : wired" || echo "pwhistory (PAM)  : not wired"
    echo "audit rules      : $AUDIT_RULES $([ -f "$AUDIT_RULES" ] && echo found || echo missing)"
    echo "log shipping     : $RSYSLOG_CONF $([ -f "$RSYSLOG_CONF" ] && echo found || echo missing)"
    id breakglass >/dev/null 2>&1 && echo "breakglass user  : present" || echo "breakglass user  : absent"
    if n=$(security_updates_count); then
        echo "security updates : $n pending"
    else
        echo "security updates : unknown (no apt-get/dnf or query failed)"
    fi
    echo "backups (this run): $BACKUP_DIR"
}

main() {
    log_init setup-security
    case "${1:-help}" in
        password)   shift; do_password "$@" ;;
        ssh)        shift; do_ssh "$@" ;;
        keys)       shift; do_keys "$@" ;;
        breakglass) shift; do_breakglass "$@" ;;
        firewall)   shift; do_firewall "$@" ;;
        port)       shift; do_port "$@" ;;
        ports)      do_ports ;;
        auditd)     shift; do_auditd "$@" ;;
        logship)    shift; do_logship "$@" ;;
        audit)      do_audit ;;
        sweep)      do_sweep ;;
        status)     do_status ;;
        version|-V|--version) echo "setup-security.sh v$VERSION" ;;
        help|-h|--help) usage ;;
        *)          usage; die "unknown action: ${1:-}" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
