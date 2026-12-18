#!/usr/bin/env bash
# ============================================================
# setup-proxy.sh —— 客户端接入 3proxy 的配置工具 + 使用说明
#
# 代理服务器: 192.168.40.198（3proxy，用户 "puser"）
#   HTTP   代理: http://puser:<密码>@192.168.40.198:8888
#   SOCKS5 代理: socks5h://puser:<密码>@192.168.40.198:1080
#   ACL        : 用户 "puser"，来源限 192.168.40.0/24
#
# 关键环境事实: 本内网没有直接的出网能力，每类工具必须各自配置代理，
# 没有一个全局开关:
#
#   工具                  | 代理配置在哪
#   ----------------------+-------------------------------------------
#   apt / apt-get         | /etc/apt/apt.conf.d/95proxy
#   curl / wget / git     | 环境变量 http_proxy / https_proxy，写入
#   等环境变量类工具       | /etc/environment（PAM 级），sudo 也生效——
#                         | 普通 export 在 sudo 下会被丢弃
#   docker 守护进程        | /etc/systemd/system/docker.service.d/proxy.conf
#                         | （覆盖 docker pull/push；不含 docker CLI）
#
# 本脚本固化了踩过的坑:
#   * `sudo 命令` 会丢弃 export 的环境变量（env_reset）——必须用
#     /etc/environment、`sudo VAR=... 命令` 或 `curl -x ...`
#   * no_proxy 大多数工具不支持 CIDR（192.168.40.0/24 写法无效），要写具体主机名/IP
#   * 本网络里 curl/wget 必须带 --connect-timeout/--max-time:
#     直连出去的包没有 RST，会卡好几分钟
#
# 用法:
#   sudo bash setup-proxy.sh [apply|docker|show|test|remove|help]
#
#   apply   (默认) 配置 apt 代理 + 全局环境变量
#   docker            额外配置 docker 守护进程代理并重启 docker
#   show              打印当前代理配置（密码自动打码）
#   test              走代理的端到端连通性测试
#   remove            撤销本脚本写过的所有配置
#
# 注意: /etc/environment 重新登录后生效；apt 立即生效。
# ============================================================
set -Eeuo pipefail

VERSION="1.1"

# 调试模式: sudo DEBUG=1 bash setup-proxy.sh <action> 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

# ---------- 代理服务器参数（服务器变更时只改这里） ----------
PROXY_HOST="192.168.40.198"
HTTP_PORT="8888"
PROXY_USER="puser"
PROXY_PASS_ENC="Password123%21"   # URL 编码: 密码里的 '!' 必须写成 %21
NO_PROXY_LIST="localhost,127.0.0.1,::1"   # 不用 CIDR（大多数工具不认）

PROXY_URL="http://${PROXY_USER}:${PROXY_PASS_ENC}@${PROXY_HOST}:${HTTP_PORT}"

APT_CONF="/etc/apt/apt.conf.d/95proxy"
ENV_FILE="/etc/environment"
DOCKER_CONF="/etc/systemd/system/docker.service.d/proxy.conf"
TS=$(date +%Y%m%d-%H%M%S)
BACKUP_DIR="/var/backups/proxy-config/$TS"

die() {
    echo "[ERROR] $*" >&2
    exit 1
}

on_error() {
    local rc=$1 cmd=$2 line=$3
    echo "" >&2
    echo "[ERROR] setup-proxy.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    [ -d "$BACKUP_DIR" ] && echo "Previous configs backed up at: $BACKUP_DIR" >&2
    echo "        debug: sudo DEBUG=1 bash $0 <action>   (full trace)" >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"
}

# 帮助信息：保持英文输出（服务器终端中文乱码问题）
usage() {
    echo "setup-proxy.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash setup-proxy.sh [apply|docker|show|test|remove|help]

  apply   (default) configure apt proxy + global env (/etc/environment)
  docker            also configure docker daemon proxy and restart docker
  show              print current proxy configuration (passwords masked)
  test              end-to-end connectivity test through the proxy
  remove            undo everything this script wrote

Note: /etc/environment takes effect after re-login; apt applies at once.
EOF
}

# ---------- apply: apt + 全局环境变量 ----------
do_apply() {
    need_root "$@"
    mkdir -p "$BACKUP_DIR"
    for f in "$APT_CONF" "$ENV_FILE" "$DOCKER_CONF"; do
        [ -e "$f" ] && cp -a "$f" "$BACKUP_DIR/" || true
    done
    echo "Backed up existing config -> $BACKUP_DIR"

    # 1. apt：以 root 运行的 apt-get 立即生效
    # 精简/最小化系统可能没有 apt.conf.d 目录，写之前先建，避免 cat 重定向失败
    mkdir -p "$(dirname "$APT_CONF")"
    cat > "$APT_CONF" <<EOF
Acquire::http::Proxy "${PROXY_URL}";
Acquire::https::Proxy "${PROXY_URL}";
EOF
    chmod 644 "$APT_CONF"
    echo "[ok] apt proxy    -> $APT_CONF (effective now)"

    # 2. 全局环境变量，覆盖 curl/wget/git 以及所有 sudo 命令。
    #    先清掉旧的代理行，保证重复运行幂等
    touch "$ENV_FILE"
    sed -E -i '/^(http_proxy|https_proxy|HTTP_PROXY|HTTPS_PROXY|no_proxy|NO_PROXY|all_proxy|ALL_PROXY)=/d' "$ENV_FILE"
    {
        echo "http_proxy=\"${PROXY_URL}\""
        echo "https_proxy=\"${PROXY_URL}\""
        echo "no_proxy=\"${NO_PROXY_LIST}\""
    } >> "$ENV_FILE"
    chmod 644 "$ENV_FILE"
    echo "[ok] env  proxy   -> $ENV_FILE (re-login to take effect)"

    echo ""
    echo "Verify now:      bash setup-proxy.sh test"
    echo "Docker daemon:   sudo bash setup-proxy.sh docker  (separate step!)"
    echo "NOTE: these files contain proxy credentials in plain text;"
    echo "      tighten permissions if this machine is multi-user."
}

