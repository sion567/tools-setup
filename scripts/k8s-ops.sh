#!/usr/bin/env bash
# ============================================================
# k8s-ops.sh —— Kubernetes 集群 day-2 运维工具
#
# 装机/进集群那半条链在 setup-deb.sh / setup-rhel.sh（k8s/containerd-install/
# containerd-config/init/cni/join/reset）；本脚本管集群跑起来之后的日常运维。
# 与发行版无关（只在 kubectl/kubeadm/etcdctl 层面操作），deb/rhel 通用，
# 所以独立成文件而不是塞进两个家族脚本。
#
# 用法:
#   sudo bash k8s-ops.sh status                      # 巡检: 节点/异常 Pod/kubelet/etcd/证书
#   sudo bash k8s-ops.sh pods [-n NS]                # Pod 列表（默认全部 ns）
#   sudo bash k8s-ops.sh describe TYPE NAME [-n NS]  # 资源详情（kubectl describe 原样）
#   sudo bash k8s-ops.sh logs POD [-n NS] [-c CTR] [--tail N] [--previous]
#   sudo bash k8s-ops.sh delete TYPE NAME [-n NS] [-y]   # ⚠️ 删除资源（确认词 delete）
#   sudo bash k8s-ops.sh drain NODE [--force] [-y]   # cordon + drain（驱逐业务 Pod）
#   sudo bash k8s-ops.sh uncordon NODE               # 解除排水
#   sudo bash k8s-ops.sh workload-on                 # 控制面兼跑业务（去调度污点）
#   sudo bash k8s-ops.sh smoke-test                  # 集群冒烟测试（调度/Service/DNS，自动清理）
#   sudo bash k8s-ops.sh image-source [REF]          # 追踪镜像实际走哪个 registry/mirror（默认 nginx:1.31-alpine）
#   sudo bash k8s-ops.sh workload-off                # 恢复控制面隔离（重加污点）
#   sudo bash k8s-ops.sh etcd-backup [DIR] [-k N]    # etcd 快照备份（默认保留 5 份）
#   sudo bash k8s-ops.sh etcd-verify FILE            # 校验快照文件可读
#   sudo bash k8s-ops.sh etcd-restore FILE [-y]      # ⚠️ 停本机控制面静态 Pod 后恢复 etcd
#   sudo bash k8s-ops.sh certs-check                 # 证书到期检查（控制面）
#   sudo bash k8s-ops.sh certs-renew                 # 全量续期（先备份 pki）+ 重启 kubelet
#   sudo bash k8s-ops.sh upgrade-plan                # 查看集群升级计划（只读）
#   sudo bash k8s-ops.sh upgrade-control [-k 1.34] [-y]        # 升级控制面（装包 + upgrade apply）
#   sudo bash k8s-ops.sh upgrade-node [-k 1.34] [--drain] [-y] # 升级本节点（upgrade node）
#   sudo bash k8s-ops.sh help
#
# 新集群的典型节奏:
#   装机: setup-deb/rhel 的 k8s -> containerd-install -> containerd-config -> init -> cni -> join
#   日常: status 巡检 -> 定期 etcd-backup -> certs-check 临期前 certs-renew
#   升级: upgrade-plan -> upgrade-control -> 逐台 worker upgrade-node
#
# 注意:
#   * 大部分命令需要集群凭据（/etc/kubernetes/admin.conf 或 KUBECONFIG）；
#     worker 节点默认没有——只能跑 status，或手工提供 KUBECONFIG 后用排查类命令
#   * etcd-restore 是全站最高危操作: 停 kubelet + 摘走静态 Pod 清单 +
#     把 /var/lib/etcd 原样备份后按快照重建，再恢复清单。单控制面集群直接用；
#     HA 集群恢复的是本成员快照，其余控制面的 /var/lib/etcd 必须手工清空后
#     重新 kubeadm join（--force 才放行本命令）
#   * etcd 快照落盘姿势: 借用运行中的 etcd 静态 Pod 里的 etcdctl 执行
#     snapshot save，写入路径是 /var/lib/etcd（hostPath）即直接落在宿主机上，
#     再挪到备份目录——不依赖容器里有 tar，kubectl cp 不可用也能跑
#   * drain/restore 这类破坏性操作: 交互终端要求敲确认词，非交互必须 -y；
#     GUI 会代答确认词（与 setup-deb/rhel 的 reset 同一套协议）
#   * 升级只做 kubeadm 侧（plan/apply/node + 装包）；apt/dnf 自动识别，
#     deb 装完重新 apt-mark hold，rhel 装包自动 --disableexcludes 绕过 repo 排除
#   * 本文件注释为中文；运行时输出保持英文，避免终端乱码
# ============================================================
set -Eeuo pipefail

VERSION="1.3"
BACKUP_DIR_DEFAULT="/var/backups/k8s-etcd"
KEEP_DEFAULT=5
SMOKE_IMAGE="nginx:1.31-alpine"
SMOKE_DNS_IMAGE="busybox:1.36"
SMOKE_WAIT_SECS="${SMOKE_WAIT_SECS:-180}"

# 调试模式: sudo DEBUG=1 bash k8s-ops.sh <action> ... 打印每一步执行轨迹
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

die() {
    echo "[ERROR] $*" >&2
    echo "[STATUS] failed" >&2
    exit 1
}

on_error() {
    local rc=$1 cmd=$2 line=$3
    echo "" >&2
    echo "[ERROR] k8s-ops.sh v$VERSION aborted (exit code $rc) at line $line" >&2
    echo "        failed command: $cmd" >&2
    echo "        debug: sudo DEBUG=1 bash $0 <action> ..." >&2
    exit "$rc"
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

# 可选参数仅用于失败提示里回显命令；主流程不传参
# shellcheck disable=SC2120
need_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"
}

# ---------- 确认协议（与 setup-deb/rhel 的 reset 对齐） ----------
# 交互终端: 敲确认词; -y: 非交互放行; 都没有: 拒绝执行。
# GUI 侧 PTY 模式 + confirm_token 代答，三者口径一致。
confirm_word() {
    local word=$1 desc=$2 reply
    echo "DANGEROUS operation: $desc"
    if [ "${ASSUME:-0}" = "1" ]; then
        echo "Non-interactive run confirmed via -y."
    elif [[ -t 0 ]]; then
        read -r -p "Type '$word' to confirm: " reply
        [ "$reply" = "$word" ] || die "Cancelled"
    else
        die "Non-interactive; add -y to confirm"
    fi
}

# ---------- 集群身份 ----------
setup_kube() {
    local admin_conf="${K8S_ADMIN_CONF:-/etc/kubernetes/admin.conf}"
    command -v kubectl >/dev/null 2>&1 || die "kubectl not found"
    [ -n "${KUBECONFIG:-}" ] && return 0
    [ -f "$admin_conf" ] || die "kubectl credentials not found (no $admin_conf, KUBECONFIG unset)"
    export KUBECONFIG="$admin_conf"
    # 集群内地址豁免代理：kubectl/kubeadm 是 Go 工具会读 http(s)_proxy，
    # SSH 会话的环境是连接建立时注入的（之后改 /etc/environment 不刷新），
    # 这里直接 export，不依赖会话状态。CIDR 写法 Go 系原生支持。
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
    export no_proxy="$np" NO_PROXY="$np"
}

