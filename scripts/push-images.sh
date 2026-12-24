#!/bin/bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# 本机镜像直推私服工具
# 版本: v1.1.0
# 修复说明(v1.1.0):
#   - 主流程包进 main() 并加执行守卫：可被测试框架 source 而不误执行
#   - 镜像参数按空白拆分：GUI 模板会把"多镜像空格分隔"拼成单个引号参数
# 用途: 不走备份包（export/import），把本机已有镜像直接打 tag + push 到
#       内网私服，供其他机器 docker pull。适合"这台机器有，那台机器缺"的
#       场景——一台机器拉一次，全内网共享。
#
#   ./push-images.sh <私服地址> [镜像...]
#   例: ./push-images.sh 192.168.40.9:5000 redis:7-alpine postgres:15-alpine
#   镜像不传时读当前目录 images.txt 的非注释行
#
# 说明:
#   - 只推本机已有的镜像，不会联网 pull（与 export-images.sh 行为一致，内网拉不动）
#   - registry 私服镜像自身默认跳过（registry:2/registry:3，套娃没有意义）
#   - layer 已在私服里的 push 很快（按内容寻址去重），重复跑不浪费带宽
#   - Harbor 私服需先 docker login；推失败时看结尾提示
#
# 配套: 服务端部署 setup-registry.sh；客户端配置 setup-registry-client.sh
# ============================================================
set -uo pipefail
VERSION="v1.3.0"
# 修复说明(v1.3.0):
#   - 跳过"私服别名标签"（上一轮 push 用 docker tag 打的 addr/名字，与原名指向
#     同一镜像 ID）：重复全量推送时它会把目标叠成非法的 addr/addr/名字（实测
#     成功 41/失败 41 数量翻倍的根因）
#   - push 成功后自动清理本机别名标签（原名仍在，只摘别名）——不再"镜像翻倍"
# 修复说明(v1.2.1):
#   - push 失败识别 "server gave HTTP response to HTTPS client" 特征报错
#     （http 私服没加 insecure-registries，daemon 默认走 https 被拒——实测高频坑），
#     汇总时直接打印 setup-registry-client.sh 解法命令
# 修复说明(v1.2.0):
#   - 新增 --all：推本机全部带 tag 镜像（GUI 默认勾选，点了就有反应）；
#     来源优先级与 sync-images 对齐：命令行镜像 > --all > images.txt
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
  echo "push-images.sh $VERSION"
  cat <<'EOF'
用法: ./push-images.sh <私服地址> [--all] [镜像...]

  私服地址: host:port，如 192.168.40.9:5000（不带 http(s):// 前缀）
  --all:    推本机全部带 tag 镜像
  镜像:     镜像名:标签，可多个（空格分隔）。
            来源优先级：镜像参数 > --all > 当前目录 images.txt

环境变量:
  SKIP='镜像1 镜像2'   追加跳过的镜像（registry:2 / registry:3 默认已跳过）

例:
  ./push-images.sh 192.168.40.9:5000                       # 按 images.txt 推
  ./push-images.sh 192.168.40.9:5000 redis:7-alpine        # 推指定镜像
EOF
}