# ---------- docker: 守护进程级代理 ----------
do_docker() {
    need_root "$@"
    if ! command -v docker >/dev/null 2>&1; then
        echo "docker is not installed yet; run this again after installing it"
        exit 0
    fi
    mkdir -p "$(dirname "$DOCKER_CONF")"
    cat > "$DOCKER_CONF" <<EOF
[Service]
Environment="HTTP_PROXY=${PROXY_URL}"
Environment="HTTPS_PROXY=${PROXY_URL}"
Environment="NO_PROXY=${NO_PROXY_LIST}"
EOF
    chmod 644 "$DOCKER_CONF"
    systemctl daemon-reload
    systemctl restart docker
    sleep 2
    echo "[ok] docker daemon proxy -> $DOCKER_CONF"
    echo ""
    echo "Verify (should list the proxy):"
    docker info 2>/dev/null | grep -i proxy || echo "(proxy not visible in docker info - check: systemctl status docker)"
}

# ---------- show: 当前配置状态（密码统一打码） ----------
mask_pw() {
    # 只保留 userinfo 的用户名部分，密码替换为 ***
    sed -E 's#(://[^:/@]+):([^@]*)@#\1:***@#g'
}

do_show() {
    echo "=== Proxy server (constants in this script) ==="
    echo "  HTTP   : $(printf '%s' "$PROXY_URL" | mask_pw)"
    echo "  SOCKS5 : socks5h://${PROXY_USER}:***@${PROXY_HOST}:1080"
    echo ""
    echo "=== $APT_CONF ==="
    if [ -f "$APT_CONF" ]; then mask_pw < "$APT_CONF"; else echo "  (not configured)"; fi
    echo ""
    echo "=== proxy lines in $ENV_FILE ==="
    if [ -f "$ENV_FILE" ] && grep -Eq '^(http_proxy|https_proxy|no_proxy|all_proxy)' "$ENV_FILE"; then
        grep -E '^(http_proxy|https_proxy|no_proxy|all_proxy|HTTP_PROXY|HTTPS_PROXY)' "$ENV_FILE" | mask_pw
    else
        echo "  (not configured)"
    fi
    echo ""
    echo "=== $DOCKER_CONF ==="
    if [ -f "$DOCKER_CONF" ]; then cat "$DOCKER_CONF"; else echo "  (not configured)"; fi
    echo ""
    echo "=== live check: sudo env | grep -i proxy ==="
    sudo -n env 2>/dev/null | grep -i proxy || echo "  (empty in sudo session -> /etc/environment not applied yet? re-login)"
}

# ---------- test: 端到端测试 ----------
do_test() {
    echo "== 1/2  TCP reachability of proxy port ${PROXY_HOST}:${HTTP_PORT}"
    if timeout 5 bash -c "exec 3<>/dev/tcp/${PROXY_HOST}/${HTTP_PORT}" 2>/dev/null; then
        echo "  [ok] port is open"
    else
        die "  [FAIL] port unreachable (3proxy down? firewall? wrong port?)"
    fi

    echo "== 2/2  real HTTPS fetch through the proxy (mirrors.aliyun.com, 20s cap)"
    code=$(curl --connect-timeout 5 --max-time 20 -x "$PROXY_URL" \
        -s -o /dev/null -w '%{http_code}' "https://mirrors.aliyun.com/ubuntu/" 2>/dev/null || true)
    case "$code" in
        200|301) echo "  [ok] internet through proxy works (HTTP $code)" ;;
        "")      die "  [FAIL] no response through proxy (password wrong? ACL denies? 3proxy upstream broken?)"
        ;;
        *)       echo "  [warn] got HTTP $code (unusual but the proxy chain works)" ;;
    esac

    echo ""
    echo "apt check: $(apt-config dump 2>/dev/null | grep -c 'Acquire::.*Proxy' || true) proxy entries in apt config"
    echo "All good. For curl/wget in scripts remember: --connect-timeout / --max-time."
}

# ---------- remove: 撤销 ----------
do_remove() {
    need_root "$@"
    if [ -f "$APT_CONF" ]; then rm -f "$APT_CONF"; echo "[ok] removed $APT_CONF"; fi
    if [ -f "$ENV_FILE" ]; then
        sed -E -i '/^(http_proxy|https_proxy|HTTP_PROXY|HTTPS_PROXY|no_proxy|NO_PROXY|all_proxy|ALL_PROXY)=/d' "$ENV_FILE"
        echo "[ok] purged proxy lines from $ENV_FILE"
    fi
    if [ -f "$DOCKER_CONF" ]; then
        rm -f "$DOCKER_CONF"
        systemctl daemon-reload
        if command -v docker >/dev/null 2>&1; then systemctl restart docker; fi
        echo "[ok] removed $DOCKER_CONF (docker restarted)"
    fi
    echo ""
    echo "Re-login to clear proxy vars from your current session."
}

# ---------- 主流程 ----------
main() {
    local action="${1:-apply}"
    case "$action" in
        apply)  do_apply "$@" ;;
        docker) do_docker "$@" ;;
        show)   do_show ;;
        test)   do_test ;;
        remove) do_remove "$@" ;;
        help|-h|--help) usage ;;
        *)      usage; die "unknown action: $action" ;;
    esac
}

main "$@"
