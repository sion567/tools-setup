#!/usr/bin/env bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# Docker / containerd 客户端接入私服配置工具 —— 在各组机器上运行
# 版本: v1.5.1
# 修订(v1.5.1): --target containerd 且带 --mirror 时一并写 certs.d/registry.k8s.io/hosts.toml
#               （阿里云兜底映射，归属「设置公共加速器」，已有文件不覆盖）
# 修复说明(v1.5.0, 0.1 设计):
#   - 新增 --target docker|containerd|both（默认 both），彻底拆开两个配置面：
#     * docker     只改 /etc/docker/daemon.json（registry-mirrors / insecure-registries）
#     * containerd 只改 /etc/containerd/certs.d/*/hosts.toml（不碰 daemon.json）
#   - 私服 HTTPS 判断：--https 表示可信 HTTPS 私服，不加入 insecure-registries；
#     默认是 HTTP 私服（加入 insecure-registries）；--self-signed 表示自签 HTTPS
#     （Docker 靠 insecure-registries 放行，containerd 写 skip_verify = true）
#   - HTTP mirror（http://...）自动把对应 host:port 补进 insecure-registries，
#     否则 Docker 用 http mirror 会报 server gave HTTP response to HTTPS client
#   - --restart 只重启本次 --target 涉及的服务；remove 同样按 --target 精确清理
# 修复说明(v1.4.0):
#   - 语义统一，重复/先后执行不再互相矛盾：
#     ① 私服地址（insecure-registries + certs.d/<地址>/hosts.toml）按地址累加合并，
#        已配的其他私服保留；
#     ② --mirror 指定的 docker.io mirror 列表整份替换上一次的配置——daemon.json 的
#        registry-mirrors 与 certs.d/docker.io/hosts.toml 都以最后一次 --mirror 为准
#        （旧配置/旧文件会备份）；不带 --mirror 的执行完全不动 mirror 配置；
#     ③ remove --mirror 只移除指定的 mirror（并重写 docker.io hosts.toml），不再整删
#        整个 docker.io 目录/配置，其他 mirror 保留
#   - 私服地址与 --mirror 值都支持空格/逗号分隔多个（GUI 参数卡片整串传入也生效）
# 修复说明(v1.3.0):
#   - 支持"只配公共加速器"模式：--mirror 不带值时使用脚本常量
#     ACCELERATOR_DEFAULT（GUI 在上传前把「设置 → 镜像加速器」注入这里，
#     逗号/空格分隔可配多个，按序回退）——适合只跑 docker、不需要私服的机器
#   - docker.io 的 hosts.toml 改为一次性合并写入全部 mirror（此前逐个写会
#     互相覆盖，只留最后一个）；--mirror 多次指定同样合并
#   - 只给 --mirror 不给私服地址也合法了（accelerator-only 机器）
# 修复说明(v1.1.0):
#   - 新增 probe 子命令：探测本机可用的私服地址（NAT 虚拟机场景默认网关
#     即宿主机，逐个候选试 /v2/），通过后看 _catalog 有货没货、5001 缓存
#     是否在跑，并直接打印下一步的 setup-registry-client.sh 命令
#   - probe 的 curl 全部加 --noproxy '*'：机器配了 http_proxy 时内网地址
#     走代理必 502（no_proxy 的 CIDR 大多数 curl 不认）
# 用途: 自动把私服地址写进 /etc/docker/daemon.json（insecure-registries，
#       可选 registry-mirrors）与 containerd certs.d，改前备份、改完提示重启 docker。
#       两件事分清楚，别混：
#       * 私服地址 → 只让镜像名带该前缀（如 192.168.40.91:5000/redis:7）的镜像走 HTTP
#         直连；写 insecure-registries + certs.d/<地址>/hosts.toml，多个地址累加
#       * --mirror → 只让 docker.io 镜像透明走加速器/内网缓存；写 registry-mirrors +
#         certs.d/docker.io/hosts.toml，列表整份替换（最后一次 --mirror 为准）
#
#   sudo bash setup-registry-client.sh <私服地址...> [--mirror <地址...>] [--target docker|containerd|both] [--https|--self-signed] [--restart]
#   sudo bash setup-registry-client.sh probe [端口] [直连地址]
#   sudo bash setup-registry-client.sh show [--target ...]
#   sudo bash setup-registry-client.sh remove <地址...> [--mirror <地址...>] [--target ...] [--restart]
#
#   地址: host:port，如 registry.internal:5000、192.168.40.9:5000；可多个（空格/逗号分隔）
#         （非 443 端口必须写明端口；Harbor 走 80 就写 host:80）
#   示例: 单 5000 代理缓存同时当 --mirror（docker.io 透明走它）:
#         sudo bash setup-registry-client.sh --target docker \
#              --mirror 192.168.40.91:5000 --restart
#         标准布局（5000 存储私服 + 5001 docker.io 缓存）:
#         sudo bash setup-registry-client.sh 192.168.40.91:5000 \
#              --mirror 192.168.40.91:5001 --restart
#   probe: 不需要 root；候选 = 默认网关（NAT 场景即宿主机）+ 直连地址
#          （桥接场景填 91 的内网 IP），逐个测 http://地址:端口/v2/
#   选项:
#     --target [docker|containerd|both]  只改 Docker / 只改 containerd / 两边都改（默认 both）
#     --https           私服是可信 HTTPS（证书由系统 CA 签发）：Docker 不加入
#                       insecure-registries；containerd 端点写 https://<地址>
#     --self-signed     私服是自签 HTTPS：Docker 靠 insecure-registries 放行；
#                       containerd 写 skip_verify = true
#     --mirror [地址]   把地址写入 docker 的 registry-mirrors 和 containerd 的
#                       docker.io mirror（缓存实例/公共加速器用，只对 docker.io
#                       生效，gcr.io 等不缓存）。可逗号/空格分隔多个，按序回退；
#                       整份替换上一次的 mirror 列表；不带值时用 ACCELERATOR_DEFAULT
#                       常量；http:// 的 mirror 会自动补 host:port 到 insecure-registries
#     --restart         写完配置自动重启 --target 涉及的服务（默认不重启，只提示）
#
# 先后执行: 私服地址累加（互不覆盖）；mirror 列表以最后一次 --mirror 为准（整份替换，
#           旧配置备份在 /var/backups/docker-registry-client/<时间>/ 与 .bak）；不带
#           --mirror 的执行不会改动已有的 mirror 配置；--target docker 不碰 containerd，
#           --target containerd 不碰 daemon.json
#
# 配套: 服务端部署见 setup-registry.sh；推镜像用 push-images.sh / import-images.sh
# 修复说明(v1.2.0):
#   - 检测到 containerd 时自动写 /etc/containerd/certs.d/ 的 hosts.toml：
#     ① 私服地址 → certs.d/<地址>/（containerd 拉"http://私服"不再走 https）
#     ② --mirror 地址 → certs.d/docker.io/（kubelet 拉 docker.io 透明走私服）
#     此前只写 docker 的 daemon.json——K8s 节点 kubelet 走 containerd，
#     daemon.json 对它完全无效，flannel 拉取走不到私服（实测踩坑）
#   - --restart 同时重启 containerd；remove 同时清理本脚本生成的 hosts.toml
# ============================================================
set -uo pipefail
VERSION="v1.5.1"

