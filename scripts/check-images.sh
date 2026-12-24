#!/bin/bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# 镜像内容健康预筛（containerd image store）
# 原理: 新版 docker images 的 CONTENT SIZE 列 = content store 实际留存的
#       压缩 blob 大小；DISK USAGE = 快照已解包体积。pull 共享层去重导致
#       blob 未登记（containerd#8973 / moby#49473）的镜像，CONTENT 远小于
#       DISK，docker save 必产出只含元数据的坏包（几百 KB），且能通过
#       sha256 校验，到 docker load 才炸
# 用法: ./check-images.sh [阈值%]
#       阈值默认 10，即 CONTENT < DISK*10% 判可疑；本脚本只读不改任何镜像
# 退出码: 0=全部健康  2=发现可疑镜像  1=环境错误
# 版本: v1.0.1
# 修复说明(v1.0.1):
#   - 主流程包进 main() 并加执行守卫：可被测试框架 source 而不误执行
# ============================================================

RUN_DIR="$(pwd)"
GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'
log()  { echo -e "${GREEN}[OK] $1${NC}"; }
warn() { echo -e "${YELLOW}[WARN] $1${NC}"; }
err()  { echo -e "${RED}[ERR] $1${NC}"; }
info() { echo -e "${CYAN}[..] $1${NC}"; }

main() {
  local THRESHOLD="${1:-10}"
  local REPORT
  REPORT="${RUN_DIR}/image-health-$(date +%Y%m%d-%H%M%S).csv"

  if ! command -v docker >/dev/null 2>&1; then
    err "docker 未安装或不在 PATH 中"; exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    err "docker daemon 不可用（未启动 / 无权限）"; exit 1
  fi

  local TABLE
  TABLE=$(docker images 2>/dev/null) || { err "docker images 执行失败"; exit 1; }

  # 经典 overlay2 存储没有 CONTENT SIZE 列：不受此 bug 影响，无需筛查
  if ! echo "$TABLE" | grep -q "CONTENT"; then
    info "本机不是 containerd image store（docker images 无 CONTENT SIZE 列），"
    info "不涉及缺 blob 问题，无需筛查，退出"
    exit 0
  fi

  info "开始筛查（阈值: CONTENT < DISK*${THRESHOLD}% 判可疑）..."
  echo "镜像,DISK USAGE,CONTENT SIZE,结论" > "$REPORT"

  # 表头列名 DISK USAGE / CONTENT SIZE 各占两个词，数据行字段位置固定：
  #   $1=镜像(repo:tag) $2=ID $3=DISK USAGE值 $4=CONTENT SIZE值
  # 用 "同时含 IMAGE/DISK/CONTENT 的行" 定位表头，跳过 docker 可能打印的提示行
  local RESULTS
  RESULTS=$(echo "$TABLE" | awk -v th="$THRESHOLD" '
    function mb(s,  u){ u=s; sub(/[0-9.]+/,"",u); n=s+0
      if(u=="kB") return n/1024; if(u=="MB") return n
      if(u=="GB") return n*1024; if(u=="TB") return n*1048576
      return n/1048576 }
    /IMAGE/ && /DISK/ && /CONTENT/ { hdr=1; next }
    hdr && NF>=4 {
      img=$1; du=$3; cs=$4
      d=mb(du); c=mb(cs); total++
      if (d>0 && c < d*th/100) { printf "%s\t%s\t%s\n", img, du, cs; bad++ }
    }
    END { printf "%d\t%d\n", total+0, bad+0 }
  ')

  local TAIL
  TAIL=$(echo "$RESULTS" | tail -1)
  local TOTAL
  TOTAL=$(echo "$TAIL" | cut -f1)
  local BAD
  BAD=$(echo "$TAIL" | cut -f2)
  local SUSPECTS
  SUSPECTS=$(echo "$RESULTS" | sed '$d')

  if [ "${TOTAL:-0}" -eq 0 ]; then
    warn "本机没有带 tag 镜像，无需筛查"
    exit 0
  fi

  if [ -n "$SUSPECTS" ]; then
    err "发现 $BAD / $TOTAL 个镜像 blob 缺失（save 必产出坏包）："
    local img du cs
    while IFS=$'\t' read -r img du cs; do
      [ -z "$img" ] && continue
      err "  缺blob: $img  (DISK=$du CONTENT=$cs)"
      echo "$img,$du,$cs,缺blob-save必坏" >> "$REPORT"
    done <<< "$SUSPECTS"
    err "明细已写入: $REPORT"
    echo "  处置建议:"
    echo "    ① 在其他机器找 CONTENT 正常的同名镜像，导出后传过来"
    echo "    ② 镜像有在跑的容器时可 docker export 保底（单层扁平镜像，丢元数据）"
    echo "    ③ 首选 skopeo 拷成 tar 再 docker load（绕过 pull 去重路径，最稳）："
    echo "       sudo apt install skopeo"
    echo "       skopeo copy --override-os linux --override-arch amd64 \\"
    echo "         docker://<镜像站>/<路径>/<名>:<tag> docker-archive:<名>.tar:<名>:<tag>"
    echo "       docker load -i <名>.tar 后验收 CONTENT SIZE"
    echo "       其次才是删镜像+等 GC+docker pull（pull 仍可能走去重路径再次踩坑）"
    exit 2
  else
    log "全部 $TOTAL 个镜像 CONTENT 正常，save 不会踩缺 blob 坑"
    exit 0
  fi
}

# 只在直接执行时跑主流程（被测试框架 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