is_control_plane() {
    local admin_conf="${K8S_ADMIN_CONF:-/etc/kubernetes/admin.conf}"
    [ -f "$admin_conf" ] && [ -f /etc/kubernetes/manifests/etcd.yaml ]
}

need_control_plane() {
    is_control_plane || die "This action requires a control-plane node (missing admin.conf or etcd manifest)"
    setup_kube
}

# 仅判断凭据是否存在（不 exit），给 worker 节点 --drain 的降级逻辑用
has_cluster_access() {
    local admin_conf="${K8S_ADMIN_CONF:-/etc/kubernetes/admin.conf}"
    [ -n "${KUBECONFIG:-}" ] || [ -f "$admin_conf" ]
}

# ---------- etcd 访问（借道运行中的静态 Pod） ----------
etcd_pod() {
    kubectl -n kube-system get pods -l component=etcd --no-headers -o custom-columns=N:.metadata.name 2>/dev/null | head -1
}

etcd_pod_count() {
    kubectl -n kube-system get pods -l component=etcd --no-headers 2>/dev/null | wc -l
}

# 在 etcd Pod 里执行 etcdctl（证书路径为 kubeadm 默认值）
etcdctl_in_pod() {
    kubectl -n kube-system exec "$(etcd_pod)" -- etcdctl \
        --endpoints=https://127.0.0.1:2379 \
        --cacert=/etc/kubernetes/pki/etcd/ca.crt \
        --cert=/etc/kubernetes/pki/etcd/server.crt \
        --key=/etc/kubernetes/pki/etcd/server.key "$@"
}

# 从静态 Pod 清单提取 etcd 启动参数（restore 时必须原样带回，否则 member 配置不一致起不来）
manifest_arg() {
    grep -oE -- "--$2=[^[:space:]]*" "$1" | head -1 | cut -d= -f2-
}

# ---------- 升级: 包管理器识别与版本解析 ----------
PKG=""
detect_pkg() {
    if command -v apt-get >/dev/null 2>&1; then PKG=apt
    elif command -v dnf >/dev/null 2>&1; then PKG=dnf
    elif command -v yum >/dev/null 2>&1; then PKG=yum
    else die "no supported package manager (apt-get/dnf/yum)"
    fi
}

# resolve_series_version SERIES -> 输出 "upstream full"（如 "1.34.3 1.34.3-1.1"）
# upstream 给 kubeadm upgrade apply 用，full 给包管理器钉版本用
resolve_series_version() {
    local series=$1 full="" up=""
    case "$PKG" in
        apt)
            apt-get update -qq >/dev/null 2>&1 || true
            full=$(apt-cache madison kubeadm 2>/dev/null | awk -F'|' -v s="$series" \
                '{ gsub(/^[ \t]+|[ \t]+$/, "", $2); if ($2 ~ "^"s"\\.") { print $2; exit } }')
            ;;
        dnf|yum)
            full=$("$PKG" --showduplicates list available kubeadm 2>/dev/null | awk -v s="$series" \
                '$1 ~ /^kubeadm/ && $2 ~ "^"s"\\." { print $2; exit }')
            ;;
    esac
    [ -n "$full" ] || return 1
    up="${full%%-*}"   # 去掉发行版后缀: 1.34.3-1.1 / 1.34.3-150500.1.1 -> 1.34.3
    printf '%s %s' "$up" "$full"
}

# 装指定版本的 kubelet/kubeadm/kubectl（系列内补丁或换系列都走这里）
# apt 用 pkg=full 钉版（装完重新 hold）；dnf/yum 用 pkg-full + 绕过 repo 的 exclude。
# dnf5（Fedora 41+/RHEL 10+）删了 --disableexcludes 旗标，等价配置走 setopt
dnf_excl() {
    # dnf4: "4.20.0"；dnf5: "dnf5 version 5.4.3.0"（本地化横幅也带 version 字样）。
    # 旧写法只认行首数字，dnf5 会误判成 dnf4 并发出不可用的 --disableexcludes。
    local line gen=4
    line=$(LC_ALL=C "$PKG" --version 2>/dev/null | head -n1) || true
    if [[ $line =~ [Vv]ersion[[:space:]]+([0-9]+) ]]; then
        gen=${BASH_REMATCH[1]}
    elif [[ $line =~ ^[[:space:]]*([0-9]+) ]]; then
        gen=${BASH_REMATCH[1]}
    fi
    # Fedora 41+ 的 yum 也是 dnf5 的别名，按检测到的代际分派而非命令名
    if [ "$gen" -ge 5 ]; then
        echo "--setopt=disable_excludes=kubernetes"
    else
        echo "--disableexcludes=kubernetes"
    fi
}

install_k8s_pkgs() { # $1=full_version $2...=pkg 名单
    local full=$1 p pkgs=""
    shift
    for p in "$@"; do
        case "$PKG" in
            apt)     pkgs="$pkgs $p=$full" ;;
            dnf|yum) pkgs="$pkgs $p-$full" ;;
        esac
    done
    case "$PKG" in
        apt)
            apt-mark unhold kubelet kubeadm kubectl >/dev/null 2>&1 || true
            apt-get install -y --allow-change-held-packages $pkgs
            apt-mark hold kubelet kubeadm kubectl >/dev/null 2>&1 || true
            ;;
        dnf|yum)
            "$PKG" install -y "$(dnf_excl)" $pkgs
            ;;
    esac
}

# ============================================================
# status —— 集群巡检（发现异常置 [STATUS] failed，全部健康则 ok）
# ============================================================
do_status() {
    local healthy=1 not_ready bad_pods
    setup_kube

    echo "== Nodes =="
    kubectl get nodes -o wide || { echo "[STATUS] failed" >&2; exit 1; }
    not_ready=$(kubectl get nodes --no-headers 2>/dev/null \
        | awk '{ if ($2 != "Ready" && $2 != "Ready,SchedulingDisabled") print "  [WARN] node not Ready: "$1" ("$2")" }' || true)
    if [ -n "$not_ready" ]; then echo "$not_ready"; healthy=0; fi

    echo ""
    echo "== Abnormal pods (not Running/Completed) =="
    bad_pods=$(kubectl get pods -A --no-headers 2>/dev/null \
        | awk '{ if ($4 != "Running" && $4 != "Completed") print "  "$1"  "$2"  "$4 }' || true)
    if [ -n "$bad_pods" ]; then echo "$bad_pods"; healthy=0; else echo "  none"; fi

    echo ""
    echo "== kubelet (local) =="
    if systemctl is-active --quiet kubelet; then
        echo "  active"
    else
        echo "  [WARN] kubelet not active: $(systemctl is-active kubelet 2>/dev/null || echo unknown)"
        healthy=0
    fi

    if is_control_plane; then
        echo ""
        echo "== etcd endpoint health =="
        if kubectl -n kube-system get pods -l component=etcd --no-headers 2>/dev/null | grep -q .; then
            if ! etcdctl_in_pod endpoint health 2>&1 | sed 's/^/  /'; then healthy=0; fi
        else
            echo "  [WARN] etcd pod not found"
            healthy=0
        fi
        echo ""
        echo "== Certificates =="
        kubeadm certs check-expiration 2>&1 | sed 's/^/  /' || true
    fi

    echo ""
    if [ "$healthy" -eq 1 ]; then
        echo "[ok] cluster looks healthy"
        echo "[STATUS] ok"
    else
        echo "[WARN] issues found, see [WARN] lines above"
        echo "[STATUS] failed"
        exit 1
    fi
}

