#!/bin/bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# 内网镜像私服部署工具 —— 在汇总机/服务器上运行
# 版本: v1.1.0
# 修复说明(v1.1.0):
#   - 默认镜像 registry:2 → registry:3.1.4：2.8 已 EOL 不再收安全修复；
#     3.1.2+ 含缓存模式的 CVE-2026-85747 修复。v3 对本工具的最小化用法
#     （http + filesystem 存储 + env 代理）完全兼容：默认端口 5000、
#     存储根 /var/lib/registry、REGISTRY_PROXY_REMOTEURL 均不变
#   - 镜像名可用环境变量 REGISTRY_IMAGE 覆盖
#   - 探活/看目录的 curl 全部加 --noproxy '*'：机器配置了 http_proxy 时，
#     localhost/内网地址被代理劫持必 502（实测），导致部署后 wait 误报、
#     test 误判不可达；no_proxy 的 CIDR 写法大多数 curl 不认，只能显式绕开
#   - host 实例加 REGISTRY_STORAGE_DELETE_ENABLED=true：不开的话 DELETE
#     manifest 返回 405，GUI 私服面板的"删 tag"不可用（registry 默认禁删）
# 用途: 解决"每台机器重复从公网拉同一批镜像"—— 一台机器拉一次，全内网共享
#
#   ./setup-registry.sh host [端口]        # registry 托管实例（存镜像，可 push）
#   ./setup-registry.sh cache [端口]       # registry 代理缓存实例（透明缓存 docker.io）
#   ./setup-registry.sh harbor [安装包]    # Harbor（UI/权限/回收，2C4G+，需自备离线安装包）
#   ./setup-registry.sh show               # 查看实例状态、镜像目录、磁盘占用
#   ./setup-registry.sh test [地址]        # 私服连通性自检（默认 127.0.0.1:5000）
#   ./setup-registry.sh remove host|cache|harbor  # 停止并删除实例（数据目录保留）
#
# 三个实例互不冲突，可并存：
#   host  : 私有镜像仓库。import-images.sh registry / push-images.sh 把镜像推进来，
#           各组机器 docker pull <私服>/<镜像> 拉走
#   cache : pull-through 缓存。客户端 registry-mirrors 指它后，docker.io 镜像
#           不用改名即可透明缓存。注意：①registry-mirrors 只对 docker.io 生效，
#           gcr.io 等其他源不走缓存 ②只能拉不能推，私有镜像必须用 host
#           上游默认 docker.1ms.run，可用环境变量 REG_CACHE_UPSTREAM 修改
#   harbor: 需要自备 harbor-offline-installer-*.tgz（内网拉不了在线安装器）
#
# 客户端（各组机器）配置见 setup-registry-client.sh。
# 端口/目录/镜像默认值可用环境变量覆盖：
#   REGISTRY_IMAGE(registry:3.1.4) REGISTRY_PORT(5000) CACHE_PORT(5001)
#   REGISTRY_DATA_DIR(/data/registry) CACHE_DATA_DIR(/data/registry-cache)
#   REG_CACHE_UPSTREAM(docker.1ms.run) REG_CACHE_PROXY(缺省继承当前 shell 的
#   http(s)_proxy——cache 进程拉上游镜像站要走代理，内网无直连出网时必需)
#   HARBOR_DATA_DIR(/data/harbor) HARBOR_HOST(registry.internal)
#   HARBOR_HTTP_PORT(80) HARBOR_ADMIN_PASSWORD(不设则自动生成并打印)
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

# registry 镜像 tag：钉具体版本（2.8 EOL；3.1.2 前的缓存模式有 CVE-2026-85747）
REGISTRY_IMAGE="${REGISTRY_IMAGE:-registry:3.1.4}"
REGISTRY_PORT="${REGISTRY_PORT:-5000}"
CACHE_PORT="${CACHE_PORT:-5001}"
REGISTRY_DATA_DIR="${REGISTRY_DATA_DIR:-/data/registry}"
CACHE_DATA_DIR="${CACHE_DATA_DIR:-/data/registry-cache}"
REG_CACHE_UPSTREAM="${REG_CACHE_UPSTREAM:-https://docker.1ms.run}"
HARBOR_DATA_DIR="${HARBOR_DATA_DIR:-/data/harbor}"
HARBOR_HOST="${HARBOR_HOST:-registry.internal}"
HARBOR_HTTP_PORT="${HARBOR_HTTP_PORT:-80}"

