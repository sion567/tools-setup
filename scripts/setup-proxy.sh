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
#   apt / apt-get         | /etc/apt/apt.conf.d/95proxy（deb 系）
#   dnf / yum             | /etc/dnf/dnf.conf 的 proxy=（rhel 系）
#   curl / wget / git     | 环境变量 http_proxy / https_proxy，写入
#   等环境变量类工具       | /etc/environment（PAM 级），sudo 也生效——
#                         | 普通 export 在 sudo 下会被丢弃
#   docker 守护进程        | /etc/systemd/system/docker.service.d/proxy.conf
#                         | （由本脚本 docker 动作引用 /etc/environment 并重启 docker，
#                         |   覆盖 docker pull/push；不含 docker CLI；按需显式执行）
#   containerd（CRI 拉镜像）| /etc/systemd/system/containerd.service.d/proxy.conf
#                         | （由本脚本 containerd 动作按 /etc/environment 显式写入，
#                         |   只连内网私服的机器可不配；kubeadm init 拉镜像走它）
#
# 本脚本固化了踩过的坑:
#   * `sudo 命令` 会丢弃 export 的环境变量（env_reset）——必须用
#     /etc/environment、`sudo VAR=... 命令` 或 `curl -x ...`
#   * no_proxy 大多数工具不支持 CIDR（192.168.40.0/24 写法无效），要写具体主机名/IP
#   * 本网络里 curl/wget 必须带 --connect-timeout/--max-time:
#     直连出去的包没有 RST，会卡好几分钟
#
# 用法:
#   sudo bash setup-proxy.sh [apply|docker|containerd|show|test|remove|help]
#
#   apply   (默认) 只配置 apt/dnf 代理 + 全局环境变量（拿包/脚本下载，不碰容器）
#   docker            配置 docker 守护进程代理并重启 docker（按需显式执行）
#   containerd        配置 containerd 守护进程代理并重启 containerd（按需显式执行）
#   show              打印当前代理配置（密码自动打码）
#   test              走代理的端到端连通性测试
#   remove            撤销本脚本写过的所有配置
#
# 修订: 1.4.1 —— containerd 动作与 docker 对称：未先跑 apply（/etc/environment
#   没有代理）时同样打印 [warn]，避免 drop-in 静默不生效
#
# 注意: /etc/environment 重新登录后生效；apt 立即生效。
# ============================================================
set -Eeuo pipefail

VERSION="1.4.1"

# 调试模式: sudo DEBUG=1 bash setup-proxy.sh <action> 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

# ---------- 代理服务器参数（服务器变更时只改这里） ----------
PROXY_HOST="192.168.40.198"
HTTP_PORT="8888"
SOCKS_PORT="1080"
PROXY_USER="puser"
PROXY_PASS_ENC="Password123%21"   # URL 编码: 密码里的 '!' 必须写成 %21
PROXY_URL="http://${PROXY_USER}:${PROXY_PASS_ENC}@${PROXY_HOST}:${HTTP_PORT}"
SOCKS_URL="socks5h://${PROXY_USER}:${PROXY_PASS_ENC}@${PROXY_HOST}:${SOCKS_PORT}"

# NO_PROXY 豁免：本地 + 全部 RFC1918 内网段 + 集群域名后缀。
# 内网地址走外网代理必然失败（代理路由不回内网），且会劫持 kubectl/kubeadm
# 到 apiserver 的连接（kubeadm 的 HTTPProxyCIDR 警告就是这件事）。
# CIDR 写法：Go 系工具（kubeadm/kubelet/kubectl/containerd）与新版 curl 支持；
# 不支持的老工具会忽略该条目，退回原有行为。
NO_PROXY_LIST="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"

APT_CONF="/etc/apt/apt.conf.d/95proxy"
DNF_CONF="/etc/dnf/dnf.conf"
ENV_FILE="/etc/environment"
DOCKER_CONF="/etc/systemd/system/docker.service.d/proxy.conf"
CONTAINERD_CONF="/etc/systemd/system/containerd.service.d/proxy.conf"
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
Usage: sudo bash setup-proxy.sh [apply|docker|containerd|show|test|remove|help]

  apply   (default) configure package-manager proxy (apt on deb / dnf on rhel)
                    + global env (/etc/environment) ONLY; no daemon drop-ins
  docker            configure docker daemon proxy and restart docker (explicit opt-in)
  containerd        configure containerd daemon proxy and restart containerd (explicit opt-in)
  show              print current proxy configuration (passwords masked)
  test              end-to-end connectivity test through the proxy
  remove            undo everything this script wrote

Note: /etc/environment takes effect after re-login; apt/dnf apply at once.
EOF
}