# 配置面：docker / containerd / both；HTTPS 私服类型：http / https / self-signed
TARGET="both"
PRIVATE_TLS="http"

# 公共加速器默认值：GUI 在上传前把「设置 → 镜像加速器」注入此常量；
# 命令行也可以用环境变量覆盖。逗号/空格分隔多个，按序回退
ACCELERATOR_DEFAULT="${ACCELERATOR_DEFAULT:-}"

DAEMON_JSON="/etc/docker/daemon.json"
# containerd 侧（测试可经环境变量改到临时目录）
CERTS_DIR="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
CTRD_CONFIG="${CONTAINERD_CONFIG:-/etc/containerd/config.toml}"
HOSTS_MARKER="# generated by setup-registry-client.sh"
# 旧版装机脚本（containerd-config 迁移旧式 registry.mirrors）生成时用的标记
HOSTS_MARKER_LEGACY="# generated by setup script"
TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="/var/backups/docker-registry-client/$TS"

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

die() { err "$1"; exit 1; }

need_root() {
  [ "$(id -u)" -eq 0 ] || die "需要 root 权限（改 Docker/containerd 配置）: sudo bash setup-registry-client.sh <私服地址...>"
}

have_docker() { command -v docker >/dev/null 2>&1; }

# 本机是否装了 containerd（K8s 节点必有；docker-only 机器没有）
have_containerd() { [ -d "$(dirname "$CERTS_DIR")" ] || [ -f "$CTRD_CONFIG" ]; }

# hosts.toml 是否为本工具链生成的（兼容旧版迁移标记），用于决定备份重写还是跳过人工文件
is_generated_hosts() {
  grep -qF "$HOSTS_MARKER" "$1" 2>/dev/null || grep -qF "$HOSTS_MARKER_LEGACY" "$1" 2>/dev/null
}

# containerd 的 hosts.toml 是 config_path 机制下生效的；模板没启用、或 config_path
# 被清成空串（旧版 containerd 配置为写 registry.mirrors 清空过）时，写了 hosts.toml 也不生效
check_cri_config_path() {
  [ -f "$CTRD_CONFIG" ] || return 0
  local line val
  line="$(grep -m1 -E '^[[:space:]]*config_path[[:space:]]*=' "$CTRD_CONFIG" || true)"
  if [ -z "$line" ]; then
    warn "$CTRD_CONFIG 没有启用 config_path——hosts.toml 不会生效！"
    warn "在 config.toml 的 [plugins.\"io.containerd.cri.v1.images\".registry]（1.x 为 grpc.v1.cri.registry）下加:"
    warn "  config_path = \"$(dirname "$CERTS_DIR")\""
    warn "或直接运行「配置 containerd」（containerd-config）补全该开关（2.x 默认模板自带 config_path）"
    return 0
  fi
  val="${line#*=}"
  val="${val%%#*}"
  val="${val//[[:space:]]/}"
  val="${val#\"}"; val="${val%\"}"
  val="${val#\'}"; val="${val%\'}"
  if [ -z "$val" ]; then
    warn "$CTRD_CONFIG 的 config_path 为空——certs.d 下的 hosts.toml 不会生效！"
    warn "（containerd 2.x 里 config_path 非空与旧式 registry.mirrors 互斥；请跑「配置 containerd」"
    warn "  把 config_path 设为 \"$(dirname "$CERTS_DIR")\"，或手工清掉 registry.mirrors 段后重启 containerd）"

  fi
}