if [ -t 1 ]; then
  GREEN=$'\033[0;32m'; RED=$'\033[0;31m'; YELLOW=$'\033[0;33m'; NC=$'\033[0m'
else
  GREEN=''; RED=''; YELLOW=''; NC=''
fi
ok()   { echo "${GREEN}[OK]${NC} $1"; }
warn() { echo "${YELLOW}[!!]${NC} $1"; }
err()  { echo "${RED}[ERR]${NC} $1"; }

check_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    err "未找到 docker 命令，请先安装或加入 PATH。"; exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    err "docker daemon 不可用（未启动 / 无权限），已中止。"; exit 1
  fi
}

# registry 镜像本机必须已有（内网通常拉不动 docker.io）；
# 本工具的备份流程（export/import）或 1ms.run 等可达源都能把它弄进来
ensure_image() {
  if docker image inspect "$REGISTRY_IMAGE" >/dev/null 2>&1; then
    ok "$REGISTRY_IMAGE 镜像已存在"
    return
  fi
  warn "本机没有 $REGISTRY_IMAGE 镜像，尝试拉取（内网拉不动属正常）..."
  if ! retry_run "docker pull $REGISTRY_IMAGE" docker pull "$REGISTRY_IMAGE" 2>/dev/null; then
    err "拉取失败。请先从可达源获取 $REGISTRY_IMAGE 再重跑，例如："
    err "  docker pull docker.1ms.run/library/registry:3.1.4 && docker tag docker.1ms.run/library/registry:3.1.4 $REGISTRY_IMAGE"
    err "  或从其他机器 docker save $REGISTRY_IMAGE 传包过来 docker load"
    exit 1
  fi
}

# 容器名冲突检查：同名容器（含已停止的）会让 docker run 直接失败
ensure_no_container() {
  local name="$1"
  if docker ps -a --format '{{.Names}}' | grep -qx "$name"; then
    err "已存在同名容器 $name。若要重建：./setup-registry.sh remove host 先删，再重跑。"
    exit 1
  fi
}

wait_registry() {
  # --noproxy '*'：机器配了 http_proxy 时，localhost 也可能被代理劫持成 502
  local url="$1"
  for _ in $(seq 1 10); do
    code="$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 3 "$url" 2>/dev/null || true)"
    [ "$code" = "200" ] && return 0
    sleep 1
  done
  return 1
}

gen_random() {
  # 优先 openssl，没有则用 /dev/urandom 兜底（tr 去掉不可见字符）
  if command -v openssl >/dev/null 2>&1; then
    openssl rand -hex 12
  else
    tr -dc 'a-zA-Z0-9' </dev/urandom | head -c 24
  fi
}

# 探测本机主 IP（多网卡取第一个），探测不到退回主机名；给客户端提示用
detect_ip() {
  local ip=""
  if command -v hostname >/dev/null 2>&1; then
    ip="$(hostname -I 2>/dev/null | awk '{print $1}')"
  fi
  [ -n "$ip" ] || ip="$(hostname 2>/dev/null || echo '<本机IP>')"
  printf '%s' "$ip"
}

# ============================================================
# host: registry 托管实例 —— 私有镜像仓库（可 push）
# ============================================================
deploy_host() {
  local port="${1:-$REGISTRY_PORT}"
  check_docker
  ensure_no_container "registry"
  ensure_image
  mkdir -p "$REGISTRY_DATA_DIR"
  info_run "docker run -d --restart=always -p ${port}:5000 -e REGISTRY_STORAGE_DELETE_ENABLED=true -v ${REGISTRY_DATA_DIR}:/var/lib/registry --name registry $REGISTRY_IMAGE"
  if ! docker run -d --restart=always -p "${port}:5000" \
      -e "REGISTRY_STORAGE_DELETE_ENABLED=true" \
      -v "$REGISTRY_DATA_DIR:/var/lib/registry" \
      --name registry "$REGISTRY_IMAGE"; then
    err "registry 容器启动失败，看 docker logs registry"; exit 1
  fi
  if wait_registry "http://127.0.0.1:${port}/v2/"; then
    ok "私服已就绪: http://127.0.0.1:${port} （数据目录 ${REGISTRY_DATA_DIR}）"
  else
    warn "容器已启动但 /v2/ 暂未响应（10s 内），稍后用 test 子命令复查"
  fi
  echo ""
  local host_ip
  host_ip="$(detect_ip)"
  echo "接下来（本机 IP 探测为 ${host_ip}，多网卡请自行确认）："
  echo "  1. 各组机器执行: sudo bash setup-registry-client.sh ${host_ip}:${port}"
  echo "     （客户端要加 insecure-registries，脚本会自动改 /etc/docker/daemon.json）"
  echo "  2. 推镜像: ./push-images.sh ${host_ip}:${port} 或 ./import-images.sh registry submissions ${host_ip}:${port}"
  echo "  3. 其他机器拉取: docker pull ${host_ip}:${port}/redis:7-alpine"
  echo "  4. 别忘了防火墙放行 ${port}/tcp（firewalld/ufw/云安全组）"
}