# ============================================================
# drain / uncordon —— 节点维护
# ============================================================
do_drain() {
    need_root
    setup_kube
    local node="" force=0
    while [ $# -gt 0 ]; do
        case $1 in
            -y)     ASSUME=1 ;;
            --force) force=1 ;;
            -*)     die "drain: unknown option $1 (usage: drain NODE [--force] [-y])" ;;
            *)      node=$1 ;;
        esac
        shift
    done
    [ -n "$node" ] || die "drain: NODE required (usage: drain NODE [--force] [-y])"
    kubectl get node "$node" >/dev/null 2>&1 || die "node '$node' not found"

    if [ "$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}')" = "true" ]; then
        echo "[ok] node '$node' already cordoned, skip cordon"
        echo "[STATUS] skipped"
    else
        kubectl cordon "$node"
        echo "[ok] node '$node' cordoned"
    fi

    confirm_word drain "drain evicts all non-DaemonSet pods from '$node' (workloads move to other nodes)"
    local drain_opts=(--ignore-daemonsets --delete-emptydir-data)
    if [ "$force" = "1" ]; then drain_opts+=(--force); fi
    kubectl drain "$node" "${drain_opts[@]}"
    echo "[ok] node '$node' drained"
    echo "[STATUS] changed"
}

do_uncordon() {
    need_root
    setup_kube
    local node=""
    while [ $# -gt 0 ]; do
        case $1 in
            -*) die "uncordon: unknown option $1 (usage: uncordon NODE)" ;;
            *)  node=$1 ;;
        esac
        shift
    done
    [ -n "$node" ] || die "uncordon: NODE required"
    kubectl get node "$node" >/dev/null 2>&1 || die "node '$node' not found"

    if [ "$(kubectl get node "$node" -o jsonpath='{.spec.unschedulable}')" != "true" ]; then
        echo "[ok] node '$node' already schedulable"
        echo "[STATUS] skipped"
    else
        kubectl uncordon "$node"
        echo "[ok] node '$node' is schedulable again"
        echo "[STATUS] changed"
    fi
}

# ============================================================
# 控制面兼跑业务（机器不够时的经典玩法：单节点集群/小集群让 master 也调度业务 Pod）
# 原理: kubeadm 默认给控制面打 node-role.kubernetes.io/control-plane:NoSchedule 污点，
# 业务 Pod 不会往上调；去污点 = 控制面兼当 worker，加回污点 = 恢复纯控制面。
# 凭据: admin.conf 或 KUBECONFIG（控制面默认有）
# ============================================================
current_node() {
    hostname
}

taint_keys() { # 输出本节点全部污点键（空格分隔）
    kubectl get node "$(current_node)" -o jsonpath='{.spec.taints[*].key}' 2>/dev/null
}

do_workload_on() {
    need_root
    setup_kube
    local node; node=$(current_node)
    kubectl get node "$node" >/dev/null 2>&1 || die "node '$node' not found"

    if taint_keys | grep -q 'node-role.kubernetes.io/control-plane'; then
        # 新旧两代污点键一并去（老集群可能还挂着 master:NoSchedule）
        kubectl taint node "$node" node-role.kubernetes.io/control-plane:NoSchedule- >/dev/null 2>&1 || true
        kubectl taint node "$node" node-role.kubernetes.io/master:NoSchedule- >/dev/null 2>&1 || true
        echo "[ok] control plane '$node' now schedules workload pods (acts as worker too)"
        echo "[STATUS] changed"
    else
        echo "[ok] control plane already allows workloads"
        echo "[STATUS] skipped"
    fi
}

do_workload_off() {
    need_root
    setup_kube
    local node; node=$(current_node)
    kubectl get node "$node" >/dev/null 2>&1 || die "node '$node' not found"

    if taint_keys | grep -q 'node-role.kubernetes.io/control-plane'; then
        echo "[ok] control plane already isolated (taint present)"
        echo "[STATUS] skipped"
    else
        kubectl taint node "$node" node-role.kubernetes.io/control-plane:NoSchedule:NoSchedule
        echo "[ok] control plane '$node' re-tainted: workload pods will not schedule here"
        echo "[STATUS] changed"
    fi
}

# ============================================================
# 集群冒烟测试：调度 / Service(NodePort) / DNS 一键验证
# 全程自动创建+清理测试资源（k8s-smoke-* 前缀），约 1-3 分钟
# ============================================================

# 从 hosts.toml 提取 [host."..."] 里的 mirror URL（保序去重）
smoke_hosts_mirrors() {
    local f="$1"
    [ -r "$f" ] || return 0
    awk -F'"' '/^[[:space:]]*\[host\."[^"]+"\]/ { print $2 }' "$f" | awk '!seen[$0]++'
}

# 从 ctr --debug 输出里按出现顺序提取 containerd 实际尝试的 host（去重）
smoke_trace_hosts() {
    awk '
        /trying host/ {
            if (match($0, /host="[^"]+"/)) {
                h = substr($0, RSTART + 6, RLENGTH - 7)
            } else if (match($0, /https?:\/\/[^[:space:]"'"'"',]+/)) {
                h = substr($0, RSTART, RLENGTH)
            } else {
                h = ""
            }
            if (h != "" && !seen[h]++) print h
        }
    '
}