# 写 containerd 的 hosts.toml。$1=certs.d 下的目录名（私服地址），$2=私服 TLS 类型（http/https/self-signed）
write_cri_hosts() {
  local dir_name="$1" tls="$2"
  local dir="$CERTS_DIR/$dir_name"
  local scheme endpoint skip_verify=""
  case "$tls" in
    https)        scheme="https" ;;
    self-signed)  scheme="https"; skip_verify=1 ;;
    *)            scheme="http" ;;
  esac
  endpoint="$scheme://$dir_name"
  mkdir -p "$dir"
  if [ -f "$dir/hosts.toml" ] && ! is_generated_hosts "$dir/hosts.toml"; then
    warn "$dir/hosts.toml 已存在且不是本工具链生成的，跳过不覆盖"
    return
  fi
  [ -f "$dir/hosts.toml" ] && cp -a "$dir/hosts.toml" "$dir/hosts.toml.bak.$TS"
  {
    echo "$HOSTS_MARKER"
    echo "server = \"$endpoint\""
    echo ""
    echo "[host.\"$endpoint\"]"
    echo '  capabilities = ["pull", "resolve"]'
    [ -n "$skip_verify" ] && echo '  skip_verify = true'
  } > "$dir/hosts.toml"
  ok "containerd 已配置: $dir/hosts.toml ($scheme)"
  log_chg "write" "$dir/hosts.toml" "scheme: $scheme"
}

# docker.io 的 mirror 可能多个（缓存实例 + 公共加速器…）：
# 一次性合并写入（此前逐个写会互相覆盖只留最后一个）；按列出顺序回退
write_dockerio_mirrors() {
  local mirrors_csv="$1"
  [ -n "$mirrors_csv" ] || return 0
  local dir="$CERTS_DIR/docker.io"
  mkdir -p "$dir"
  if [ -f "$dir/hosts.toml" ] && ! is_generated_hosts "$dir/hosts.toml"; then
    warn "$dir/hosts.toml 已存在且不是本工具链生成的，跳过不覆盖"
    return
  fi
  [ -f "$dir/hosts.toml" ] && cp -a "$dir/hosts.toml" "$dir/hosts.toml.bak.$TS"
  local m norm seen=" "
  {
    echo "$HOSTS_MARKER"
    echo 'server = "https://registry-1.docker.io"'
    for m in $(echo "$mirrors_csv" | tr ',' ' '); do
      [ -n "$m" ] || continue
      norm="$(normalize_mirror "$m")"
      case "$seen" in *" $norm "*) continue ;; esac
      seen="$seen$norm "
      echo ""
      echo "[host.\"$norm\"]"
      echo '  capabilities = ["pull", "resolve"]'
    done
  } > "$dir/hosts.toml"
  ok "containerd 已配置: $dir/hosts.toml（mirror 按序回退）"
  log_chg "write" "$dir/hosts.toml" "mirrors"
}

# kubeadm init/join 会把 sandbox/pinned sandbox 改写成 registry.k8s.io/<pause>
# （Google 制品库国内不可达），给 registry.k8s.io 配阿里云兜底映射；
# 与 docker.io mirror 同属「设置公共加速器」职责，已有文件不覆盖
write_k8s_registry_mapping() {
  local dir="$CERTS_DIR/registry.k8s.io"
  local f="$dir/hosts.toml"
  [ -f "$f" ] && { echo "containerd 已存在: $f（保留不覆盖）"; return 0; }
  mkdir -p "$dir"
  cat > "$f" <<EOF
$HOSTS_MARKER
server = "https://registry.k8s.io"

[host."https://registry.aliyuncs.com/google_containers"]
  capabilities = ["pull", "resolve"]
EOF
  ok "containerd 已配置: $f（registry.k8s.io -> aliyun）"
  log_chg "write" "$f" "registry.k8s.io -> aliyun"
}

# insecure-registries 条目只能写 host[:port]，用户粘成带 scheme 的先剥掉
strip_scheme() {
  local s="$1"
  s="${s#http://}"; s="${s#https://}"; s="${s%/}"
  printf '%s' "$s"
}

# registry-mirrors 条目是 URL；不带 scheme 默认按 https 处理会连不上 http 缓存，补 http://
normalize_mirror() {
  local s="$1"
  s="${s%/}"
  case "$s" in
    *://*) printf '%s' "$s" ;;
    *)     printf 'http://%s' "$s" ;;
  esac
}

