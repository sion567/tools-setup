#!/bin/bash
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