# 镜像来源追踪：确认 kubelet 拉 docker.io 短名（nginx:1.31-alpine）到底走没走私服。
# Pod 的 Pulled 事件只显示规范名，不能据此判断 mirror；containerd 在 mirror 失败时
# 还会静默回退 registry-1.docker.io。这里用 ctr --debug 复现一次解析并打印
# containerd 实际尝试的 host 顺序（同时预热镜像缓存，减少冷拉取导致的冒烟超时）。
# $1=镜像引用（可空，默认 docker.io/library/$SMOKE_IMAGE）
smoke_image_source() {
    local ref="${1:-docker.io/library/$SMOKE_IMAGE}"
    local cfg="${CONTAINERD_CONFIG:-/etc/containerd/config.toml}"
    local certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
    local host="docker.io" name="$ref" first repo tag cp_line cp_val

    case "$ref" in
        */*)
            first="${ref%%/*}"
            case "$first" in
                *.*|*:*|localhost) host="$first"; name="${ref#*/}" ;;
            esac
            ;;
    esac
    repo="${name%:*}"
    tag="${name##*:}"
    [ "$tag" != "$name" ] || tag="latest"
    case "$repo" in */*) ;; *) repo="library/$repo" ;; esac

    echo "--- smoke image source ($ref) ---"
    if ! command -v ctr >/dev/null 2>&1; then
        echo "[warn] ctr not found; cannot trace image source (install containerd/cri-tools)"
        return 0
    fi
    cp_line=$(grep -m1 -E '^[[:space:]]*config_path[[:space:]]*=' "$cfg" 2>/dev/null || true)
    cp_val="${cp_line#*=}"
    cp_val="${cp_val%%#*}"
    cp_val=$(printf '%s' "$cp_val" | tr -d '[:space:]"\047')
    echo "[info] containerd config_path: ${cp_val:-<unset>} (from $cfg)"
    if [ -z "$cp_val" ]; then
        echo "[warn] config_path empty -> $certs_dir/*/hosts.toml is NOT used (run containerd-config)"
        return 0
    fi
    local hosts_file="$certs_dir/$host/hosts.toml"
    local -a mirrors=()
    local m
    while IFS= read -r m; do
        [ -n "$m" ] && mirrors+=("$m")
    done < <(smoke_hosts_mirrors "$hosts_file")
    if [ "${#mirrors[@]}" -eq 0 ]; then
        echo "[warn] no [host.\"...\"] mirror in $hosts_file — kubelet will pull $ref directly from $host"
        return 0
    fi
    echo "[info] $host mirrors (in order): ${mirrors[*]}"

    # 逐个探测 mirror 是否能提供该镜像的 manifest（内网地址绕开代理，与 registry-client 同口径）
    local code
    for m in "${mirrors[@]}"; do
        local curl_args=(--noproxy '*')
        case "$m" in
            *://10.*|*://172.1[6-9].*|*://172.2[0-9].*|*://172.3[01].*|*://192.168.*|*://127.*) ;;
            *) curl_args=() ;;
        esac
        code=$(curl "${curl_args[@]}" --connect-timeout 3 --max-time 8 -s -o /dev/null \
            -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.docker.distribution.manifest.v2+json' \
            -w '%{http_code}' "$m/v2/$repo/manifests/$tag" 2>/dev/null || true)
        if [ "$code" = "200" ]; then
            echo "[ok] mirror $m serves $ref (manifest HTTP 200)"
        else
            echo "[warn] mirror $m manifest probe -> HTTP ${code:-none} (ctr debug below is authoritative)"
        fi
    done

    # ctr 是客户端出网：代理从 /etc/environment 现读（GUI 长连接会话变量是旧快照）
    local env_file="${ENV_PROXY_FILE:-/etc/environment}"
    local sys_proxy="" sys_noproxy=""
    if [ -r "$env_file" ]; then
        sys_proxy=$(grep -m1 -E '^https_proxy=' "$env_file" || true)
        [ -n "$sys_proxy" ] || sys_proxy=$(grep -m1 -E '^http_proxy=' "$env_file" || true)
        sys_proxy=$(printf '%s' "${sys_proxy#*=}" | tr -d '"\047')
        sys_noproxy=$(grep -m1 -E '^no_proxy=' "$env_file" || true)
        sys_noproxy=$(printf '%s' "${sys_noproxy#*=}" | tr -d '"\047')
    fi
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
    [ -n "$sys_noproxy" ] && np="$np,$sys_noproxy"
    echo "[info] $env_file no_proxy: ${sys_noproxy:-<unset>} (proxy: $([ -n "$sys_proxy" ] && echo set || echo none))"
    case "$sys_noproxy" in
        *192.168.0.0/16*|*192.168.*) ;;
        *) echo "[warn] $env_file no_proxy lacks RFC1918 CIDRs: internal private registry pulls may hit the outbound proxy (502); run proxy apply to fix" ;;
    esac

    # ctr 2.x 的 --hosts-dir 是 'images pull' 子命令旗标，不是全局旗标
    local trace="" rc=0
    trace=$(env http_proxy="$sys_proxy" https_proxy="$sys_proxy" \
        no_proxy="$np" NO_PROXY="$np" \
        ctr --debug -n k8s.io images pull --hosts-dir "$certs_dir" "$ref" 2>&1) || rc=$?
    if [ "$rc" -ne 0 ] && printf '%s\n' "$trace" | grep -qE 'unknown flag|flag provided but not defined'; then
        rc=0
        trace=$(env http_proxy="$sys_proxy" https_proxy="$sys_proxy" \
            no_proxy="$np" NO_PROXY="$np" \
            ctr --debug -n k8s.io images pull "$ref" 2>&1) || rc=$?
    fi
    echo "--- ctr --debug raw trace (first 40 lines) ---"
    printf '%s\n' "$trace" | awk '{ if (n++ < 40) print "    " $0 } END { exit 0 }'
    local hosts_tried hit=""
    hosts_tried=$(printf '%s\n' "$trace" | smoke_trace_hosts | tr '\n' ' ')
    if [ -n "$hosts_tried" ]; then
        echo "[info] containerd tried hosts (in order): $hosts_tried"
        for m in "${mirrors[@]}"; do
            case " $hosts_tried " in *" $m "*) hit="$m"; break ;; esac
        done
        if [ -n "$hit" ]; then
            echo "[ok] configured mirror reached by containerd: $hit"
        else
            echo "[warn] no configured mirror was tried by containerd; pull went directly to $host"
        fi
    elif [ "$rc" -eq 0 ]; then
        echo "[info] ctr pull succeeded; this ctr version does not emit 'trying host' debug lines"
    else
        echo "[warn] ctr did not report 'trying host' (rc=$rc); check raw trace for hosts.toml errors"
    fi
    if [ "$rc" -eq 0 ]; then
        echo "[ok] $ref pre-pulled into k8s.io namespace (warms smoke-test cache)"
    else
        echo "[warn] ctr debug pull failed (rc=$rc); see trace above"
    fi
}

# 解析 busybox nslookup 输出：只认 Name: 之后的 Address 行，
# 避免把 Server 的 "Address: 10.96.0.10:53" 误当解析成功
smoke_dns_resolved() {
    awk '
        /^[[:space:]]*Name:/ { name = 1; next }
        name && /^[[:space:]]*Address([[:space:]]+[0-9]+)?:[[:space:]]*10\.[0-9]+\.[0-9]+\.[0-9]+/ { ok = 1 }
        END { exit(ok ? 0 : 1) }
    '
}

# 静默预拉镜像到 k8s.io 命名空间（代理从 /etc/environment 现读，避免冷拉取拖慢冒烟）
smoke_prepull() {
    local ref="$1" env_file="${ENV_PROXY_FILE:-/etc/environment}" sp="" sn=""
    command -v ctr >/dev/null 2>&1 || return 0
    if [ -r "$env_file" ]; then
        sp=$(grep -m1 -E '^https_proxy=' "$env_file" || true)
        [ -n "$sp" ] || sp=$(grep -m1 -E '^http_proxy=' "$env_file" || true)
        sp=$(printf '%s' "${sp#*=}" | tr -d '"\047')
        sn=$(grep -m1 -E '^no_proxy=' "$env_file" || true)
        sn=$(printf '%s' "${sn#*=}" | tr -d '"\047')
    fi
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
    [ -n "$sn" ] && np="$np,$sn"
    env http_proxy="$sp" https_proxy="$sp" no_proxy="$np" NO_PROXY="$np" \
        ctr -n k8s.io images pull "$ref" >/dev/null 2>&1 || true
}