check_addr() {
  local a
  for a in "$@"; do
    case "$a" in
      *://*) die "地址不要带 http(s):// 前缀: $a（写成 host:port）" ;;
      *:*)   : ;;
      *)     warn "$a 未带端口（默认按 443 处理）；Harbor http 或 registry 私服必须写明端口，如 $a:80 / $a:5000" ;;
    esac
  done
}

# ------------------------------------------------------------
# probe: 探测本机可用的私服地址（不需要 root）
#   候选 = 默认网关（NAT 场景网关即宿主机）+ 直连地址（桥接场景填 91 内网 IP）
#   命中后看 _catalog 有货没货、5001 缓存实例是否在跑，打印下一步命令
#   注意所有 curl 带 --noproxy '*'：机器配置了 http_proxy 时，内网地址走
#   代理出去必 502（no_proxy 的 CIDR 写法大多数 curl 不认，见 setup-proxy.sh）
# ------------------------------------------------------------
probe_registry() {
  log_env_proxy "probe_registry"
  local port="${1:-5000}" extra="${2:-}"
  if ! command -v curl >/dev/null 2>&1; then
    die "未找到 curl，无法探测（安装 curl 后重试，或直接给 setup-registry-client.sh 传地址）"
  fi

  # 默认网关：NAT 虚拟机场景 = 宿主机（virbr0 网段的 .1）
  local gw=""
  if command -v ip >/dev/null 2>&1; then
    gw="$(ip route 2>/dev/null | awk '/^default/{print $3; exit}')"
  fi

  # 候选去重（网关可能与直连地址相同）
  local -a cands=()
  local a
  for a in "$gw" "$(strip_scheme "$extra")"; do
    [ -n "$a" ] || continue
    local dup=0
    local c
    for c in "${cands[@]:-}"; do
      [ "$c" = "$a" ] && { dup=1; break; }
    done
    [ "$dup" = "0" ] && cands+=("$a")
  done
  [ "${#cands[@]}" -gt 0 ] || die "没探测到默认网关（无 ip 命令？），请把直连地址作为第二个参数传入重试"

  # 逐个候选测 /v2/（200/401 都算 registry 在响应）
  local winner="" code
  for a in "${cands[@]}"; do
    code="$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 3 "http://${a}:${port}/v2/" 2>/dev/null || true)"
    case "$code" in
      200|401)
        ok "可达: http://${a}:${port}  （HTTP ${code}）"
        [ -z "$winner" ] && winner="$a"
        ;;
      "")     warn "不通: ${a}:${port}（无响应）" ;;
      *)      warn "不通: ${a}:${port}（HTTP ${code}）" ;;
    esac
  done

  if [ -z "$winner" ]; then
    err "所有候选地址都不可达。检查：① 91 上私服是否在跑（./setup-registry.sh test）"
    err "  ② 防火墙是否放行 ${port}/tcp  ③ 桥接场景用第二个参数传 91 的内网 IP"
    exit 1
  fi

  # 看仓库里有没有货
  local catalog repos=""
  catalog="$(curl --noproxy '*' -s --max-time 3 "http://${winner}:${port}/v2/_catalog" 2>/dev/null || true)"
  if echo "$catalog" | grep -q '"repositories"'; then
    # 用 tr 剥 JSON 标点（GNU sed 对括号表达式里的 \{ 会报 Invalid content of \{\}）
    repos="$(echo "$catalog" | tr ',' '\n' | tr -d '[]{}"' | sed -E 's/^repositories://' | grep -v '^[[:space:]]*$' | head -5 | tr '\n' ' ')"
  fi
  if [ -n "$repos" ]; then
    ok "私服里已有镜像，如: ${repos}..."
  else
    warn "私服可达但仓库是空的——先在 91（或有镜像的机器）上跑 push-images.sh 推一批"
  fi

  # 5001 缓存实例顺带探测，命中就建议一起配 --mirror
  local mirror_hint=""
  if [ "$port" != "5001" ]; then
    code="$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 3 "http://${winner}:5001/v2/" 2>/dev/null || true)"
    case "$code" in
      200)
        ok "缓存实例也在跑: http://${winner}:5001（docker.io 镜像透明缓存）"
        mirror_hint=" --mirror ${winner}:5001"
        ;;
    esac
  fi

  echo ""
  echo "下一步（本机配置接入，需 root）："
  echo "  sudo bash setup-registry-client.sh ${winner}:${port}${mirror_hint} --restart"
}

# 校验 daemon.json 仍是合法 JSON（改坏它 docker 会起不来）
validate_json() {
  local f="$1"
  if command -v python3 >/dev/null 2>&1; then
    python3 -m json.tool "$f" >/dev/null 2>&1
  elif command -v python >/dev/null 2>&1; then
    python -m json.tool "$f" >/dev/null 2>&1
  elif command -v jq >/dev/null 2>&1; then
    jq empty "$f" >/dev/null 2>&1
  fi
}

