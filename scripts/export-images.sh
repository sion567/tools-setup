#!/bin/bash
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

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'

log()   { echo -e "${GREEN}[OK] $1${NC}"   | tee -a "$LOG_TARGET"; }
warn()  { echo -e "${YELLOW}[WARN] $1${NC}" | tee -a "$LOG_TARGET"; }
err()   { echo -e "${RED}[ERR] $1${NC}"   | tee -a "$LOG_TARGET"; }
info()  { echo -e "${CYAN}[..] $1${NC}"   | tee -a "$LOG_TARGET"; }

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
    err "sha256sum 未找到，请安装 coreutils"
    exit 1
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
      err "请确认目录名或切换到正确路径"
      exit 1
    fi
  else
    while IFS= read -r cs; do
      check_dirs+=("$(dirname "$cs")")
    done < <(find . -maxdepth 3 -name "*checksum*.txt" 2>/dev/null)

    if [ ${#check_dirs[@]} -eq 0 ]; then
      err "当前目录下未找到任何 checksum 文件"
      err "请先执行导出，或指定组名: $0 check <组名>"
      exit 1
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
  err "请先创建 $IMAGE_FILE，每行一个 镜像名:标签"
  exit 1
fi

if ! command -v docker &>/dev/null; then
  err "docker 未安装或不在 PATH 中"
  exit 1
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
trap 'rm -f "$SUCCESS_LIST"' EXIT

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

  if docker save "$img" -o "$output_file" >> "$LOG_TARGET" 2>&1; then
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