# 等待期间不会自愈的 Pod / 调度状态：命中即早退，避免空耗到 SMOKE_WAIT_SECS。
# ContainerCreating / Pulling / Pending 属于「仍在进展」，不在这里判死。
smoke_fatal_reason() {
    local deploy="$1" reasons sched
    reasons=$(kubectl get pods -l "app=$deploy" --no-headers \
        -o jsonpath='{range .items[*]}{range .status.containerStatuses[*]}{.state.waiting.reason}{"\n"}{end}{end}' \
        2>/dev/null || true)
    local fatal
    fatal=$(printf '%s\n' "$reasons" | awk '
        /^(ImagePullBackOff|ErrImagePull|InvalidImageName|CreateContainerConfigError)$/ {
            if (!found++) print $0
        }
        END { exit 0 }
    ')
    if [ -n "$fatal" ]; then
        printf '%s\n' "$fatal"
        return 0
    fi
    sched=$(kubectl describe deployment "$deploy" 2>/dev/null | awk '
        /0\/[0-9]+ nodes are available|FailedScheduling/ {
            if (!found++) print "scheduling failed: " $0
        }
        END { exit 0 }
    ' || true)
    if [ -n "$sched" ]; then
        printf '%s\n' "$sched"
        return 0
    fi
    return 1
}

# 等 deployment available：每轮 kubectl wait 2s 是 watch 语义，条件达成立刻返回，
# 就绪快时不会浪费预设上限；只有不可自愈的错误才提前中止。
smoke_wait_available() {
    local deploy="$1" timeout="$2" waited=0 fatal
    while [ "$waited" -lt "$timeout" ]; do
        if kubectl wait --for=condition=available --timeout=2s "deployment/$deploy" >/dev/null 2>&1; then
            return 0
        fi
        if fatal=$(smoke_fatal_reason "$deploy"); then
            echo "[ERROR] fail-fast: $fatal" >&2
            return 1
        fi
        waited=$((waited + 2))
    done
    return 1
}

smoke_cleanup() {
    # 注意：不同资源类型必须分条 delete（空格混写会把后续类型名当成前一类资源的名字）
    kubectl delete svc k8s-smoke-hello --ignore-not-found >/dev/null 2>&1 || true
    kubectl delete deployment k8s-smoke-hello --ignore-not-found >/dev/null 2>&1 || true
    kubectl delete pod k8s-smoke-dns --ignore-not-found >/dev/null 2>&1 || true
}

do_smoke_test() {
    need_root
    setup_kube
    smoke_cleanup   # 清理上次运行可能的残留（幂等：强杀/超时的运行清不干净）
    echo "=== K8s 冒烟测试：调度 / Service / DNS ==="

    # 0. 插件保障：恢复自中途夭折 init 的集群可能缺 kube-proxy/CoreDNS（幂等补齐）
    if ! kubectl -n kube-system get ds kube-proxy >/dev/null 2>&1; then
        echo "[fix] kube-proxy 缺失（疑似 init 中途夭折过）→ kubeadm init phase addon all 补齐"
        if command -v kubeadm >/dev/null 2>&1; then
            kubeadm init phase addon all >/dev/null 2>&1 || true
        fi
    fi

    # 1. 节点与部署
    local nodes
    nodes=$(kubectl get nodes --no-headers 2>/dev/null | wc -l)
    [ "$nodes" -ge 1 ] || die "no nodes in cluster"
    echo "[1/5] nodes: $nodes"
    # 镜像来源追踪 + 预热：日志里直接给出 containerd 实际尝试的 host 顺序，
    # 不用猜「有没有走私服」；ctr 预热也能吃掉冷拉取时间，避免误判超时
    smoke_image_source
    kubectl create deployment k8s-smoke-hello --image="$SMOKE_IMAGE" --replicas=2 >/dev/null
    kubectl expose deployment k8s-smoke-hello --port=80 --type=NodePort >/dev/null

    # 2. 等 Pod Ready（watch 语义即就绪即返回；不可自愈的错误早退，不空耗到上限）
    echo "[2/5] waiting deployment available (max ${SMOKE_WAIT_SECS}s)..."
    if smoke_wait_available k8s-smoke-hello "$SMOKE_WAIT_SECS"; then
        echo "[ok] scheduling: deployment 2/2 available"
    else
        echo "--- 集群现状（排查用）---"
        kubectl get nodes -o wide 2>&1 | head -6 || true
        kubectl get pods -A 2>&1 | grep -viE 'Running|Completed' | head -10 || true
        kubectl describe deployment k8s-smoke-hello 2>/dev/null | tail -5 || true
        echo "--- flannel 实际镜像 ---"
        kubectl -n kube-flannel get ds kube-flannel-ds \
            -o jsonpath='{range .spec.template.spec.initContainers[*]}{.name}: {.image}{"\n"}{end}{range .spec.template.spec.containers[*]}{.name}: {.image}{"\n"}{end}' 2>/dev/null || true
        echo ""
        echo "--- 未就绪 Pod 事件（定位 ImagePullBackOff/调度失败）---"
        local ns pod
        for ns in kube-flannel kube-system default; do
            while read -r pod; do
                [ -n "$pod" ] || continue
                echo "--- describe ${ns}/${pod} ---"
                kubectl -n "$ns" describe pod "$pod" 2>/dev/null \
                    | sed -n '/Events:/,$p' | tail -n 12 || true
            done < <(kubectl -n "$ns" get pods --no-headers 2>/dev/null \
                | awk '$3 !~ /^(Running|Completed|Succeeded)$/ {print $1}' | head -n 2)
        done
        echo "--- 常见原因: 节点 NotReady（CNI/镜像未就绪）/ ImagePullBackOff（镜像源不可达）---"
        echo "--- 镜像来源见上方 'smoke image source'（或单独跑: bash $0 image-source）---"
        smoke_cleanup
        die "pods not ready (max ${SMOKE_WAIT_SECS}s; see fail-fast / diagnostics above)"
    fi

    # 3. NodePort 连通性（--noproxy：内网地址必须直连，不能进代理）
    local port nip code
    port=$(kubectl get svc k8s-smoke-hello -o jsonpath='{.spec.ports[0].nodePort}')
    nip=$(hostname -i 2>/dev/null | awk '{print $1}')
    code=$(curl --noproxy '*' --connect-timeout 5 --max-time 15 -s -o /dev/null \
        -w '%{http_code}' "http://${nip}:${port}/" || true)
    if [ "$code" = "200" ]; then
        echo "[ok] service: http://${nip}:${port} -> HTTP 200"
    else
        echo "[FAIL] service NodePort test: got '${code:-none}' from http://${nip}:${port}"
        echo "       hint: kube-proxy 是否运行（上面 [fix] 应已补齐）？ 重试或检查 iptables"
        smoke_cleanup
        die "NodePort test failed"
    fi

    # 4. DNS（busybox 解析集群内域名 = CoreDNS 工作正常）
    smoke_prepull "docker.io/library/$SMOKE_DNS_IMAGE"
    kubectl run k8s-smoke-dns --image="$SMOKE_DNS_IMAGE" --restart=Never \
        -- nslookup kubernetes.default >/dev/null 2>&1 || true
    kubectl wait --for=condition=ready pod/k8s-smoke-dns --timeout=60s >/dev/null 2>&1 || true
    local dns_out
    dns_out=$(kubectl logs k8s-smoke-dns 2>/dev/null || true)
    if printf '%s\n' "$dns_out" | smoke_dns_resolved; then
        echo "[ok] dns: kubernetes.default resolved (CoreDNS working)"
    else
        echo "[FAIL] dns test: kubernetes.default not resolved (CoreDNS pod Running?)"
        echo "--- CoreDNS pods / service ---"
        kubectl -n kube-system get pods -l k8s-app=kube-dns -o wide 2>&1 || true
        kubectl -n kube-system get svc kube-dns -o wide 2>&1 || true
        echo "--- CoreDNS logs (tail 30) ---"
        kubectl -n kube-system logs -l k8s-app=kube-dns --tail=30 --prefix=true 2>&1 || true
        echo "--- CoreDNS Corefile / RBAC ---"
        kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' 2>&1 || true
        echo ""
        kubectl get clusterrole system:coredns clusterrolebinding system:coredns 2>&1 || true
        echo "--- k8s-smoke-dns pod / logs / events ---"
        kubectl get pod k8s-smoke-dns -o wide 2>&1 || true
        printf '%s\n' "$dns_out" | sed '/^$/d' | tail -n 15 || true
        kubectl describe pod k8s-smoke-dns 2>/dev/null | sed -n '/Events:/,$p' | tail -n 10 || true
        smoke_cleanup
        die "dns test failed"
    fi

    # 5. 清理测试资源
    smoke_cleanup
    echo ""
    echo "=== [ok] 冒烟测试全部通过：调度 / Service / DNS 均正常 ==="
    echo "[STATUS] ok"
}

# ============================================================
# 应用级排查（pods/describe/logs 只读 + delete 删除）
# 凭据: admin.conf 或 KUBECONFIG（与 drain/uncordon 同口径）
# ============================================================
do_pods() {
    need_root
    setup_kube
    local ns=""
    while [ $# -gt 0 ]; do
        case $1 in
            -n) ns=$2; shift ;;
            *)  die "pods: unknown option $1 (usage: pods [-n NS])" ;;
        esac
        shift
    done
    if [ -n "$ns" ]; then
        kubectl get pods -n "$ns" -o wide
    else
        kubectl get pods -A -o wide
    fi
    echo "[STATUS] ok"
}

do_describe() {
    need_root
    setup_kube
    local type="" name="" ns=""
    while [ $# -gt 0 ]; do
        case $1 in
            -n) ns=$2; shift ;;
            -*) die "describe: unknown option $1 (usage: describe TYPE NAME [-n NS]; type like pod|svc|deploy|node)" ;;
            *)  if [ -z "$type" ]; then type=$1
                elif [ -z "$name" ]; then name=$1
                else die "describe: too many arguments (usage: describe TYPE NAME [-n NS])"
                fi ;;
        esac
        shift
    done
    [ -n "$type" ] || die "describe: TYPE and NAME required (usage: describe TYPE NAME [-n NS])"
    [ -n "$name" ] || die "describe: NAME required (usage: describe TYPE NAME [-n NS])"

    local -a nsarg=()
    [ -n "$ns" ] && nsarg+=(-n "$ns")
    kubectl describe "$type" "$name" "${nsarg[@]+${nsarg[@]}}"
    echo "[STATUS] ok"
}