# ---------- apply: 包管理器代理（apt/dnf 按家族自适应）+ 全局环境变量 ----------
# 只负责「能上网拿包」：不预埋任何容器守护进程 drop-in——只连内网私服、不需要容器出网的
# 机器不该被隐式开代理；需要 docker/containerd 出网时显式跑对应动作。
do_apply() {
    need_root "$@"
    mkdir -p "$BACKUP_DIR"
    for f in "$APT_CONF" "$DNF_CONF" "$ENV_FILE"; do
        [ -e "$f" ] && cp -a "$f" "$BACKUP_DIR/" || true
    done
    echo "Backed up existing config -> $BACKUP_DIR"

    # 1a. apt（deb 系）：以 root 运行的 apt-get 立即生效
    # 精简/最小化系统可能没有 apt.conf.d 目录，写之前先建，避免 cat 重定向失败
    if command -v apt-get >/dev/null 2>&1; then
        mkdir -p "$(dirname "$APT_CONF")"
        cat > "$APT_CONF" <<EOF
Acquire::http::Proxy "${PROXY_URL}";
Acquire::https::Proxy "${PROXY_URL}";
EOF
        chmod 644 "$APT_CONF"
        echo "[ok] apt proxy    -> $APT_CONF (effective now)"
    else
        echo "[skip] apt proxy  -> not a deb system"
    fi

    # 1b. dnf/yum（rhel 系）：裸 dnf 命令、dnf 定时任务都要走代理
    # 幂等：先删旧 proxy= 行，再紧跟 [main] 段头插入；无 [main] 则补段头
    if command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
        mkdir -p "$(dirname "$DNF_CONF")"
        [ -f "$DNF_CONF" ] || echo "[main]" > "$DNF_CONF"
        grep -q '^[ \t]*\[main\]' "$DNF_CONF" || sed -i '1i [main]' "$DNF_CONF"
        sed -i '/^[ \t]*proxy[ \t]*=/d' "$DNF_CONF"
        sed -i '/^[ \t]*\[main\]/a proxy='"${PROXY_URL}" "$DNF_CONF"
        echo "[ok] dnf proxy    -> $DNF_CONF (effective now)"
    else
        echo "[skip] dnf proxy  -> not a dnf system"
    fi

    # 2. 全局环境变量，覆盖 curl/wget/git 以及所有 sudo 命令。
    #    先清掉旧的代理行，保证重复运行幂等
    touch "$ENV_FILE"
    sed -E -i '/^(http_proxy|https_proxy|HTTP_PROXY|HTTPS_PROXY|no_proxy|NO_PROXY|all_proxy|ALL_PROXY)=/d' "$ENV_FILE"
    {
        echo "http_proxy=\"${PROXY_URL}\""
        echo "https_proxy=\"${PROXY_URL}\""
        # all_proxy/ALL_PROXY 供 curl/git 等识别 SOCKS5；apt/dnf/docker/containerd 不会用它
        #（那些仍走 HTTP 代理配置）；SOCKS_PORT=0 时跳过，便于显式关闭 SOCKS。
        if [ "${SOCKS_PORT:-0}" != "0" ]; then
            echo "all_proxy=\"${SOCKS_URL}\""
            echo "ALL_PROXY=\"${SOCKS_URL}\""
        fi
        echo "no_proxy=\"${NO_PROXY_LIST}\""
    } >> "$ENV_FILE"
    chmod 644 "$ENV_FILE"
    echo "[ok] env  proxy   -> $ENV_FILE (re-login to take effect)"

    echo ""
    echo "Verify now:      bash setup-proxy.sh test"
    echo "Docker daemon:   sudo bash setup-proxy.sh docker      (only if dockerd needs outbound net)"
    echo "containerd:      sudo bash setup-proxy.sh containerd  (only if CRI needs outbound net)"
    echo "NOTE: these files contain proxy credentials in plain text;"
    echo "      tighten permissions if this machine is multi-user."
}

# ---------- docker: 守护进程级代理（与 containerd 对称，按需显式执行） ----------
do_docker() {
    need_root "$@"
    if ! command -v docker >/dev/null 2>&1; then
        echo "docker is not installed yet; run this again after installing it"
        exit 0
    fi
    if [ ! -f "$ENV_FILE" ] || ! grep -Eq '^(http_proxy|https_proxy)=' "$ENV_FILE"; then
        echo "[warn] $ENV_FILE has no proxy config yet; run 'sudo bash $0 apply' first (otherwise dockerd will not pick up the proxy)"
    fi
    mkdir -p "$(dirname "$DOCKER_CONF")"
    # 与 containerd 一样用 EnvironmentFile 引用 /etc/environment：
    # 避免 systemd 对代理密码里 %21 的 specifier 展开（Environment= 会展开 %）
    cat > "$DOCKER_CONF" <<EOF
[Service]
EnvironmentFile=-/etc/environment
EOF
    chmod 644 "$DOCKER_CONF"
    systemctl daemon-reload
    systemctl restart docker
    sleep 2
    echo "[ok] docker daemon proxy -> $DOCKER_CONF"
    echo ""
    echo "Verify (should list the proxy):"
    docker info 2>/dev/null | grep -i proxy || echo "(proxy not visible in docker info - check: systemctl status docker / $ENV_FILE)"
}

