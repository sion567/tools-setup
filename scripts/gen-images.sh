#!/bin/bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# 生成 images.txt —— 本地全量镜像清单（供 export-images.sh 备份消费）
# 场景：镜像下载不了时，先备份本机已有的全部镜像，统一管理
# 主来源：docker images（本机全量），并探测 compose/k8s 中声明但本机缺失的镜像
# 用法：./gen-images.sh [输出文件]   默认 images.txt
# 版本: v2.1.1
# 修复说明(v2.1.1):
#   - 主流程包进 main() 并加执行守卫：可被测试框架 source 而不误执行
# 修复说明(v2.1.0):
#   - 拆分 "docker images 是否成功" 与 "grep 是否有输出" 的判定，
#     本地无镜像/只有 dangling 时不再因 pipefail + grep 退出码 1 误报"执行失败"
# ============================================================
set -uo pipefail

ok()   { echo "${GREEN}[OK]${NC} $1"; }
warn() { echo "${YELLOW}[!!]${NC} $1"; }
err()  { echo "${RED}[ERR]${NC} $1"; }

collect_decl() {
  sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/[[:space:]]+#.*$//; s/^["'"'"']+//; s/["'"'"']+$//; s/^[[:space:]]+//; s/[[:space:]]+$//' \
    | grep -vE '^(#|$)' || true
}

main() {
  local OUTPUT="${1:-images.txt}"
  local RUN_DIR
  RUN_DIR="$(pwd)"
  shopt -s nullglob

  if [ -t 1 ]; then
    GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YELLOW=$'\033[0;33m'; NC=$'\033[0m'
  else
    GREEN=''; RED=''; YELLOW=''; NC=''
  fi

  if ! command -v docker >/dev/null 2>&1; then
    err "未找到 docker 命令，请先安装或加入 PATH，已中止。"; exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    err "docker daemon 不可用（未启动 / 无权限 / socket 未挂载），已中止，不生成空清单。"; exit 1
  fi
  ok "docker 可用"

  # 非 local：EXIT trap 在主函数返回后触发时仍能引用（set -u 下不会 unbound）
  TMP="$(mktemp)"; DECL="$(mktemp)"; MISS="$(mktemp)"; RAW="$(mktemp)"
  trap 'rm -f "$TMP" "$DECL" "$MISS" "$RAW"' EXIT

  # 主来源：本地全部镜像（排除无 tag 的 dangling，无法 save/restore 定位）
  # 注意：docker images 成功与 grep 是否有输出分开判定，避免空结果被 pipefail 误报
  if ! docker images --format '{{.Repository}}:{{.Tag}}' > "$RAW" 2>/dev/null; then
    err "docker images 执行失败，已中止"; exit 1
  fi
  grep -vE ':<none>$' "$RAW" | sort -u > "$TMP"

  LOCAL_CNT="$(grep -c . "$TMP" || true)"
  DANGLING_CNT="$(docker images -f dangling=true -q 2>/dev/null | sort -u | grep -c . || true)"
  if [ "$LOCAL_CNT" -eq 0 ]; then
    warn "本地没有可备份的带 tag 镜像（仅有 dangling ${DANGLING_CNT} 个）；仍会生成清单，主清单为空"
  else
    ok "本地镜像提取完成：可备份 ${LOCAL_CNT} 个（另有 dangling ${DANGLING_CNT} 个未纳入）"
  fi

  local compose_files=()
  local f
  for f in docker-compose*.yml docker-compose*.yaml compose.yml compose.yaml; do
    [ -f "$f" ] && compose_files+=("$f")
  done
  if [ "${#compose_files[@]}" -gt 0 ]; then
    local extracted=0
    local cmd cfg
    for cmd in "docker compose" "docker-compose"; do
      if cfg="$($cmd config 2>/dev/null)"; then
        printf '%s\n' "$cfg" | grep -E '^[[:space:]]*image:' \
          | sed -E 's/^[[:space:]]*image:[[:space:]]*//' | collect_decl >> "$DECL"
        extracted=1; break
      fi
    done
    if [ "$extracted" -eq 0 ]; then
      grep -hE '^[[:space:]]*image:' "${compose_files[@]}" 2>/dev/null \
        | sed -E 's/^[[:space:]]*image:[[:space:]]*//' | collect_decl >> "$DECL"
    fi
    ok "compose 声明已扫描：${compose_files[*]}"
  fi

  if command -v kubectl >/dev/null 2>&1 && kubectl cluster-info >/dev/null 2>&1; then
    kubectl get pods -A \
      -o jsonpath='{range .items[*]}{.spec.containers[*].image}{"\n"}{.spec.initContainers[*].image}{"\n"}{end}' 2>/dev/null \
      | tr ' ' '\n' | collect_decl >> "$DECL"
    ok "k8s 声明已扫描"
  fi

  if [ -s "$DECL" ]; then
    local d
    while IFS= read -r d; do
      docker image inspect "$d" >/dev/null 2>&1 || printf '%s\n' "$d"
    done < <(sort -u "$DECL") > "$MISS"
  fi

  if [ -f "$OUTPUT" ]; then
    local backup
    backup="${OUTPUT}.bak.$(date +%Y%m%d%H%M%S)"
    cp "$OUTPUT" "$backup"
    warn "原清单已存在，已备份到：$backup"
  fi

  MISS_CNT=0
  [ -s "$MISS" ] && MISS_CNT="$(grep -c . "$MISS" || true)"

  {
    echo "# Docker 镜像清单（本地全量，自动生成于 $(date)）"
    echo "# 主来源：docker images（本机已有的全部镜像，已去重，排除 dangling）"
    echo "# 生成目录：$RUN_DIR"
    echo ""
    echo "# ============ 可备份镜像清单（本机已有，共 ${LOCAL_CNT} 个）============"
    sort -u "$TMP"
    echo ""
    if [ "$DANGLING_CNT" -gt 0 ]; then
      echo "# ---- 提示：另有 ${DANGLING_CNT} 个无 tag 的悬空(dangling)镜像未纳入 ----"
      echo "# 如需一并备份，可手动补其 image ID（docker images -f dangling=true -q）"
      echo ""
    fi
    if [ "$MISS_CNT" -gt 0 ]; then
      echo "# ============ 声明了但本机缺失（下载不了，无法备份）============"
      echo "# compose/k8s 中引用、但本机没有，下列镜像当前备份不了："
      sed 's/^/#   /' "$MISS"
      echo ""
    fi
    echo "# ============ 需手动补充（重跑前已备份，可放心追加）============"
    echo "# 其他需要一并备份、但不属于上述来源的本机镜像"
  } > "$OUTPUT"

  ok "已生成 $OUTPUT：可备份 ${LOCAL_CNT} 个镜像（dangling ${DANGLING_CNT} 未纳入，本机缺失 ${MISS_CNT} 个见注释）"
}

# 只在直接执行时跑主流程（被测试框架 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
