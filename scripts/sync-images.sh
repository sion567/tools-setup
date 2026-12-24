#!/bin/bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/process substitution）自动改用 bash 重跑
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

# skopeo 缺失时自动安装；进度直接回显不静默（GUI 有 180s 无输出看门狗）
ensure_skopeo() {
  command -v skopeo >/dev/null 2>&1 && return 0
  echo "[info] skopeo 未安装，尝试自动安装（进度见下方输出）..."
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y skopeo
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y skopeo
  elif command -v yum >/dev/null 2>&1; then
    yum install -y skopeo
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
  if curl --noproxy '*' -s -o /dev/null --max-time 5 "http://${1}/v2/" 2>/dev/null; then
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
      if retry_run "skopeo push $img" skopeo copy --all --tls-verify=false "docker-daemon:${img}" "$dest" 2>>"$LOG"; then
        ok "    push 成功"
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
        if retry_run "skopeo pull $img" env http_proxy="$sp" https_proxy="$sp" \
          skopeo copy --all --tls-verify=false "docker://${UPSTREAM}/${img}" "$dest" 2>>"$LOG"; then
          pull_ok=1
        fi
      elif retry_run "skopeo pull $img" skopeo copy --all --tls-verify=false "docker://${UPSTREAM}/${img}" "$dest" 2>>"$LOG"; then
        pull_ok=1
      fi
      if [ "$pull_ok" = "1" ]; then
        ok "    补拉成功"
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
      if retry_run "skopeo push $img" skopeo copy --all --tls-verify=false "docker-daemon:${img}" "$dest" 2>>"$LOG"; then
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