# ---------- containerd: CRI 守护进程代理（与 docker 动作对称，显式按需执行） ----------
do_containerd() {
    need_root "$@"
    if ! command -v containerd >/dev/null 2>&1; then
        echo "containerd is not installed yet; run this again after installing it"
        exit 0
    fi
    # 与 do_docker 对称：drop-in 是 EnvironmentFile 引用 /etc/environment，
    # 没先跑 apply 时 containerd 拿不到代理，只会静默失效，必须提前点破
    if [ ! -f "$ENV_FILE" ] || ! grep -Eq '^(http_proxy|https_proxy)=' "$ENV_FILE"; then
        echo "[warn] $ENV_FILE has no proxy config yet; run 'sudo bash $0 apply' first (otherwise containerd will not pick up the proxy)"
    fi
    mkdir -p "$(dirname "$CONTAINERD_CONF")"
    # EnvironmentFile 直接引用 /etc/environment（KEY=VALUE 格式天然兼容）：
    # http(s)_proxy/no_proxy 大小写 Go 系都认；且避开 systemd Environment=
    # 对 % 的 specifier 展开（代理密码 URL 编码里的 %21 会被吞）
    cat > "$CONTAINERD_CONF" <<EOF
[Service]
EnvironmentFile=-/etc/environment
EOF
    chmod 644 "$CONTAINERD_CONF"
    systemctl daemon-reload
    systemctl restart containerd
    sleep 2
    echo "[ok] containerd daemon proxy -> $CONTAINERD_CONF"
}

# ---------- show: 当前配置状态（密码统一打码） ----------
mask_pw() {
    # 只保留 userinfo 的用户名部分，密码替换为 ***
    sed -E 's#(://[^:/@]+):([^@]*)@#\1:***@#g'
}

do_show() {
    echo "=== Proxy server (constants in this script) ==="
    echo "  HTTP   : $(printf '%s' "$PROXY_URL" | mask_pw)"
    echo "  SOCKS5 : $(printf '%s' "$SOCKS_URL" | mask_pw)"
    echo ""
    echo "=== $APT_CONF ==="
    if [ -f "$APT_CONF" ]; then mask_pw < "$APT_CONF"; else echo "  (not configured)"; fi
    echo ""
    echo "=== proxy lines in $DNF_CONF ==="
    if [ -f "$DNF_CONF" ] && grep -Eq '^[ \t]*proxy[ \t]*=' "$DNF_CONF"; then
        grep -E '^[ \t]*proxy[ \t]*=' "$DNF_CONF" | mask_pw
    else
        echo "  (not configured)"
    fi
    echo ""
    echo "=== proxy lines in $ENV_FILE ==="
    if [ -f "$ENV_FILE" ] && grep -Eq '^(http_proxy|https_proxy|no_proxy|all_proxy|ALL_PROXY)' "$ENV_FILE"; then
        grep -E '^(http_proxy|https_proxy|no_proxy|all_proxy|HTTP_PROXY|HTTPS_PROXY|ALL_PROXY)' "$ENV_FILE" | mask_pw
    else
        echo "  (not configured)"
    fi
    echo ""
    echo "=== $DOCKER_CONF ==="
    if [ -f "$DOCKER_CONF" ]; then mask_pw < "$DOCKER_CONF"; else echo "  (not configured)"; fi
    echo ""
    echo "=== $CONTAINERD_CONF ==="
    if [ -f "$CONTAINERD_CONF" ]; then mask_pw < "$CONTAINERD_CONF"; else echo "  (not configured)"; fi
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
    if [ -f "$DNF_CONF" ] && grep -Eq '^[ \t]*proxy[ \t]*=' "$DNF_CONF"; then
        sed -i '/^[ \t]*proxy[ \t]*=/d' "$DNF_CONF"
        echo "[ok] purged proxy lines from $DNF_CONF"
    fi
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
    if [ -f "$CONTAINERD_CONF" ]; then
        rm -f "$CONTAINERD_CONF"
        systemctl daemon-reload
        if command -v containerd >/dev/null 2>&1; then systemctl restart containerd; fi
        echo "[ok] removed $CONTAINERD_CONF (containerd restarted)"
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
        containerd) do_containerd "$@" ;;
        show)   do_show ;;
        test)   do_test ;;
        remove) do_remove "$@" ;;
        help|-h|--help) usage ;;
        *)      usage; die "unknown action: $action" ;;
    esac
}

# 只在直接执行时跑主流程（被单元测试 source 时不执行）
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
