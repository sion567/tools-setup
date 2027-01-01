#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# Docker 镜像批量导出工具
# 版本: v1.5.0
# 用法:
#   导出: ./export-images.sh <组名>              # 默认纯离线：只备份本地已有，缺失项记 FAILED 跳过
#         ALLOW_PULL=1 ./export-images.sh <组名> # 显式开启：本地缺失时尝试 pull 补齐（需源 registry 可达）
#         WITH_MERGED=1 ./export-images.sh <组名> # 额外生成合并包；超 2G 自动切分片（默认关闭）
#   校验: ./export-images.sh check [组名]
#   ./export-images.sh check          <- 校验当前目录下所有组
# 修复说明(v1.5.0):
#   - 脚本改名为 export-images.sh（与 gen-images/check-images/push-images/sync-images 同族）
#   - 主流程包进 main()/run_export() 并加执行守卫：可被测试框架 source 而不误执行
# 修复说明(v1.4.3):
#   - "导出完成"汇总输出 zstd 压缩情况（是否安装/是否压缩成功/前后大小与节省比例），
#     一眼确认压缩有没有生效、值不值得装
# 修复说明(v1.4.4):
#   - 合并包/压缩/分片默认不再生成：full-export 已含全部镜像与校验，此前合并包
#     +zstd+分片是对同一批数据的重复打包（实测 zstd 对镜像 tar 仅省约 1%）
#   - 确需超大单包分片传输时显式 WITH_MERGED=1 开启
#   - 分片旁自动生成 <组名>-part-restore.txt（来源文件/还原命令/类型判别），
#     解决 .tar 与 .tar.zst 切出的 part 文件名相同、事后分不清怎么还原的问题
# 修复说明(v1.4.5):
#   - docker save 后增加体积自检：containerd image store 下 docker save 有缺 layer
#     的已知 bug（moby#49473，镜像间共享 layer 时 blob 未登记，只导出 manifest/
#     config 元数据，输出仅几百 KB）。这种坏 tar 此前能通过 sha256 校验混进交付包，
#     到汇总机 docker load 才炸
#   - 输出体积 < 镜像本体 10% 即判失败：删坏 tar、CSV 记 FAILED，不再进交付包
# 修复说明(v1.4.2):
#   - pull 默认关闭：定位为纯离线备份，本地缺失项直接 FAILED 跳过，
#     不再因 docker pull 等网络超时卡住整个流程；需要补拉时 ALLOW_PULL=1 显式开启
# 修复说明(v1.4.1):
#   - check <组名> 模式：checksum 在 exported/ 同级时也能找到（搜父目录兜底）
#   - CHECKSUM 改为只覆盖 full-export 包内实际文件（逐镜像 tar/CSV/images.txt），
#     导入方解压后 cd 到解压根执行 sha256sum -c 即可校验，不再引用已删除的分片
#   - 记录本次成功导出的文件列表 SUCCESS_LIST，合并/full-export 只打这些文件，
#     避免同组重跑时旧 tar 残留被混入
#   - 逐镜像 tar 文件名加序号前缀，避免 safe_name 碰撞覆盖
#   - check 模式只算一次 sha256sum -c，用 case 解析，兼容含空格文件名
#   - LOG 改为覆盖写，与 CSV/CHECKSUM 一致
#   - 合并包/分片保留用于大文件传输，分片 checksum 单独文件
#   - 离线备份适配：本地已有直接 save，仅缺失才 pull
# ============================================================

VERSION="v1.5.0"
RUN_DIR="$(pwd)"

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
LOG_TARGET="$RUN_DIR/check.log"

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

log()   { printf '%b[OK] %s%b\n' "$GREEN" "$1" "$NC" | tee -a "$LOG_TARGET"; }
warn()  { printf '%b[WARN] %s%b\n' "$YELLOW" "$1" "$NC" | tee -a "$LOG_TARGET"; }
err()   { printf '%b[ERR] %s%b\n' "$RED" "$1" "$NC" | tee -a "$LOG_TARGET"; }
die() {
    err "$*"
    log_on_die "$@"
    exit 1
}