# 找可用的 JSON 工具：python3 > python > jq；都没有只能给手工编辑指引
# 参数: <daemon.json路径> <key> <动作add|set|remove> <逗号分隔的值列表>
#   add    = 合并去重（保留原顺序，新值追加在后）
#   set    = 整份替换为该值列表（去重保序）——mirror 列表用，避免旧配置残留
#   remove = 从原列表移除指定值
merge_daemon_json() {
  local f="$1" key="$2" op="$3" values_csv="$4"
  local py=""
  if command -v python3 >/dev/null 2>&1; then py="python3"
  elif command -v python >/dev/null 2>&1; then py="python"
  fi
  local py_code="
import json, sys
# 兼容 python2（rhel7）与 python3：不用 print(file=) 语法、不用 f-string
try:
    unicode
except NameError:
    unicode = str  # python3 没有 unicode 类型
path, key, op, values = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4].split(',')
try:
    with open(path) as fp:
        cfg = json.load(fp)
except Exception:
    cfg = {}
if not isinstance(cfg, dict):
    sys.stderr.write(u'daemon.json 根节点不是对象，不敢自动改，请手工处理: ' + path + u'\n')
    sys.exit(2)
cur = cfg.get(key)
if cur is None:
    cur = []
elif isinstance(cur, str) or isinstance(cur, unicode):
    cur = [cur]
elif not isinstance(cur, list):
    sys.stderr.write(u'daemon.json 中 ' + key + u' 不是列表，不敢自动改，请手工处理\n')
    sys.exit(2)
out = []
if op == 'set':
    for v in values:
        if v not in out:
            out.append(v)
elif op == 'add':
    for v in cur + values:
        if v not in out:
            out.append(v)
else:
    for v in cur:
        if v not in values:
            out.append(v)
if out:
    cfg[key] = out
else:
    cfg.pop(key, None)
with open(path, 'w') as fp:
    json.dump(cfg, fp, indent=2, ensure_ascii=False)
    fp.write(u'\n')
"
  if [ -n "$py" ]; then
    "$py" -c "$py_code" "$f" "$key" "$op" "$values_csv"
    return $?
  fi
  if command -v jq >/dev/null 2>&1; then
    local json_arr
    json_arr="$(printf '%s' "$values_csv" | awk -v RS=',' 'NF{gsub(/"/,""); printf "%s\"%s\"", sep, $0; sep=","}')"
    json_arr="[${json_arr}]"
    if [ "$op" = "add" ]; then
      jq --argjson add "$json_arr" --arg k "$key" \
        '.[$k] = (((.[$k] // []) + (if ($add|type)=="array" then $add else [$add] end)) | unique)' \
        "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    elif [ "$op" = "set" ]; then
      # unique 会排序、破坏 mirror 回退顺序：用 reduce 去重保序
      jq --argjson new "$json_arr" --arg k "$key" \
        '.[$k] = ((if ($new|type)=="array" then $new else [$new] end)
          | reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end))' \
        "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    else
      jq --argjson rm "$json_arr" --arg k "$key" \
        '.[$k] = ((.[$k] // []) - $rm) | if .[$k] == [] then del(.[$k]) else . end' \
        "$f" > "$f.tmp" && mv "$f.tmp" "$f"
    fi
    return $?
  fi
  echo "本机没有 python3/python/jq，无法自动合并 $f，请手工编辑，加入：" >&2
  echo '  {' >&2
  echo '    "insecure-registries": ["<私服host:port>", ...],' >&2
  echo '    "registry-mirrors": ["http://<缓存host:port>"]   # 可选' >&2
  echo '  }' >&2
  return 3
}

want_docker()     { [ "$TARGET" = "docker" ] || [ "$TARGET" = "both" ]; }
want_containerd() { [ "$TARGET" = "containerd" ] || [ "$TARGET" = "both" ]; }

# HTTP mirror（http://...）在 Docker 侧需要 host:port 出现在 insecure-registries，
# 否则报 server gave HTTP response to HTTPS client；https:// 的不需要
http_mirror_insecure_hosts() {
  local m h out=""
  for m in $(printf '%s' "$1" | tr ',' ' '); do
    [ -n "$m" ] || continue
    case "$m" in
      http://*) h="$(strip_scheme "$m")"; out="${out:+$out,}$h" ;;
    esac
  done
  printf '%s' "$out"
}

restart_services() {
  local restarted=0
  if want_docker; then
    if have_docker; then
      if command -v systemctl >/dev/null 2>&1; then
        systemctl restart docker
      else
        service docker restart
      fi
      ok "docker 已重启，配置生效"
      restarted=1
      sleep 2
      docker info >/dev/null 2>&1 || warn "docker 重启后 daemon 异常，检查: systemctl status docker / journalctl -u docker"
    else
      warn "未安装 docker，配置已写好，装完 docker 自动生效"
    fi
  fi
  if want_containerd && have_containerd && command -v systemctl >/dev/null 2>&1; then
    systemctl restart containerd && ok "containerd 已重启（kubelet 拉取走新配置）"
    restarted=1
  fi
  [ "$restarted" -eq 1 ] || warn "未重启任何服务（--target 对应的服务未安装或无 systemctl）"
}