# ============================================================
# cache: registry 代理缓存实例 —— 只读透明缓存 docker.io
# ============================================================
deploy_cache() {
  local port="${1:-$CACHE_PORT}"
  check_docker
  ensure_no_container "registry-cache"
  ensure_image
  mkdir -p "$CACHE_DATA_DIR"
  # cache 进程拉上游镜像站需要出网：优先显式 REG_CACHE_PROXY，
  # 否则继承当前 shell 的代理变量（setup-proxy apply 后登录 shell/ sudo -E 都有）
  local p="${REG_CACHE_PROXY:-${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}}"
  local -a proxy_args=()
  if [ -n "$p" ]; then
    proxy_args=(-e "HTTP_PROXY=$p" -e "HTTPS_PROXY=$p" -e "NO_PROXY=localhost,127.0.0.1,::1")
    ok "cache 走上游 $REG_CACHE_UPSTREAM 时带代理: $p"
  else
    warn "没有检测到代理变量；若本机不能直连上游 $REG_CACHE_UPSTREAM，缓存将拉不到镜像"
    warn "（用 REG_CACHE_PROXY=代理URL ./setup-registry.sh cache 显式指定）"
  fi
  info_run "docker run -d --restart=always -p ${port}:5000 -e REGISTRY_PROXY_REMOTEURL=${REG_CACHE_UPSTREAM} ${proxy_args[*]:-} -v ${CACHE_DATA_DIR}:/var/lib/registry --name registry-cache $REGISTRY_IMAGE"
  if ! docker run -d --restart=always -p "${port}:5000" \
      -e "REGISTRY_PROXY_REMOTEURL=${REG_CACHE_UPSTREAM}" \
      ${proxy_args[@]+"${proxy_args[@]}"} \
      -v "$CACHE_DATA_DIR:/var/lib/registry" \
      --name registry-cache "$REGISTRY_IMAGE"; then
    err "registry-cache 容器启动失败，看 docker logs registry-cache"; exit 1
  fi
  if wait_registry "http://127.0.0.1:${port}/v2/"; then
    ok "缓存实例已就绪: http://127.0.0.1:${port} （上游 ${REG_CACHE_UPSTREAM}，数据目录 ${CACHE_DATA_DIR}）"
  else
    warn "容器已启动但 /v2/ 暂未响应（10s 内），稍后用 test 子命令复查"
  fi
  echo ""
  local host_ip
  host_ip="$(detect_ip)"
  echo "接下来（本机 IP 探测为 ${host_ip}，多网卡请自行确认）："
  echo "  1. 各组机器执行: sudo bash setup-registry-client.sh <私服host:port> --mirror ${host_ip}:${port}"
  echo "     （registry-mirrors 只对 docker.io 生效；gcr.io/quay.io 等不缓存）"
  echo "  2. 缓存实例只能拉不能推，私有镜像请推 host 实例"
  echo "  3. 别忘了防火墙放行 ${port}/tcp"
}