main() {
  # ---- 参数 ----
  case "${1:-}" in
    --version|-v) echo "push-images.sh $VERSION"; exit 0 ;;
    --help|-h|help|"") usage; exit 0 ;;
  esac
  local ADDR="${1:-}"
  shift || true
  [ -n "$ADDR" ] || { usage; exit 1; }
  ADDR="${ADDR#http://}"; ADDR="${ADDR#https://}"; ADDR="${ADDR%/}"

  # ---- 前置检查（--all 分支要读 docker images，提前到这里统一拦）----
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    err "docker 不可用（未安装 / daemon 未启动 / 无权限），已中止"; exit 1
  fi

  # ---- 镜像来源优先级：命令行参数 > --all（本机全量） > 当前目录 images.txt ----
  local ALL=0
  local -a IMAGES=()
  local arg img
  for arg in "$@"; do
    case "$arg" in
      --all) ALL=1 ;;
      *) # GUI 模板会把参数整体 shell_quote（多镜像空格分隔落在同一个参数里），这里拆开
        for img in $arg; do
          IMAGES+=("$img")
        done ;;
    esac
  done
  # 命令行给了具体镜像时按参数推送（--all 同时给出则忽略并提示，与 sync-images 一致）
  if [ "${#IMAGES[@]}" -eq 0 ]; then
    if [ "$ALL" = "1" ]; then
      local line
      while IFS= read -r line; do
        [ -n "$line" ] && IMAGES+=("$line")
      done < <(docker images --format '{{.Repository}}:{{.Tag}}')
    else
      if [ ! -f "$RUN_DIR/images.txt" ]; then
        err "未指定镜像且当前目录没有 images.txt（先跑 ./gen-images.sh、直接传镜像参数或 --all 推本机全量）"
        exit 1
      fi
      # 行尾 \r 防御：万一清单被 Windows 工具碰过
      while IFS= read -r line; do
        line="${line%%#*}"                 # 去行内注释
        line="$(printf '%s' "$line" | tr -d '\r' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
        [ -n "$line" ] && IMAGES+=("$line")
      done < "$RUN_DIR/images.txt"
    fi
  else
    [ "$ALL" = "1" ] && warn "--all 与镜像参数同时给出，按参数推送"
  fi

  [ "${#IMAGES[@]}" -gt 0 ] || { err "没有可推送的镜像"; exit 1; }

  # ---- 前置检查 ----
  if ! command -v docker >/dev/null 2>&1 || ! docker info >/dev/null 2>&1; then
    err "docker 不可用（未安装 / daemon 未启动 / 无权限），已中止"; exit 1
  fi
  if ! curl --noproxy '*' -s -o /dev/null --max-time 5 "http://${ADDR}/v2/" 2>/dev/null; then
    warn "私服 ${ADDR} /v2/ 暂不可达，仍继续推送（若一致失败请先在服务端跑 ./setup-registry.sh test）"
  fi

  local SKIP_EXTRA="${SKIP:-}"
  local LOG="$RUN_DIR/push.log"
  : > "$LOG"

  local total=0 ok_cnt=0 fail_cnt=0 skip_cnt=0
  local -a FAILED=()

  local img s
  for img in "${IMAGES[@]}"; do
    # 跳过私服别名标签（上一次 push 用 docker tag 打上的 addr/名字，指向同一镜像 ID）：
    # 再推会叠成 addr/addr/名字 的非法引用；成功推送后下方还会自动清理这类别名
    case "$img" in
      "${ADDR}/"*) warn "跳过（私服别名标签，原名镜像另在列表）: $img"; skip_cnt=$((skip_cnt+1)); continue ;;
    esac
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
    echo "== [$total] $img -> ${ADDR}/${img}" | tee -a "$LOG"
    if docker image inspect "$img" >/dev/null 2>&1; then
      if docker tag "$img" "${ADDR}/${img}" 2>>"$LOG" && docker push "${ADDR}/${img}" 2>>"$LOG"; then
        ok "    push 成功"
        ok_cnt=$((ok_cnt+1))
        # 清理本机别名标签（docker tag 产生的 addr/名字；原名还在，只摘别名）
        # 不清的话 docker images 会出现"镜像翻倍"，且下一轮全量会推成非法的 addr/addr/名字
        if docker rmi "${ADDR}/${img}" >/dev/null 2>&1; then
          ok "    已清理本机别名标签 ${ADDR}/${img}"
        fi
      else
        err "    push 失败，详见 $LOG"; fail_cnt=$((fail_cnt+1)); FAILED+=("$img")
      fi
    else
      err "    本机没有该镜像，跳过（不在本地的不联网拉）: $img"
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
    echo " 认证类失败（unauthorized）先: docker login ${ADDR}"
    # http 私服没进 insecure-registries 的典型特征：daemon 默认走 https 被拒
    if grep -q "server gave HTTP response to HTTPS client" "$LOG" 2>/dev/null; then
      echo ""
      echo " 检测到 HTTP/HTTPS 不匹配：本机 docker 未把私服加入 insecure-registries"
      echo "   解法: sudo bash setup-registry-client.sh ${ADDR} --restart"
      echo "   确认: docker info 2>/dev/null | grep -A3 'Insecure Registries'"
      echo "   然后 docker tag/docker push 直接重推（layer 已在私服的会秒过）"
    fi
  fi
  echo " 其他机器拉取: docker pull ${ADDR}/<镜像名:标签>"
  echo "========================================"

  [ "$fail_cnt" -eq 0 ]
}

# 只在直接执行时跑主流程（被测试框架 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