apply_config() {
  local addrs_csv="$1" mirrors_csv="$2" do_restart="$3"
  need_root "$@"

  if want_docker; then
    local insecure_csv=""
    # 可信 HTTPS 私服不加入 insecure-registries；HTTP/自签 HTTPS 才需要
    [ "$PRIVATE_TLS" != "https" ] && insecure_csv="$addrs_csv"
    local mirror_insecure
    mirror_insecure="$(http_mirror_insecure_hosts "$mirrors_csv")"
    [ -n "$mirror_insecure" ] && insecure_csv="${insecure_csv:+$insecure_csv,}$mirror_insecure"

    # 可信 HTTPS 私服不带 mirror 时 Docker 侧无需任何改动，别凭空造出 daemon.json
    if [ -n "$insecure_csv" ] || [ -n "$mirrors_csv" ]; then
      mkdir -p "$(dirname "$DAEMON_JSON")"
      if [ -f "$DAEMON_JSON" ]; then
        mkdir -p "$BACKUP_DIR"
        cp -a "$DAEMON_JSON" "$BACKUP_DIR/"
        ok "原配置已备份: $BACKUP_DIR/daemon.json"
      fi
      if [ -n "$insecure_csv" ]; then
        if ! merge_daemon_json "$DAEMON_JSON" "insecure-registries" "add" "$insecure_csv"; then
          err "insecure-registries 写入失败（见上方提示），未完成配置"; exit 1
        fi
        ok "insecure-registries 已更新: $(echo "$insecure_csv" | tr ',' ' ')"
      fi
      if [ -n "$mirrors_csv" ]; then
        # 整份替换：与 certs.d/docker.io/hosts.toml 保持一致（最后一次 --mirror 为准）
        if ! merge_daemon_json "$DAEMON_JSON" "registry-mirrors" "set" "$mirrors_csv"; then
          err "registry-mirrors 写入失败（见上方提示），未完成配置"; exit 1
        fi
        ok "registry-mirrors 已更新（整份替换）: $(echo "$mirrors_csv" | tr ',' ' ')"
      fi
      if ! validate_json "$DAEMON_JSON"; then
        err "daemon.json 写入后不是合法 JSON！立即恢复备份: cp $BACKUP_DIR/daemon.json $DAEMON_JSON"
        exit 1
      fi
      chmod 644 "$DAEMON_JSON"
    else
      echo "Docker 侧无需改动（可信 HTTPS 私服且未指定 --mirror）"
    fi
  fi

  # containerd（K8s 节点）侧：daemon.json 对 kubelet 完全无效，必须配 certs.d
  if want_containerd; then
    if have_containerd; then
      check_cri_config_path
      local a
      for a in $(printf '%s' "$addrs_csv" | tr ',' ' '); do
        [ -n "$a" ] && write_cri_hosts "$a" "$PRIVATE_TLS"
      done
      if [ -n "$mirrors_csv" ]; then
        write_dockerio_mirrors "$mirrors_csv"
        write_k8s_registry_mapping
      fi
    else
      warn "未检测到 containerd（非 K8s 节点），跳过 certs.d 配置"
    fi
  fi

  if [ "$do_restart" = "1" ]; then
    restart_services
  else
    warn "配置已写入，需重启 $TARGET 涉及的服务才生效:"
    echo "  sudo systemctl restart docker; sudo systemctl restart containerd   # 或重跑本脚本加 --restart"
  fi
}