# ============================================================
# harbor: 离线安装包部署 Harbor —— UI/权限/垃圾回收
# ============================================================
deploy_harbor() {
  local pkg="${1:-}"
  check_docker
  if ! docker compose version >/dev/null 2>&1; then
    err "未找到 docker compose 插件（Harbor 安装器依赖），先装 docker-compose-plugin。"; exit 1
  fi
  if [ -z "$pkg" ]; then
    pkg="$(ls -t harbor-offline-installer-*.tgz 2>/dev/null | head -1 || true)"
  fi
  if [ -z "$pkg" ] || [ ! -f "$pkg" ]; then
    err "未找到 Harbor 离线安装包 harbor-offline-installer-*.tgz"
    err "请从 goharbor.io releases 下载后传入，或将包放到当前目录再重跑。"; exit 1
  fi
  ok "使用安装包: $pkg"

  local workdir="harbor-installer"
  rm -rf "$workdir"; mkdir -p "$workdir"
  tar -xzf "$pkg" -C "$workdir" || { err "安装包解压失败"; exit 1; }
  [ -f "$workdir/harbor/install.sh" ] || { err "解压后未见 harbor/install.sh，安装包不完整？"; exit 1; }

  local admin_pw
  admin_pw="${HARBOR_ADMIN_PASSWORD:-$(gen_random)}"
  local db_pw
  db_pw="$(gen_random)"

  if [ -f "$workdir/harbor/harbor.yml" ]; then
    warn "harbor.yml 已存在（可能是上次的配置），沿用不覆盖；如需重配请删除后重跑"
  else
    cat > "$workdir/harbor/harbor.yml" <<EOF
# 由 setup-registry.sh v${VERSION} 生成的最小配置（http 直连，内网够用）
hostname: ${HARBOR_HOST}
http:
  port: ${HARBOR_HTTP_PORT}
harbor_admin_password: ${admin_pw}
database:
  password: ${db_pw}
data_volume: ${HARBOR_DATA_DIR}
EOF
    ok "已生成 harbor.yml: hostname=${HARBOR_HOST} http端口=${HARBOR_HTTP_PORT} 数据目录=${HARBOR_DATA_DIR}"
    warn "admin 初始密码: ${admin_pw}   （首次登录后请修改；写在了 harbor.yml 里）"
  fi

  cd "$workdir/harbor" || { err "进入安装目录失败"; exit 1; }
  # --with-trivy 需要额外拉镜像，内网首次装不带上；要扫描功能后续单独处理
  if ./install.sh; then
    ok "Harbor 安装完成: http://${HARBOR_HOST}:${HARBOR_HTTP_PORT}"
  else
    err "install.sh 失败，看上方输出与 ${workdir}/harbor/common/logs"; cd - >/dev/null || true; exit 1
  fi
  cd - >/dev/null || return 1

  echo ""
  echo "接下来："
  echo "  1. 各组机器执行: sudo bash setup-registry-client.sh ${HARBOR_HOST}:${HARBOR_HTTP_PORT}"
  echo "  2. docker login ${HARBOR_HOST}:${HARBOR_HTTP_PORT} （admin / 上面的初始密码）"
  echo "  3. 推镜像: ./import-images.sh harbor submissions ${HARBOR_HOST}:${HARBOR_HTTP_PORT}/<项目名>"
  echo "  4. 如果 ${HARBOR_HOST} 不是真实域名，在每台机器的 /etc/hosts 里加一条解析"
  echo "  5. 想换 https：自行签发证书后改 harbor.yml 的 https 段，./install.sh 重跑"
}

# ============================================================
# show / test / remove
# ============================================================
list_catalog() {
  local url="$1"
  curl --noproxy '*' -s --max-time 5 "${url}/v2/_catalog" 2>/dev/null || true
}

do_show() {
  echo "=== 私服容器状态 ==="
  docker ps -a --filter "name=registry" --filter "name=harbor" \
    --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}' 2>/dev/null || true
  echo ""
  echo "=== 数据目录占用 ==="
  local d
  for d in "$REGISTRY_DATA_DIR" "$CACHE_DATA_DIR" "$HARBOR_DATA_DIR"; do
    if [ -d "$d" ]; then
      echo "  $(du -sh "$d" 2>/dev/null | cut -f1)  $d"
    else
      echo "  (未创建)  $d"
    fi
  done
  echo ""
  echo "=== host 实例镜像目录（http://127.0.0.1:${REGISTRY_PORT}） ==="
  local catalog
  catalog="$(list_catalog "http://127.0.0.1:${REGISTRY_PORT}")"
  if echo "$catalog" | grep -q '"repositories"'; then
    # 用 tr 剥 JSON 标点（GNU sed 对括号表达式里的 \{ 会报 Invalid content of \{\}）
    echo "$catalog" | tr ',' '\n' | tr -d '[]{}"' | sed -E 's/^repositories://' | grep -v '^[[:space:]]*$' | sed 's/^/  /'
  else
    echo "  (目录为空或实例未启动)"
  fi
}

