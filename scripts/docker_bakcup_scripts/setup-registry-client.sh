#!/bin/bash
# 防呆：用 sh 调用时（Ubuntu 的 sh 是 dash，不支持数组/shopt 等）自动改用 bash 重跑
if [ -z "${BASH_VERSION:-}" ]; then
  exec bash "$0" "$@"
fi
# ============================================================
# Docker 客户端接入私服配置工具 —— 在各组机器上运行
# 版本: v1.1.0
# 修复说明(v1.1.0):
#   - 新增 probe 子命令：探测本机可用的私服地址（NAT 虚拟机场景默认网关
#     即宿主机，逐个候选试 /v2/），通过后看 _catalog 有货没货、5001 缓存
#     是否在跑，并直接打印下一步的 setup-registry-client.sh 命令
#   - probe 的 curl 全部加 --noproxy '*'：机器配了 http_proxy 时内网地址
#     走代理必 502（no_proxy 的 CIDR 大多数 curl 不认）
# 用途: 自动把私服地址写进 /etc/docker/daemon.json（insecure-registries，
#       可选 registry-mirrors），已有配置做合并不覆盖，改完提示重启 docker
#
#   sudo bash setup-registry-client.sh <私服地址...> [选项]
#   sudo bash setup-registry-client.sh probe [端口] [直连地址]
#   sudo bash setup-registry-client.sh show
#   sudo bash setup-registry-client.sh remove <地址...>
#
#   地址: host:port，如 registry.internal:5000、192.168.40.9:5000
#         （非 443 端口必须写明端口；Harbor 走 80 就写 host:80）
#   probe: 不需要 root；候选 = 默认网关（NAT 场景即宿主机）+ 直连地址
#          （桥接场景填 91 的内网 IP），逐个测 http://地址:端口/v2/
#   选项:
#     --mirror <地址>   额外把地址写入 registry-mirrors（缓存实例用，
#                       只对 docker.io 生效，gcr.io 等不缓存）
#     --restart         写完配置自动重启 docker（会打断运行中的容器，
#                       默认不重启，只提示手动执行）
#
# 配套: 服务端部署见 setup-registry.sh；推镜像用 push-images.sh / import.sh
# ============================================================
set -uo pipefail
VERSION="v1.1.0"

DAEMON_JSON="/etc/docker/daemon.json"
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
  [ "$(id -u)" -eq 0 ] || die "需要 root 权限（daemon.json 在 /etc/docker 下）: sudo bash setup-registry-client.sh <私服地址...>"
}

have_docker() { command -v docker >/dev/null 2>&1; }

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
# 参数: <daemon.json路径> <key> <动作add|remove> <逗号分隔的值列表>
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
if op == 'add':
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

restart_docker() {
  if ! have_docker; then
    warn "未安装 docker，配置已写好，装完 docker 自动生效"
    return
  fi
  if command -v systemctl >/dev/null 2>&1; then
    systemctl restart docker
  else
    service docker restart
  fi
  ok "docker 已重启，配置生效"
  sleep 2
  docker info >/dev/null 2>&1 || warn "docker 重启后 daemon 异常，检查: systemctl status docker / journalctl -u docker"
}

apply_config() {
  local insecure_csv="$1" mirrors_csv="$2" do_restart="$3"
  need_root "$@"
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
    if ! merge_daemon_json "$DAEMON_JSON" "registry-mirrors" "add" "$mirrors_csv"; then
      err "registry-mirrors 写入失败（见上方提示），未完成配置"; exit 1
    fi
    ok "registry-mirrors 已更新: $(echo "$mirrors_csv" | tr ',' ' ')"
  fi

  if ! validate_json "$DAEMON_JSON"; then
    err "daemon.json 写入后不是合法 JSON！立即恢复备份: cp $BACKUP_DIR/daemon.json $DAEMON_JSON"
    exit 1
  fi
  chmod 644 "$DAEMON_JSON"

  if [ "$do_restart" = "1" ]; then
    restart_docker
  else
    warn "配置已写入，需重启 docker 才生效（会重启运行中的容器）:"
    echo "  sudo systemctl restart docker     # 或重跑本脚本加 --restart"
  fi
}

do_show() {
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
}