do_logs() {
    need_root
    setup_kube
    local pod="" ns="" ctr="" tail=200 previous=0
    while [ $# -gt 0 ]; do
        case $1 in
            -n)         ns=$2; shift ;;
            -c)         ctr=$2; shift ;;
            --tail)     tail=$2; shift ;;
            --previous) previous=1 ;;
            -f)         die "logs: follow mode (-f) never ends; tail it live on the node: kubectl logs -f POD" ;;
            -*)         die "logs: unknown option $1 (usage: logs POD [-n NS] [-c CTR] [--tail N] [--previous])" ;;
            *)          pod=$1 ;;
        esac
        shift
    done
    [ -n "$pod" ] || die "logs: POD required (usage: logs POD [-n NS] [-c CTR] [--tail N] [--previous])"
    case "$tail" in ''|*[!0-9]*) die "logs: --tail expects a number" ;; esac

    local -a arg=()
    [ -n "$ns" ] && arg+=(-n "$ns")
    [ -n "$ctr" ] && arg+=(-c "$ctr")
    [ "$previous" -eq 1 ] && arg+=(--previous)
    # 默认截尾: GUI/审计日志里跑不动的常驻流没有意义，实时跟要看现场
    kubectl logs "$pod" --tail="$tail" "${arg[@]+${arg[@]}}"
    echo "[STATUS] ok"
}

do_delete() {
    need_root
    setup_kube
    local type="" name="" ns=""
    while [ $# -gt 0 ]; do
        case $1 in
            -y) ASSUME=1 ;;
            -n) ns=$2; shift ;;
            -*) die "delete: unknown option $1 (usage: delete TYPE NAME [-n NS] [-y])" ;;
            *)  if [ -z "$type" ]; then type=$1
                elif [ -z "$name" ]; then name=$1
                else die "delete: too many arguments (usage: delete TYPE NAME [-n NS] [-y])"
                fi ;;
        esac
        shift
    done
    [ -n "$type" ] || die "delete: TYPE and NAME required (usage: delete TYPE NAME [-n NS] [-y])"
    [ -n "$name" ] || die "delete: NAME required (usage: delete TYPE NAME [-n NS] [-y])"
    confirm_word delete "'$type/$name'${ns:+ in namespace $ns} will be DELETED (pods under it are terminated)"
    local -a nsarg=()
    [ -n "$ns" ] && nsarg+=(-n "$ns")
    kubectl delete "$type" "$name" "${nsarg[@]+${nsarg[@]}}"
    echo "[ok] delete requested for $type/$name"
    echo "[STATUS] changed"
}

# ============================================================
# etcd 备份 / 校验 / 恢复（仅控制面）
# ============================================================
do_etcd_backup() {
    need_root
    need_control_plane
    local dir="$BACKUP_DIR_DEFAULT" keep=$KEEP_DEFAULT
    while [ $# -gt 0 ]; do
        case $1 in
            -k) keep=$2; shift ;;
            -*) die "etcd-backup: unknown option $1 (usage: etcd-backup [DIR] [-k N])" ;;
            *)  dir=$1 ;;
        esac
        shift
    done
    case "$keep" in ''|*[!0-9]*) die "etcd-backup: -k expects a number" ;; esac

    local pod tmp out
    pod=$(etcd_pod)
    [ -n "$pod" ] || die "etcd static pod not found (is the control plane healthy?)"
    mkdir -p "$dir"

    # hostPath /var/lib/etcd: Pod 里写就是宿主机上写，省掉 kubectl cp（etcd 镜像里没有 tar）
    tmp=/var/lib/etcd/k8s-ops-snapshot.db
    echo "Saving etcd snapshot via pod $pod -> $tmp ..."
    etcdctl_in_pod snapshot save "$tmp" >/dev/null
    echo "Verifying snapshot ..."
    etcdctl_in_pod snapshot status "$tmp"

    out="$dir/etcd-snapshot-$(date +%Y%m%d-%H%M%S).db"
    mv "$tmp" "$out"
    echo "[ok] snapshot saved: $out ($(du -h "$out" | awk '{print $1}'))"

    # 保留最新 keep 份
    local old
    old=$(ls -1t "$dir"/etcd-snapshot-*.db 2>/dev/null | tail -n +$((keep + 1)) || true)
    if [ -n "$old" ]; then
        echo "Removing old snapshots (keeping $keep):"
        echo "$old" | sed 's/^/  /'
        rm -f $old
    fi
    echo "[ok] done, keeping $keep newest snapshots in $dir"
    echo "[STATUS] changed"
}

do_etcd_verify() {
    need_root
    need_control_plane
    local file=""
    while [ $# -gt 0 ]; do
        case $1 in
            -*) die "etcd-verify: unknown option $1 (usage: etcd-verify FILE)" ;;
            *)  file=$1 ;;
        esac
        shift
    done
    [ -n "$file" ] && [ -f "$file" ] || die "etcd-verify: snapshot file not found: $file"

    local pod tmp
    pod=$(etcd_pod)
    [ -n "$pod" ] || die "etcd static pod not found"
    tmp=/var/lib/etcd/k8s-ops-verify.db
    cp -a "$file" "$tmp"
    etcdctl_in_pod snapshot status "$tmp"
    rm -f "$tmp"
    echo "[ok] snapshot is valid"
    echo "[STATUS] ok"
}