do_show() {
  if want_docker; then
    echo "=== $DAEMON_JSON ==="
    if [ -f "$DAEMON_JSON" ]; then
      cat "$DAEMON_JSON"
    else
      echo "  (不存在)"
    fi
    echo ""
    echo "=== docker info 实际生效（未重启的修改不会体现在这里） ==="
    if have_docker && docker info >/dev/null 2>&1; then
      docker info 2>/dev/null | grep -A6 -E 'Insecure Registries|Registry Mirrors' || echo "  (无 insecure-registries / registry-mirrors 配置)"
    else
      echo "  (docker 未安装或 daemon 不可用)"
    fi
  fi
  if want_containerd; then
    echo ""
    echo "=== $CERTS_DIR (containerd hosts.toml) ==="
    if [ -d "$CERTS_DIR" ]; then
      local f found=0
      for f in "$CERTS_DIR"/*/hosts.toml; do
        [ -f "$f" ] || continue
        found=1
        echo "--- $f ---"
        cat "$f"
      done
      [ "$found" -eq 1 ] || echo "  (无 hosts.toml)"
    else
      echo "  (目录不存在)"
    fi
  fi
}

do_remove() {
  local do_restart="$1"; shift
  local hosts="$1" mirrors="$2"
  need_root "remove"
  [ -n "$hosts$mirrors" ] || die "remove 需要至少一个地址参数"
  if want_docker && [ -f "$DAEMON_JSON" ]; then
    mkdir -p "$BACKUP_DIR"
    cp -a "$DAEMON_JSON" "$BACKUP_DIR/"
    ok "原配置已备份: $BACKUP_DIR/daemon.json"
    local rm_insecure="$hosts" rm_http_mirrors
    rm_http_mirrors="$(http_mirror_insecure_hosts "$mirrors")"
    [ -n "$rm_http_mirrors" ] && rm_insecure="${rm_insecure:+$rm_insecure,}$rm_http_mirrors"
    [ -n "$rm_insecure" ] && merge_daemon_json "$DAEMON_JSON" "insecure-registries" "remove" "$rm_insecure"
    [ -n "$mirrors" ] && merge_daemon_json "$DAEMON_JSON" "registry-mirrors" "remove" "$mirrors"
    validate_json "$DAEMON_JSON" || { err "daemon.json 损坏，恢复: cp $BACKUP_DIR/daemon.json $DAEMON_JSON"; exit 1; }
    ok "已移除指定地址"
  fi
  # 顺带清理本脚本生成的 containerd hosts.toml（只删带生成标记的，不动手工配置）
  if want_containerd && have_containerd; then
    local h
    for h in $(echo "$hosts" | tr ',' ' '); do
      [ -n "$h" ] && remove_cri_hosts "$h"
    done
    # 只移除指定的 docker.io mirror；其他 mirror 保留（不再整删 docker.io）
    [ -n "$mirrors" ] && remove_dockerio_mirrors "$mirrors"
  fi
  if [ "$do_restart" = "1" ]; then
    restart_services
  else
    warn "如需立即生效: sudo systemctl restart docker containerd"
  fi
}

remove_cri_hosts() {
  local f="$CERTS_DIR/$1/hosts.toml"
  if [ -f "$f" ] && is_generated_hosts "$f"; then
    rm -f "$f" && ok "已移除 $f"
  fi
}

# 从本脚本生成的 certs.d/docker.io/hosts.toml 里移除指定 mirror 的 [host."..."] 段；
# 其他 mirror 保留（与 daemon.json registry-mirrors 的精确移除保持一致）；
# 一个 mirror 都不剩时删掉该文件，让 containerd 回到默认 docker.io 行为
remove_dockerio_mirrors() {
  local mirrors_csv="$1" f="$CERTS_DIR/docker.io/hosts.toml"
  [ -n "$mirrors_csv" ] || return 0
  [ -f "$f" ] || return 0
  if ! is_generated_hosts "$f"; then
    warn "$f 不是本工具链生成的，跳过不修改"
    return 0
  fi
  cp -a "$f" "$f.bak.$TS"
  local rm_list tmp="$f.tmp.$$"
  rm_list="$(echo "$mirrors_csv" | tr ',' ' ')"
  awk -v rm="$rm_list" '
    BEGIN {
      n = split(rm, arr, " ")
      for (i = 1; i <= n; i++) drop["[host.\"" arr[i] "\"]"] = 1
      skip = 0
    }
    /^\[/ {
      skip = 0
      if ($0 in drop) { skip = 1; next }
    }
    skip { next }
    { print }
  ' "$f" > "$tmp"
  if grep -q '^\[host\.' "$tmp"; then
    mv "$tmp" "$f"
    ok "已移除指定 mirror，其余保留: $f"
  else
    rm -f "$tmp" "$f"
    ok "已移除全部 docker.io mirror，清理 $f"
  fi
}

usage() {
  echo "setup-registry-client.sh $VERSION"
  cat <<'EOF'
用法: sudo bash setup-registry-client.sh <私服地址...> [--mirror <缓存/加速器地址...>] [--target docker|containerd|both] [--https|--self-signed] [--restart]
      sudo bash setup-registry-client.sh probe [端口] [直连地址]
      sudo bash setup-registry-client.sh show [--target ...]
      sudo bash setup-registry-client.sh remove <地址...> [--mirror <地址...>] [--target ...] [--restart]

  地址: host:port（非 443 端口必须写明端口，如 registry.internal:5000）；
        多个用空格或逗号分隔
  说明: 私服地址 = 只让带该前缀的镜像直连私服（多个地址累加）；
        --mirror = 只让 docker.io 镜像透明走缓存/加速器（列表整份替换，
        最后一次 --mirror 为准；不带 --mirror 的执行不动已有 mirror 配置）
  --target [docker|containerd|both]  只改 Docker（daemon.json）/ 只改 containerd
                   （certs.d/*/hosts.toml）/ 两边都改（默认 both）
  --https          私服是可信 HTTPS：不加入 insecure-registries
  --self-signed    私服是自签 HTTPS：Docker 加入 insecure-registries，
                   containerd hosts.toml 写 skip_verify = true
  probe            探测可用私服地址（不需要 root）：候选 = 默认网关（NAT 场景
                   即宿主机）+ 直连地址（桥接场景填 91 的内网 IP），
                   命中后看仓库存货与 5001 缓存，打印下一步命令
  --mirror <地址>  写入 registry-mirrors / certs.d/docker.io（只对 docker.io 生效）；
                   可按序给多个（逗号/空格分隔）；不带值时用 ACCELERATOR_DEFAULT；
                   http:// 的 mirror 自动把 host:port 补进 insecure-registries
  --restart        写完自动重启 --target 涉及的服务（默认只提示）
  show             查看当前 daemon.json、certs.d hosts.toml 与 docker info 生效情况
  remove           从配置中移除指定地址（--mirror 后的地址从 mirror 列表移除，
                   其余 mirror/私服保留）

示例:
  sudo bash setup-registry-client.sh --target docker 192.168.40.9:5000      # 只改 Docker
  sudo bash setup-registry-client.sh --target containerd 192.168.40.9:5000  # 只改 containerd
  sudo bash setup-registry-client.sh --target docker --mirror 192.168.40.91:5000 --restart
  sudo bash setup-registry-client.sh 192.168.40.9:5000 --mirror 192.168.40.9:5001 --restart
  sudo bash setup-registry-client.sh --https registry.internal:5000         # 可信 HTTPS 私服
  bash setup-registry-client.sh probe                                        # NAT 虚拟机里先探测
  bash setup-registry-client.sh probe 5000 192.168.40.91                     # 桥接：补直连地址
EOF
}