do_test() {
  local addr="${1:-127.0.0.1:${REGISTRY_PORT}}"
  echo "== 1/2  /v2/ 基础接口"
  code="$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 5 "http://${addr}/v2/" 2>/dev/null || true)"
  case "$code" in
    200) ok "  /v2/ 正常 (HTTP 200)" ;;
    401) ok "  /v2/ 响应但要求认证 (HTTP 401，Harbor 未登录属正常)" ;;
    "")  err "  ${addr} 无响应（实例没起？防火墙？地址写错？）"; exit 1 ;;
    *)   warn "  /v2/ 返回 HTTP ${code}（异常，但端口通了）" ;;
  esac
  echo "== 2/2  /v2/_catalog 镜像目录"
  local catalog
  catalog="$(list_catalog "http://${addr}")"
  if echo "$catalog" | grep -q '"repositories"'; then
    local n
    n="$(echo "$catalog" | grep -o '"' | wc -l)"
    ok "  目录可读（当前约 $((n / 4)) 个仓库）"
  else
    warn "  目录为空或需要认证（Harbor 登录后再看）"
  fi
}

do_remove() {
  local what="${1:-}"
  case "$what" in
    host)  remove_container "registry" "$REGISTRY_DATA_DIR" ;;
    cache) remove_container "registry-cache" "$CACHE_DATA_DIR" ;;
    harbor)
      warn "Harbor 用 compose 编排（含多个容器），请在安装目录执行: docker compose down"
      warn "数据在 ${HARBOR_DATA_DIR}，down 不删数据；彻底清除需自行删除该目录"
      ;;
    "")    err "用法: ./setup-registry.sh remove host|cache|harbor"; exit 1 ;;
    *)     err "未知实例: $what（可选 host / cache / harbor）"; exit 1 ;;
  esac
}

remove_container() {
  local name="$1" data_dir="$2"
  check_docker
  if docker ps -a --format '{{.Names}}' | grep -qx "$name"; then
    docker rm -f "$name" >/dev/null && ok "已停止并删除容器 $name"
  else
    warn "容器 $name 不存在，跳过"
  fi
  if [ -d "$data_dir" ]; then
    warn "数据目录保留: $data_dir（确认不要了再手动删）"
  fi
}

info_run() { echo "${YELLOW}\$ ${1}${NC}" >&2; }

usage() {
  echo "setup-registry.sh $VERSION"
  cat <<'EOF'
用法: ./setup-registry.sh <子命令> [参数]

  host [端口]        部署 registry 托管实例（默认端口 5000，可 push）
  cache [端口]       部署 registry 代理缓存实例（默认端口 5001，只读缓存 docker.io）
  harbor [安装包]    用离线安装包部署 Harbor（需 harbor-offline-installer-*.tgz）
  show               查看实例状态、镜像目录、磁盘占用
  test [地址]        私服连通性自检（默认 127.0.0.1:5000）
  remove <实例>      停止并删除实例（host|cache|harbor，数据目录保留）

环境变量可覆盖默认值: REGISTRY_IMAGE(默认 registry:3.1.4) REGISTRY_PORT
  CACHE_PORT REGISTRY_DATA_DIR CACHE_DATA_DIR REG_CACHE_UPSTREAM
  HARBOR_DATA_DIR HARBOR_HOST HARBOR_HTTP_PORT HARBOR_ADMIN_PASSWORD
EOF
}

main() {
  local action="${1:-help}"
  case "$action" in
    host)   shift; deploy_host "$@" ;;
    cache)  shift; deploy_cache "$@" ;;
    harbor) shift; deploy_harbor "$@" ;;
    show)   do_show ;;
    test)   shift; do_test "$@" ;;
    remove) shift; do_remove "$@" ;;
    --version|-v) echo "setup-registry.sh $VERSION" ;;
    --help|-h|help|"") usage ;;
    *)      usage; err "未知子命令: $action"; exit 1 ;;
  esac
}

# 只在直接执行时跑主流程（被 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