do_etcd_restore() {
    need_root
    need_control_plane
    local file="" force=0
    while [ $# -gt 0 ]; do
        case $1 in
            -y)     ASSUME=1 ;;
            --force) force=1 ;;
            -*)     die "etcd-restore: unknown option $1 (usage: etcd-restore FILE [-y] [--force])" ;;
            *)      file=$1 ;;
        esac
        shift
    done
    [ -n "$file" ] && [ -f "$file" ] || die "etcd-restore: snapshot file not found: $file"

    local members
    members=$(etcd_pod_count)
    if [ "$members" -gt 1 ] && [ "$force" -ne 1 ]; then
        die "HA cluster detected ($members etcd members). Restoring one member from a snapshot leaves \
the others stale; wipe /var/lib/etcd on the rest and re-join manually. Pass --force only if you know \
this procedure."
    fi

    confirm_word restore "this will STOP the control plane on this node, wipe /var/lib/etcd and restore from: $file"

    local ts mdir old_data tmp img mnt etcdctl_bin
    ts=$(date +%Y%m%d-%H%M%S)
    mdir="/etc/kubernetes/manifests.bak-$ts"
    old_data="/var/lib/etcd.bak-$ts"
    tmp=/var/lib/etcd/k8s-ops-restore.db

    # 1. 快照就位 + 运行中 Pod 验证（此刻 etcd 还活着）
    cp -a "$file" "$tmp"
    [ -n "$(etcd_pod)" ] || die "etcd pod not found"
    echo "Verifying snapshot ..."
    etcdctl_in_pod snapshot status "$tmp" | sed 's/^/  /'

    # 2. 停 kubelet、摘走静态 Pod 清单（apiserver/etcd/controller-manager 全停）
    echo "Stopping kubelet and static pods ..."
    systemctl stop kubelet
    mkdir -p "$mdir"
    mv /etc/kubernetes/manifests/*.yaml "$mdir"/
    local running=1
    for _ in $(seq 1 30); do
        if ! pgrep -x kube-apiserver >/dev/null 2>&1 && ! pgrep -x etcd >/dev/null 2>&1; then
            running=0; break
        fi
        sleep 2
    done
    if [ "$running" -eq 1 ]; then
        die "static-pod containers still running after 60s; investigate manually before restoring"
    fi

    # 3. 原样备份旧数据（恢复失败的退路）
    echo "Backing up current etcd data -> $old_data ..."
    mv /var/lib/etcd "$old_data"

    # 4. 从 etcd 镜像里取 etcdctl（镜像没有 shell 也没有宿主机二进制，挂载镜像层拷出来）
    img=$(grep -E '^[[:space:]]*image:' "$mdir/etcd.yaml" | head -1 | awk '{print $2}' | tr -d '"')
    [ -n "$img" ] || die "cannot find etcd image in $mdir/etcd.yaml"
    mnt=/var/lib/k8s-ops-img
    mkdir -p "$mnt"
    if ! ctr -n k8s.io images mount "$img" "$mnt" >/dev/null 2>&1; then
        rmdir "$mnt" 2>/dev/null || true
        die "ctr images mount failed for $img (is containerd running? is the image unpacked?)"
    fi
    etcdctl_bin=$(find "$mnt" -type f -name etcdctl | head -1)
    [ -n "$etcdctl_bin" ] || { ctr -n k8s.io images unmount "$mnt" >/dev/null 2>&1 || true; die "etcdctl not found inside image $img"; }

    # 5. 按快照重建数据目录——member 参数必须与清单一致，否则 etcd 拒绝启动
    echo "Restoring etcd data from snapshot ..."
    "$etcdctl_bin" snapshot restore "$tmp" \
        --data-dir=/var/lib/etcd-restored \
        --name "$(manifest_arg "$mdir/etcd.yaml" name)" \
        --initial-advertise-peer-urls "$(manifest_arg "$mdir/etcd.yaml" initial-advertise-peer-urls)" \
        --initial-cluster "$(manifest_arg "$mdir/etcd.yaml" initial-cluster)" \
        --initial-cluster-token "$(manifest_arg "$mdir/etcd.yaml" initial-cluster-token)" >/dev/null
    ctr -n k8s.io images unmount "$mnt" >/dev/null 2>&1 || true
    rmdir "$mnt" 2>/dev/null || true
    rm -f "$tmp"

    mv /var/lib/etcd-restored /var/lib/etcd
    chmod 700 /var/lib/etcd

    # 6. 清单归位、拉起 kubelet、等控制面回来
    echo "Restoring manifests and starting kubelet ..."
    mv "$mdir"/*.yaml /etc/kubernetes/manifests/
    rmdir "$mdir"
    systemctl start kubelet

    local ok=0
    for _ in $(seq 1 24); do
        if kubectl get nodes >/dev/null 2>&1; then ok=1; break; fi
        sleep 5
    done
    if [ "$ok" -eq 1 ]; then
        echo "[ok] control plane is back"
    else
        echo "[WARN] apiserver not reachable within 120s; check: journalctl -u kubelet -f, /var/log/pods/"
    fi
    echo "[ok] etcd restored from: $file"
    echo "     previous data kept at: $old_data (delete it yourself once verified)"
    if [ "$members" -gt 1 ]; then
        echo "[WARN] HA cluster: other control-plane nodes still hold STALE etcd data."
        echo "       Wipe /var/lib/etcd on each and re-join, or restore their snapshots too."
    fi
    echo "[STATUS] changed"
}

# ============================================================
# 证书（仅控制面；kubeadm 默认一年期，到期 apiserver 整体趴窝）
# ============================================================
do_certs_check() {
    need_root
    need_control_plane
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    kubeadm certs check-expiration
    echo "[ok] see EXPIRES column; renew 30+ days before expiry: sudo bash $0 certs-renew"
    echo "[STATUS] ok"
}

do_certs_renew() {
    need_root
    need_control_plane
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    while [ $# -gt 0 ]; do
        case $1 in
            -y) ASSUME=1 ;;
            *)  die "certs-renew: unknown option $1 (usage: certs-renew [-y])" ;;
        esac
        shift
    done
    confirm_word renew "all kubeadm certificates will be renewed and the control plane restarted (brief outage)"

    local bak
    bak="/etc/kubernetes/pki.bak-$(date +%Y%m%d-%H%M%S)"
    cp -a /etc/kubernetes/pki "$bak"
    echo "[ok] pki backed up to $bak"

    kubeadm certs renew all
    echo "Restarting kubelet (static pods pick up renewed certs) ..."
    systemctl restart kubelet
    for _ in $(seq 1 24); do
        if kubectl get nodes >/dev/null 2>&1; then break; fi
        sleep 5
    done
    kubeadm certs check-expiration
    echo "[ok] certificates renewed; apiserver reachable: $(kubectl get nodes >/dev/null 2>&1 && echo yes || echo NO - check journalctl -u kubelet)"
    echo "[STATUS] changed"
}

# ============================================================
# 升级（kubeadm 官方流程: 先装新 kubeadm -> apply/node -> 再装 kubelet/kubectl）
# ============================================================
do_upgrade_plan() {
    need_root
    need_control_plane
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    detect_pkg
    case "$PKG" in
        apt)  apt-get update -qq >/dev/null 2>&1 || true ;;
        dnf)  dnf makecache -q >/dev/null 2>&1 || true ;;
        yum)  yum makecache -q >/dev/null 2>&1 || true ;;
    esac
    kubeadm upgrade plan
    echo "[ok] plan generated from current package index"
    echo "[STATUS] ok"
}

# 公共前置: 解析目标版本；系列缺省取当前系列。已最新则输出 skipped 提示并退出
resolve_upgrade_target() { # $1=series(可能为空) -> 设置全局 UP/FULL/CURRENT
    CURRENT=$(kubeadm version -o short)   # e.g. v1.37.2
    local series=$1
    if [ -z "$series" ]; then
        series=$(printf '%s' "${CURRENT#v}" | awk -F. '{print $1"."$2}')
        echo "No series given; using current series: v$series"
    fi
    if ! resolve_series_version "$series" | { read -r UP FULL; }; then
        die "no package found for series v$series (pkgs.k8s.io keeps only the last 3 minors)"
    fi
    if [ "v$UP" = "$CURRENT" ]; then
        echo "[ok] already at latest patch of v$series ($CURRENT)"
        echo "[STATUS] skipped"
        exit 0
    fi
    echo "Target: v$UP (from $CURRENT)"
}

do_upgrade_control() {
    need_root
    need_control_plane
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    detect_pkg
    local series=""
    while [ $# -gt 0 ]; do
        case $1 in
            -k) series=$2; shift ;;
            -y) ASSUME=1 ;;
            *)  die "upgrade-control: unknown option $1 (usage: upgrade-control [-k SERIES] [-y])" ;;
        esac
        shift
    done
    resolve_upgrade_target "$series"
    confirm_word upgrade "control-plane components will be upgraded to v$UP (apiserver restarts, cluster version goes with it)"

    echo "Running preflight: kubeadm upgrade plan ..."
    kubeadm upgrade plan

    echo "Installing kubeadm v$UP ..."
    install_k8s_pkgs "$FULL" kubeadm
    echo "Applying control-plane upgrade ..."
    kubeadm upgrade apply "v$UP" --yes
    echo "Installing kubelet/kubectl v$UP ..."
    install_k8s_pkgs "$FULL" kubelet kubectl
    systemctl restart kubelet

    echo "[ok] control plane upgraded: $(kubeadm version -o short)"
    kubectl get node "$(uname -n)" -o wide 2>/dev/null || true
    echo "[STATUS] changed"
}

do_upgrade_node() {
    need_root
    command -v kubeadm >/dev/null 2>&1 || die "kubeadm not found"
    detect_pkg
    local series="" drain=0
    while [ $# -gt 0 ]; do
        case $1 in
            -k)      series=$2; shift ;;
            -y)      ASSUME=1 ;;
            --drain) drain=1 ;;
            *)       die "upgrade-node: unknown option $1 (usage: upgrade-node [-k SERIES] [--drain] [-y])" ;;
        esac
        shift
    done
    resolve_upgrade_target "$series"
    confirm_word upgrade "kubelet/kubeadm on this node will be upgraded to v$UP (kubelet restarts, local pods rescheduled by the cluster)"

    local node; node=$(uname -n)
    if [ "$drain" -eq 1 ]; then
        if has_cluster_access; then
            echo "Draining self before upgrade ..."
            setup_kube
            kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data || die "drain failed; fix it before upgrading"
        else
            echo "[WARN] --drain requested but no cluster credentials on this node (no admin.conf/KUBECONFIG);"
            echo "       drain this node from the control plane first, then run upgrade-node"
        fi
    fi

    echo "Installing kubeadm v$UP ..."
    install_k8s_pkgs "$FULL" kubeadm
    echo "Running kubeadm upgrade node ..."
    kubeadm upgrade node
    echo "Installing kubelet/kubectl v$UP ..."
    install_k8s_pkgs "$FULL" kubelet kubectl
    systemctl restart kubelet

    if [ "$drain" -eq 1 ] && has_cluster_access; then
        echo "Uncordoning self ..."
        setup_kube
        kubectl uncordon "$node"
    fi
    echo "[ok] node upgraded: kubelet $(kubelet --version | awk '{print $2}')"
    echo "[STATUS] changed"
}

# ============================================================
# 主流程
# ============================================================
usage() {
    echo "k8s-ops.sh v$VERSION"
    cat <<'EOF'
Usage: sudo bash k8s-ops.sh <action> [options]

Actions:
  status                        cluster health check (nodes/pods/kubelet/etcd/certs)
  pods [-n NS]                  list pods, all namespaces unless -n given
  describe TYPE NAME [-n NS]    describe a resource (pod/svc/deploy/node/...)
  logs POD [-n NS] [-c CTR] [--tail N] [--previous]   pod logs (bounded tail; no follow mode)
  delete TYPE NAME [-n NS] [-y]     DANGEROUS: delete a resource (confirm word delete)
  drain NODE [--force] [-y]     cordon + drain (evict non-DaemonSet pods)
  uncordon NODE                 make node schedulable again
  smoke-test                    scheduling / Service / DNS test (auto cleanup)
  image-source [REF]            trace which registry/mirror serves an image (default nginx:1.31-alpine)
  etcd-backup [DIR] [-k N]      etcd snapshot (default DIR=/var/backups/k8s-etcd, keep 5)
  etcd-verify FILE              validate a snapshot file
  etcd-restore FILE [-y] [--force]  DANGEROUS: stop control plane and restore etcd
  certs-check                   certificate expiry overview (control plane)
  certs-renew [-y]              renew all certificates (pki backed up first)
  upgrade-plan                  kubeadm upgrade plan (read-only)
  upgrade-control [-k 1.34] [-y]    upgrade control plane (kubeadm upgrade apply)
  upgrade-node [-k 1.34] [--drain] [-y]  upgrade this node (kubeadm upgrade node)
  help                          this help

Notes:
  * control-plane actions need /etc/kubernetes/admin.conf (or KUBECONFIG)
  * destructive actions: type the confirm word on a TTY, or pass -y
  * -k accepts a minor series like 1.34; pkgs.k8s.io keeps the last 3 minors
EOF
}

main() {
    [ $# -lt 1 ] && { usage; exit 1; }
    local action=$1
    shift
    case "$action" in
        status)          do_status "$@" ;;
        pods)            do_pods "$@" ;;
        describe)        do_describe "$@" ;;
        logs)            do_logs "$@" ;;
        delete)          do_delete "$@" ;;
        drain)           do_drain "$@" ;;
        uncordon)        do_uncordon "$@" ;;
        workload-on)     do_workload_on ;;
        workload-off)    do_workload_off ;;
        smoke-test)      do_smoke_test ;;
        image-source)    need_root; smoke_image_source "${1:-}" ;;
        etcd-backup)     do_etcd_backup "$@" ;;
        etcd-verify)     do_etcd_verify "$@" ;;
        etcd-restore)    do_etcd_restore "$@" ;;
        certs-check)     do_certs_check "$@" ;;
        certs-renew)     do_certs_renew "$@" ;;
        upgrade-plan)    do_upgrade_plan "$@" ;;
        upgrade-control) do_upgrade_control "$@" ;;
        upgrade-node)    do_upgrade_node "$@" ;;
        help|-h|--help)  usage ;;
        *)               die "unknown action: $action (see: bash $0 help)" ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