info()  { printf '%b[..] %s%b\n' "$CYAN" "$1" "$NC" | tee -a "$LOG_TARGET"; }

file_bytes() {
  if stat --version >/dev/null 2>&1; then
    stat -c%s "$1"
  else
    stat -f%z "$1"
  fi
}

# ============================================================
# check 模式：校验已有导出文件
# ============================================================
do_check() {
  local target_group="$1"
  LOG_TARGET="$RUN_DIR/check.log"
  : > "$LOG_TARGET"

  echo "" | tee -a "$LOG_TARGET"
  info "========================================"
  info "  校验模式 $VERSION"
  info "  时间: $(date)"
  info "========================================"
  echo "" | tee -a "$LOG_TARGET"

  if ! command -v sha256sum &>/dev/null; then
    die "sha256sum 未找到，请安装 coreutils"
  fi

  local check_dirs=()
  local all_ok=true
  local total_files=0
  local passed_files=0
  local failed_files=0

  if [ -n "$target_group" ]; then
    if [ -d "$target_group" ]; then
      check_dirs=("$target_group")
    elif [ -d "${target_group}-exported" ]; then
      check_dirs=("${target_group}-exported")
    else
      while IFS= read -r d; do
        check_dirs+=("$d")
      done < <(find . -maxdepth 2 -type d -name "*${target_group}*" 2>/dev/null)
    fi

    if [ ${#check_dirs[@]} -eq 0 ]; then
      err "找不到组 '$target_group' 的目录"
      die "请确认目录名或切换到正确路径"
    fi
  else
    while IFS= read -r cs; do
      check_dirs+=("$(dirname "$cs")")
    done < <(find . -maxdepth 3 -name "*checksum*.txt" 2>/dev/null)

    if [ ${#check_dirs[@]} -eq 0 ]; then
      err "当前目录下未找到任何 checksum 文件"
      die "请先执行导出，或指定组名: $0 check <组名>"
    fi
  fi

  info "找到 ${#check_dirs[@]} 个目录需要校验"
  echo "" | tee -a "$LOG_TARGET"

  local CHECK_SUMMARY
  CHECK_SUMMARY="$RUN_DIR/check-summary-$(date +%Y%m%d-%H%M%S).csv"
  echo "目录,文件名,状态,期望hash,实际hash" > "$CHECK_SUMMARY"

  for dir in "${check_dirs[@]}"; do
    dir=$(realpath "$dir" 2>/dev/null || echo "$dir")
    info "----------------------------------------"
    info "目录: $dir"
    info "----------------------------------------"

    local cs_file=""
    for pattern in "checksum.txt" "*checksum*.txt"; do
      cs_file=$(find "$dir" -maxdepth 1 -name "$pattern" | head -1)
      [ -n "$cs_file" ] && break
    done

    # checksum 可能写在本目录的父级（export 把 checksum 放在 CWD 而非 exported/ 内部）
    if [ -z "$cs_file" ]; then
      local parent_dir
      parent_dir=$(dirname "$dir")
      for pattern in "checksum.txt" "*checksum*.txt"; do
        cs_file=$(find "$parent_dir" -maxdepth 1 -name "$pattern" 2>/dev/null | head -1)
        [ -n "$cs_file" ] && break
      done
    fi

    if [ -z "$cs_file" ]; then
      warn "  未找到 checksum 文件，尝试扫描 tar 文件..."
      while IFS= read -r tarf; do
        if [ -f "$tarf" ]; then
          info "  计算 $(basename "$tarf") 的 sha256..."
          local actual
          actual=$(sha256sum "$tarf" | awk '{print $1}')
          log "  $(basename "$tarf"): $actual"
          echo "$(basename "$dir"),$(basename "$tarf"),NO_CHECKSUM_FILE,$actual,$actual" >> "$CHECK_SUMMARY"
        fi
      done < <(find "$dir" -maxdepth 1 -name "*.tar" 2>/dev/null)
      continue
    fi

    info "  校验文件: $(basename "$cs_file")"

    local cs_dir
    cs_dir=$(dirname "$cs_file")
    local cs_base
    cs_base=$(basename "$cs_file")
    cd "$cs_dir" || return 1

    # 只算一次 sha256sum -c，here-string 解析，变量在当前 shell 累加
    local check_output
    check_output=$(sha256sum -c "$cs_base" 2>&1)
    echo "$check_output" >> "$LOG_TARGET"

    while IFS= read -r line; do
      local fname=""
      case "$line" in
        *": OK")
          fname="${line%%: *}"
          passed_files=$((passed_files + 1))
          echo "$(basename "$dir"),$fname,OK,,," >> "$CHECK_SUMMARY"
          total_files=$((total_files + 1))
          ;;
        *": FAILED"*)
          fname="${line%%: *}"
          failed_files=$((failed_files + 1))
          all_ok=false
          echo "$(basename "$dir"),$fname,FAILED,,," >> "$CHECK_SUMMARY"
          total_files=$((total_files + 1))
          ;;
        *)
          continue
          ;;
      esac
    done <<< "$check_output"

    cd "$RUN_DIR" > /dev/null || return 1
    echo "" | tee -a "$LOG_TARGET"
  done

  echo "" | tee -a "$LOG_TARGET"
  info "========================================"
  info "  校验汇总"
  info "========================================"
  info "  扫描目录数: ${#check_dirs[@]}"
  info "  总文件数:   $total_files"
  info "  通过:       $passed_files"
  info "  失败:       $failed_files"
  info "  汇总 CSV:   $CHECK_SUMMARY"
  info "========================================"

  if $all_ok; then
    log "所有文件校验通过"
  else
    err "有文件校验失败，请检查 $CHECK_SUMMARY"
  fi

  echo "" | tee -a "$LOG_TARGET"
  log "详细日志: $RUN_DIR/check.log"
  exit 0
}

# ============================================================
# 主逻辑：判断模式
# ============================================================
main() {
  log_init export-images
  log_diag_register docker
  case "${1:-}" in
    check)
      shift
      do_check "${1:-}"
      ;;
    --version|-v)
      echo "export-images.sh $VERSION"
      ;;
    --help|-h)
      echo ""
      echo "Docker 镜像批量导出工具 $VERSION"
      echo ""
      echo "用法:"
      echo "  导出: $0 <组名>              # 默认纯离线，只备份本地已有镜像"
      echo "        ALLOW_PULL=1 $0 <组名>  # 本地缺失时尝试 pull 补齐（需源 registry 可达）"
      echo "        WITH_MERGED=1 $0 <组名> # 额外生成合并包，超 2G 自动切分片（默认关闭）"
      echo "  校验: $0 check [组名]        # 校验已有导出文件"
      echo "  版本: $0 --version"
      echo ""
      echo "示例:"
      echo "  $0 订单组                   # 导出订单组的镜像"
      echo "  $0 check                    # 校验当前目录所有组"
      echo "  $0 check 订单组             # 校验指定组"
      echo ""
      ;;
    *)
      run_export "${1:-unknown-group}"
      ;;
  esac
}