do_remove() {
  local do_restart="$1"; shift
  local hosts="$1" mirrors="$2"
  need_root "remove"
  [ -n "$hosts$mirrors" ] || die "remove 需要至少一个地址参数"
  if [ -f "$DAEMON_JSON" ]; then
    mkdir -p "$BACKUP_DIR"
    cp -a "$DAEMON_JSON" "$BACKUP_DIR/"
    ok "原配置已备份: $BACKUP_DIR/daemon.json"
    [ -n "$hosts" ]   && merge_daemon_json "$DAEMON_JSON" "insecure-registries" "remove" "$hosts"
    [ -n "$mirrors" ] && merge_daemon_json "$DAEMON_JSON" "registry-mirrors" "remove" "$mirrors"
    validate_json "$DAEMON_JSON" || { err "daemon.json 损坏，恢复: cp $BACKUP_DIR/daemon.json $DAEMON_JSON"; exit 1; }
    ok "已移除指定地址"
  else
    warn "$DAEMON_JSON 不存在，无需移除"
  fi
  if [ "$do_restart" = "1" ]; then
    restart_docker
  else
    warn "如需立即生效: sudo systemctl restart docker"
  fi
}

usage() {
  echo "setup-registry-client.sh $VERSION"
  cat <<'EOF'
用法: sudo bash setup-registry-client.sh <私服地址...> [--mirror <缓存地址>] [--restart]
      sudo bash setup-registry-client.sh probe [端口] [直连地址]
      sudo bash setup-registry-client.sh show
      sudo bash setup-registry-client.sh remove <地址...> [--restart]

  地址: host:port（非 443 端口必须写明端口，如 registry.internal:5000）
  probe            探测可用私服地址（不需要 root）：候选 = 默认网关（NAT 场景
                   即宿主机）+ 直连地址（桥接场景填 91 的内网 IP），
                   命中后看仓库存货与 5001 缓存，打印下一步命令
  --mirror <地址>  写入 registry-mirrors（缓存实例；只对 docker.io 生效）
  --restart        写完自动重启 docker（会打断运行中的容器，默认只提示）
  show             查看当前 daemon.json 与 docker info 生效情况
  remove           从 daemon.json 移除指定地址（带 --mirror 前缀的归 mirrors）

示例:
  sudo bash setup-registry-client.sh 192.168.40.9:5000            # 只接托管私服
  sudo bash setup-registry-client.sh 192.168.40.9:5000 --mirror 192.168.40.9:5001 --restart
  bash setup-registry-client.sh probe                              # NAT 虚拟机里先探测
  bash setup-registry-client.sh probe 5000 192.168.40.91           # 桥接：补直连地址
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
      --mirror)
        [ $# -gt 0 ] || die "--mirror 后面要跟地址"
        # remove 模式下 --mirror 指定的是要从 registry-mirrors 里删的地址
        if [ "$want_remove" = "1" ]; then
          remove_mirrors+=("$(normalize_mirror "$1")")
        else
          mirrors+=("$(normalize_mirror "$1")")
        fi
        shift ;;
      show) want_show=1 ;;
      remove) want_remove=1 ;;
      probe) want_probe=1 ;;
      *)
        if [ "$want_remove" = "1" ]; then
          remove_hosts+=("$(strip_scheme "$a")")
        else
          addrs+=("$(strip_scheme "$a")")
        fi ;;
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

  [ "${#addrs[@]}" -gt 0 ] || { usage; die "至少要给一个私服地址，如 192.168.40.9:5000"; }
  check_addr "${addrs[@]}"

  local insecure_csv mirrors_csv=""
  insecure_csv="$(IFS=,; echo "${addrs[*]}")"
  [ "${#mirrors[@]}" -gt 0 ] && mirrors_csv="$(IFS=,; echo "${mirrors[*]}")"

  apply_config "$insecure_csv" "$mirrors_csv" "$do_restart"

  echo ""
  echo "验证: sudo bash setup-registry-client.sh show"
  echo "拉取: docker pull $(echo "${addrs[0]}")/redis:7-alpine   # 私服里的镜像"
}

# 子命令处理函数单独起名，避免与 flag 变量/子命令字面量混淆
cmd_show() { do_show; }
cmd_remove() { do_remove "$@"; }

# 只在直接执行时跑主流程（被 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