main() {
  log_init setup-registry-client
  log_diag_register registry containerd
  if [ $# -eq 0 ]; then usage; exit 1; fi
  case "$1" in
    --version|-v) echo "setup-registry-client.sh $VERSION"; exit 0 ;;
    --help|-h|help) usage; exit 0 ;;
  esac

  local do_restart=0 want_show=0 want_remove=0 want_probe=0
  local -a addrs=() mirrors=() remove_hosts=() remove_mirrors=()
  local a
  while [ $# -gt 0 ]; do
    a="$1"; shift
    case "$a" in
      --restart) do_restart=1 ;;
      --target)
        local tv="${1:-}"
        case "$tv" in
          docker|containerd|both) TARGET="$tv"; shift ;;
          *) die "--target 只接受 docker|containerd|both（当前: '${tv:-空}'）" ;;
        esac ;;
      --https) PRIVATE_TLS="https" ;;
      --self-signed) PRIVATE_TLS="self-signed" ;;
      --mirror)
        # 值可省略：省略时用 ACCELERATOR_DEFAULT 常量（可逗号/空格分隔多个）
        local mv="" one
        if [ $# -gt 0 ] && case "$1" in --*|show|remove|probe) false ;; *) true ;; esac; then
          mv="$1"; shift
        fi
        if [ -z "$mv" ]; then
          mv="${ACCELERATOR_DEFAULT:-}"
          [ -n "$mv" ] || die "--mirror 未带值且未配置公共加速器（设置页维护 ACCELERATOR_DEFAULT，或 --mirror <URL> 指定）"
        fi
        # remove 模式下 --mirror 指定的是要从 registry-mirrors 里删的地址
        if [ "$want_remove" = "1" ]; then
          for one in $(printf '%s' "$mv" | tr ',;' '  '); do
            [ -n "$one" ] && remove_mirrors+=("$(normalize_mirror "$one")")
          done
        else
          for one in $(printf '%s' "$mv" | tr ',;' '  '); do
            [ -n "$one" ] && mirrors+=("$(normalize_mirror "$one")")
          done
        fi ;;
      show) want_show=1 ;;
      remove) want_remove=1 ;;
      probe) want_probe=1 ;;
      *)
        # 一个参数里可能是多个地址（空格/逗号分隔）：拆成逐个登记
        local pa one
        for pa in $(printf '%s' "$a" | tr ',;' '  '); do
          [ -n "$pa" ] || continue
          one="$(strip_scheme "$pa")"
          if [ "$want_remove" = "1" ]; then
            remove_hosts+=("$one")
          else
            addrs+=("$one")
          fi
        done ;;
    esac
  done

  if [ "$want_show" = "1" ]; then cmd_show; exit 0; fi

  if [ "$want_remove" = "1" ]; then
    cmd_remove "$do_restart" "$(IFS=,; echo "${remove_hosts[*]:-}")" "$(IFS=,; echo "${remove_mirrors[*]:-}")"
    exit 0
  fi

  # probe 不需要 root；位置参数 = [端口] [直连地址]，缺省 5000
  if [ "$want_probe" = "1" ]; then
    probe_registry "${addrs[0]:-}" "${addrs[1]:-}"
    exit 0
  fi

  # 私服地址与 mirror 至少有其一（accelerator-only 机器只配 mirror）
  if [ "${#addrs[@]}" -eq 0 ] && [ "${#mirrors[@]}" -eq 0 ]; then
    usage; die "至少要给一个私服地址或 --mirror（accelerator-only 机器可只给 --mirror）"
  fi
  [ "${#addrs[@]}" -gt 0 ] && check_addr "${addrs[@]}"

  local addrs_csv mirrors_csv=""
  addrs_csv="$(IFS=,; echo "${addrs[*]:-}")"
  [ "${#mirrors[@]}" -gt 0 ] && mirrors_csv="$(IFS=,; echo "${mirrors[*]}")"

  apply_config "$addrs_csv" "$mirrors_csv" "$do_restart"

  echo ""
  echo "验证: sudo bash setup-registry-client.sh show --target $TARGET"
  if [ "${#addrs[@]}" -gt 0 ]; then
    echo "拉取: ${addrs[0]}/redis:7-alpine   # 私服里的镜像（docker / crictl 均按前缀直连）"
  else
    echo "拉取: nginx:alpine   # docker.io 镜像自动走加速器/缓存"
  fi
}

# 子命令处理函数单独起名，避免与 flag 变量/子命令字面量混淆
cmd_show() { do_show; }
cmd_remove() { do_remove "$@"; }

# 只在直接执行时跑主流程（被 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
