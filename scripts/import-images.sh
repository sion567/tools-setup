#!/bin/bash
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

GREEN='\033[0;32m'; YELLOW='\033[1;33m'; RED='\033[0;31m'; CYAN='\033[0;36m'; NC='\033[0m'

log()   { echo -e "${GREEN}[OK] $1${NC}"   | tee -a "$RUN_DIR/import.log"; }
warn()  { echo -e "${YELLOW}[WARN] $1${NC}" | tee -a "$RUN_DIR/import.log"; }
err()   { echo -e "${RED}[ERR] $1${NC}"   | tee -a "$RUN_DIR/import.log"; }
info()  { echo -e "${CYAN}[..] $1${NC}"   | tee -a "$RUN_DIR/import.log"; }

check_sha256sum() {
  if ! command -v sha256sum &>/dev/null; then
    err "sha256sum 未找到，请安装 coreutils"
    exit 1
  fi
}

check_docker() {
  if ! command -v docker &>/dev/null; then
    err "docker 未安装"
    exit 1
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
    err "目录不存在: $base_dir"
    exit 1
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
    err "目录不存在: $base_dir"
    exit 1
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

  if ! curl --noproxy '*' -s "http://$registry_url/v2/" > /dev/null 2>&1; then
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
          if docker push "$remote_tag" 2>>"$RUN_DIR/import.log"; then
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
        if docker push "$remote_tag" 2>>"$RUN_DIR/import.log"; then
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
        err "未登录，无法 push"
        exit 1
      fi
    else
      err "非交互环境未登录 $registry_host，请先执行 docker login $registry_host"
      exit 1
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
        if docker push "$remote_tag" 2>>"$RUN_DIR/import.log"; then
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
          if docker push "$remote_tag" 2>>"$RUN_DIR/import.log"; then
            log "    push 成功"
          else
            warn "    push 失败"
            push_ok=false
          fi

          if [ "$push_ok" = true ]; then
            docker tag "$img" "$date_tag" 2>>"$RUN_DIR/import.log"
            docker push "$date_tag" 2>>"$RUN_DIR/import.log"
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