# ============================================================
# 导出模式
# ============================================================
run_export() {
GROUP_NAME="${1:-unknown-group}"
if [ "$GROUP_NAME" = "unknown-group" ]; then
  echo ""
  echo "用法: $0 <组名>"
  echo "示例: $0 订单组"
  echo "      $0 check 订单组    <- 校验模式"
  echo ""
  exit 1
fi

IMAGE_FILE="images.txt"
EXPORT_DATE=$(date +%Y%m%d)
OUTPUT_DIR_NAME="${GROUP_NAME}-exported"
OUTPUT_DIR="./${OUTPUT_DIR_NAME}"
CSV_FILE="${GROUP_NAME}-images-${EXPORT_DATE}.csv"
CHECKSUM_FILE="${GROUP_NAME}-checksum-${EXPORT_DATE}.txt"
LOG_FILE="${GROUP_NAME}-export-${EXPORT_DATE}.log"
TAR_OUTPUT="${GROUP_NAME}-images-${EXPORT_DATE}.tar"
ZST_OUTPUT="${TAR_OUTPUT}.zst"
SPLIT_PREFIX="${GROUP_NAME}-part-"
SPLIT_CHECKSUM="${SPLIT_PREFIX}checksum.txt"
FULL_PACKAGE="${GROUP_NAME}-full-export-${EXPORT_DATE}.tar"
MAX_SIZE=2147483648  # 2GB
# 默认纯离线：本地缺失的镜像不尝试 docker pull（当前环境拉不通，避免每个缺失项各卡一次超时）
# 个别机器能访问内网/可用源时，用 ALLOW_PULL=1 ./export-images.sh <组名> 显式开启补拉
ALLOW_PULL="${ALLOW_PULL:-0}"
# 合并包/分片默认不生成：full-export 已包含全部镜像和校验，足够交付；
# 同数据再打一遍合并包纯属重复占用磁盘。仅当传输渠道限制单文件大小、
# 需要把超大合并包切块时才开：WITH_MERGED=1 ./export-images.sh <组名>
WITH_MERGED="${WITH_MERGED:-0}"

LOG_TARGET="$LOG_FILE"
: > "$LOG_TARGET"

echo "" | tee -a "$LOG_TARGET"
info "========================================"
info "  Docker 镜像批量导出工具 $VERSION"
info "  模式: 导出"
info "  组名: $GROUP_NAME"
info "  日期: $(date +%Y-%m-%d)"
info "========================================"
echo "" | tee -a "$LOG_TARGET"

if [ ! -f "$IMAGE_FILE" ]; then
  err "当前目录下找不到 $IMAGE_FILE"
  die "请先创建 $IMAGE_FILE，每行一个 镜像名:标签"
fi

if ! command -v docker &>/dev/null; then
  die "docker 未安装或不在 PATH 中"
fi

HAS_ZSTD=0
if command -v zstd &>/dev/null; then
  HAS_ZSTD=1
else
  warn "未安装 zstd，将跳过压缩（文件会较大）"
fi

mkdir -p "$OUTPUT_DIR"

echo "序号,组名,镜像名,标签,digest,架构,导出文件,文件大小,状态,备注" > "$CSV_FILE"

log "镜像清单: $IMAGE_FILE"
log "输出目录: $OUTPUT_DIR/"
log "日志文件: $LOG_FILE"
echo "" | tee -a "$LOG_TARGET"

SUCCESS_LIST="$RUN_DIR/.export-success-$$.tmp"
: > "$SUCCESS_LIST"
# 清理改走日志模块的退出钩子：再挂 EXIT trap 会盖掉 log_init 的收尾（结论行、现场）
_export_cleanup() { rm -f "$SUCCESS_LIST"; }
log_at_exit _export_cleanup

INDEX=0
SUCCESS=0
FAILED=0

while IFS= read -r line || [ -n "$line" ]; do
  [[ -z "$line" || "$line" =~ ^# ]] && continue

  img="${line%$'\r'}"   # 兼容 Windows 编辑过的 CRLF 清单，去掉行尾 \r
  INDEX=$((INDEX + 1))

  info "[$INDEX] 处理: $img"

  # 离线备份适配：本地已有直接 save；缺失默认不 pull（环境拉不通，避免卡超时），
  # 个别机器内网源可用时 ALLOW_PULL=1 显式开启补拉
  if docker image inspect "$img" >/dev/null 2>&1; then
    info "  本地已存在，直接备份"
  elif [ "$ALLOW_PULL" = "1" ] && retry_run "docker pull $img" docker pull "$img" >> "$LOG_TARGET" 2>&1; then
    info "  本地缺失，已 pull 补齐"
  else
    if [ "$ALLOW_PULL" = "1" ]; then
      err "  本地缺失，pull 也失败，跳过"
      note="本地无镜像且拉取失败"
    else
      err "  本地缺失，离线模式不 pull，跳过（如需补拉: ALLOW_PULL=1 $0 $GROUP_NAME）"
      note="本地无镜像（离线模式未pull）"
    fi
    echo "$INDEX,$GROUP_NAME,$img,$img,,,,,FAILED,$note" >> "$CSV_FILE"
    FAILED=$((FAILED + 1))
    continue
  fi

  digest=$(docker inspect "$img" --format='{{index .RepoDigests 0}}' 2>/dev/null || echo "N/A")
  arch=$(docker inspect "$img" --format='{{.Architecture}}' 2>/dev/null || echo "unknown")

  safe_name=$(echo "$img" | tr '/:@' '__-')
  # 序号前缀防 safe_name 碰撞覆盖
  output_file="${OUTPUT_DIR}/${INDEX}-${safe_name}.tar"

  # 不能 >> "$LOG_TARGET"：那会把 log_cmd 的起止行和心跳一起重定向进文件，
  # 终端长时间无输出，GUI 的 180s 看门狗会把大镜像导出误判为挂起杀掉
  if log_cmd "docker save $img" docker save "$img" -o "$output_file"; then
    # 防 containerd image store 缺 layer bug（moby#49473）：正常 save 输出与镜像
    # 本体同量级；只导出元数据时不足本体 10%，这种 tar 不可用，按失败处理
    img_bytes=$(docker inspect "$img" --format '{{.Size}}' 2>/dev/null || echo 0)
    out_bytes=$(file_bytes "$output_file")
    if [ "${img_bytes:-0}" -gt 0 ] && [ "$out_bytes" -lt $((img_bytes / 10)) ]; then
      err "  导出异常: 输出仅 $((out_bytes / 1024))KB，镜像本体约 $((img_bytes / 1024 / 1024))MB"
      err "  疑似 docker save 缺 layer（containerd image store bug moby#49473），坏 tar 已删除"
      err "  处理参考: 升级该机 Docker Engine 至修复版本后重跑导出"
      rm -f "$output_file"
      echo "$INDEX,$GROUP_NAME,$img,$img,$digest,$arch,,,FAILED,save输出异常偏小疑似缺layer" >> "$CSV_FILE"
      FAILED=$((FAILED + 1))
      continue
    fi
    file_size=$(du -h "$output_file" | cut -f1)
    log "  导出成功: $(basename "$output_file") ($file_size)"
    echo "$(basename "$output_file")" >> "$SUCCESS_LIST"
    echo "$INDEX,$GROUP_NAME,$img,$img,$digest,$arch,$(basename "$output_file"),$file_size,OK," >> "$CSV_FILE"
    SUCCESS=$((SUCCESS + 1))
  else
    err "  导出失败"
    rm -f "$output_file"
    echo "$INDEX,$GROUP_NAME,$img,$img,$digest,$arch,,,FAILED,导出失败" >> "$CSV_FILE"
    FAILED=$((FAILED + 1))
  fi

done < "$IMAGE_FILE"

# ---- 合并打包 / 压缩 / 拆分（默认关闭：full-export 已含全部镜像，无需重复打包） ----
TAR_OUTPUT_OK=0
if [ "$WITH_MERGED" -eq 0 ]; then
  info "合并包/分片未生成（默认关闭，WITH_MERGED=1 可开启）"
elif [ ! -s "$SUCCESS_LIST" ]; then
  warn "没有成功导出的镜像，跳过合并打包"
else
  log "合并打包为 $TAR_OUTPUT ..."
  cd "$OUTPUT_DIR" || exit 1
  if tar -cf "../$TAR_OUTPUT" -T "$SUCCESS_LIST" >> "../$LOG_TARGET" 2>&1; then
    cd "$RUN_DIR" || exit 1
    TAR_SIZE=$(du -h "$TAR_OUTPUT" | cut -f1)
    TAR_BYTES=$(file_bytes "$TAR_OUTPUT")
    log "合并完成: $TAR_OUTPUT ($TAR_SIZE)"
    TAR_OUTPUT_OK=1
  else
    cd "$RUN_DIR" || exit 1
    err "合并打包失败，跳过压缩/拆分"
    rm -f "$TAR_OUTPUT"
  fi
fi

# ---- 压缩 / 拆分（仅合并包生成成功时） ----
MERGED_FILE=""
IS_SPLIT=0
SPLIT_FILES=""
SPLIT_IS_ZSTD=0
if [ "$TAR_OUTPUT_OK" -eq 1 ]; then
  MERGED_FILE="$TAR_OUTPUT"
  if [ "$HAS_ZSTD" -eq 1 ]; then
    log "压缩中..."
    if zstd "$TAR_OUTPUT" -o "$ZST_OUTPUT" >> "$LOG_TARGET" 2>&1; then
      ZST_SIZE=$(du -h "$ZST_OUTPUT" | cut -f1)
      COMP_BYTES=$(file_bytes "$ZST_OUTPUT")
      if [ "${TAR_BYTES:-0}" -gt 0 ] && [ "$COMP_BYTES" -le "$TAR_BYTES" ]; then
        SAVED_PCT=$((( TAR_BYTES - COMP_BYTES ) * 100 / TAR_BYTES))
      else
        SAVED_PCT=0
      fi
      log "压缩完成: $ZST_OUTPUT ($ZST_SIZE，较原 tar 省 ${SAVED_PCT}%)"
      rm "$TAR_OUTPUT"
      MERGED_FILE="$ZST_OUTPUT"
      SPLIT_IS_ZSTD=1
    else
      warn "压缩失败，保留未压缩 tar"
      MERGED_FILE="$TAR_OUTPUT"
    fi
  else
    warn "未压缩"
    MERGED_FILE="$TAR_OUTPUT"
  fi

  FILE_SIZE=$(file_bytes "$MERGED_FILE")
  if [ "$FILE_SIZE" -gt "$MAX_SIZE" ]; then
    log "文件超过 2G，自动拆分..."
    IS_SPLIT=1
    SOURCE_NAME="$MERGED_FILE"
    # 清掉同组旧分片，避免重跑累积
    find . -maxdepth 1 -type f -name "${SPLIT_PREFIX}*" -delete 2>/dev/null
    split -b 2G "$MERGED_FILE" "$SPLIT_PREFIX"
    SPLIT_FILES=$(ls ${SPLIT_PREFIX}* 2>/dev/null | tr '\n' ' ')
    rm "$MERGED_FILE"
    MERGED_FILE=""
    log "拆分完成: $SPLIT_FILES"
    : > "$SPLIT_CHECKSUM"
    for f in $SPLIT_FILES; do
      [ -f "$f" ] && sha256sum "$f" >> "$SPLIT_CHECKSUM"
    done
    log "分片校验文件: $SPLIT_CHECKSUM"
    # 自描述还原说明：part 文件名不带后缀信息，拿到分片的人靠它确认来源与还原命令
    SPLIT_README="${SPLIT_PREFIX}restore.txt"
    {
      echo "# ===== 分片还原说明（export-images.sh $VERSION 自动生成）====="
      echo "# 来源文件: $SOURCE_NAME"
      echo "# 第 1 步 校验分片: sha256sum -c $SPLIT_CHECKSUM"
      if [ "$SPLIT_IS_ZSTD" -eq 1 ]; then
        echo "# 第 2 步 还原: cat ${GROUP_NAME}-part-* | zstd -d | tar -xf -"
        echo "# 说明: 分片是 zstd 压缩流的切片（$SOURCE_NAME），cat 后必须经 zstd -d 再解 tar"
      else
        echo "# 第 2 步 还原: cat ${GROUP_NAME}-part-* | tar -xf -"
        echo "# 说明: 分片是未压缩 tar 的切片（$SOURCE_NAME），cat 后就是 tar 本体"
      fi
      echo "# 事后判别类型: head -c 4 ${SPLIT_PREFIX}aa | od -An -t x1"
      echo "#   输出 28 b5 2f fd = zstd 压缩流；否则是未压缩 tar"
    } > "$SPLIT_README"
    log "还原说明: $SPLIT_README"
  else
    SPLIT_FILES="$MERGED_FILE"
  fi
fi

# ---- 生成包内校验文件（只覆盖 full-export 包内实际文件） ----
log "生成包内校验文件 $CHECKSUM_FILE ..."
: > "$CHECKSUM_FILE"
while IFS= read -r b; do
  [ -f "$OUTPUT_DIR/$b" ] && sha256sum "$OUTPUT_DIR/$b" | sed 's|  \./|  |' >> "$CHECKSUM_FILE"
done < "$SUCCESS_LIST"
[ -f "$CSV_FILE" ]   && sha256sum "$CSV_FILE"   >> "$CHECKSUM_FILE"
[ -f "$IMAGE_FILE" ] && sha256sum "$IMAGE_FILE" >> "$CHECKSUM_FILE"
log "校验文件: $CHECKSUM_FILE（$(grep -c . "$CHECKSUM_FILE" 2>/dev/null || echo 0) 条）"

# ---- full-export（逐镜像 tar + 元数据 + 包内 checksum，不再重复打合并包/分片） ----
FULL_PACKAGE_OK=0
if [ -s "$SUCCESS_LIST" ]; then
  info "打包完整导出目录..."
  members=()
  while IFS= read -r b; do
    members+=("$OUTPUT_DIR_NAME/$b")
  done < "$SUCCESS_LIST"
  members+=("$CSV_FILE" "$CHECKSUM_FILE" "$LOG_FILE" "$IMAGE_FILE")
  if tar -cf "$FULL_PACKAGE" -C "$RUN_DIR" "${members[@]}" >> "$LOG_TARGET" 2>&1; then
    FULL_SIZE=$(du -h "$FULL_PACKAGE" | cut -f1)
    log "完整包: $FULL_PACKAGE ($FULL_SIZE)"
    FULL_PACKAGE_OK=1
  else
    err "full-export 打包失败"
    rm -f "$FULL_PACKAGE"
    FULL_PACKAGE=""
  fi
else
  warn "没有成功导出的镜像，跳过 full-export 打包"
  FULL_PACKAGE=""
fi

echo "" | tee -a "$LOG_TARGET"
info "========================================"
info "  导出完成！"
info "========================================"
info "  组名:     $GROUP_NAME"
info "  版本:     $VERSION"
info "  总计:     $INDEX"
info "  成功:     $SUCCESS"
info "  失败:     $FAILED"
info "  CSV:      $CSV_FILE"
info "  校验:     $CHECKSUM_FILE（包内文件校验）"
if [ "$WITH_MERGED" -eq 0 ]; then
  info "  压缩:     合并包/分片未生成（默认，WITH_MERGED=1 开启）"
elif [ "$HAS_ZSTD" -eq 1 ] && [ -n "${ZST_SIZE:-}" ]; then
  info "  压缩:     zstd ${TAR_SIZE:-?} -> $ZST_SIZE（省 ${SAVED_PCT:-0}%）"
elif [ "$HAS_ZSTD" -eq 1 ]; then
  info "  压缩:     zstd 已安装但压缩未成功（保留原始 tar）"
else
  info "  压缩:     未安装 zstd，未压缩（不影响导入）"
fi
if [ "$FULL_PACKAGE_OK" -eq 1 ]; then
  info "  完整包:   $FULL_PACKAGE"
fi
if [ "$IS_SPLIT" -eq 1 ]; then
  info "  传输分片: $SPLIT_FILES"
  info "  分片校验: $SPLIT_CHECKSUM"
  info "  还原说明: $SPLIT_README"
  if [ "$SPLIT_IS_ZSTD" -eq 1 ]; then
    info "  还原: cat ${GROUP_NAME}-part-* | zstd -d | tar -xf -"
  else
    info "  还原: cat ${GROUP_NAME}-part-* | tar -xf -"
  fi
fi
info "========================================"

if [ "$FAILED" -gt 0 ]; then
  warn "有 $FAILED 个镜像处理失败，请查看日志"
fi

if [ "$FULL_PACKAGE_OK" -eq 1 ]; then
  log "提交内容（二选一）："
  echo "  A. 小包直接提交: $FULL_PACKAGE"
  echo "     导入方解压后 cd 到解压根执行: sha256sum -c $CHECKSUM_FILE"
  if [ "$IS_SPLIT" -eq 1 ]; then
    echo "  B. 大包分片提交: $SPLIT_FILES + $SPLIT_CHECKSUM + $SPLIT_README"
    echo "     导入方先校验分片: sha256sum -c $SPLIT_CHECKSUM"
  fi
fi
echo ""
log "校验已有文件可用: $0 check $GROUP_NAME"
}

# 只在直接执行时跑主流程（被测试框架 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
