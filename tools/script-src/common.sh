K8S_SERIES_DEFAULT="1.37"
PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10"
IMAGE_REPO="registry.aliyuncs.com/google_containers"
CNI_URL="https://raw.githubusercontent.com/flannel-io/flannel/master/Documentation/kube-flannel.yml"
# 固定 tag 而非 master：清单随版本变，生产环境要可复现；v3.32 起 CALICO_IPV4POOL_CIDR
# 块默认注释，do_cni 里做了放开+改网段的兼容处理
CALICO_URL="https://raw.githubusercontent.com/projectcalico/calico/v3.33.0/manifests/calico.yaml"

# 调试模式: sudo DEBUG=1 bash setup-deb.sh <action> ...
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

die() {
    echo "[ERROR] $*" >&2
    exit 1
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

need_root() {
    [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"
}

# containerd 版本号（如 1.7.29 / 2.1.4），解析失败输出空
containerd_version() {
    command -v containerd >/dev/null 2>&1 || return 0
    containerd --version 2>/dev/null | awk '
        {
            for (i = 1; i <= NF; i++) {
                v = $i
                sub(/^v/, "", v)
                if (!found && v ~ /^[0-9]+\.[0-9]+/) { ver = v; found = 1 }
            }
        }
        END { if (found) print ver }
    '
}

# kubeadm 需要 CRI v1 runtime API（老发行版仓库里 containerd 1.4/1.5 只有 v1alpha2，
# 会报 unknown service runtime.v1.RuntimeService）；这里要求 >= 1.7 更稳。
containerd_version_ok() {
    local v major minor
    v=$(containerd_version)
    [ -n "$v" ] || return 1
    major=${v%%.*}
    minor=${v#*.}; minor=${minor%%.*}
    [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
    (( major > 1 || (major == 1 && minor >= 7) ))
}

# containerd 2.x（config version 3）的默认配置在 io.containerd.cri.v1.images.registry
# 里带 config_path；它与 do_runtime 追加的 registry.mirrors 互斥，会报
#   invalid cri image config: `mirrors` cannot be set when `config_path` is provided
# 使 images 插件 error，进而 io.containerd.grpc.v1.cri 也 error（runtime 插件却仍 ok），
# 表现为 unknown service runtime.v1.RuntimeService。这里把该段 config_path 清空。
fix_containerd_v3_mirror_conflict() {
    local cfg="$1"
    grep -q 'io.containerd.cri.v1.images' "$cfg" || return 0
    awk '
        /^[[:space:]]*\[.*io\.containerd\.cri\.v1\.images.*\.registry\][[:space:]]*$/ { in_reg = 1; print; next }
        in_reg && /^[[:space:]]*\[/ { in_reg = 0 }
        in_reg && /^[[:space:]]*config_path[[:space:]]*=/ {
            match($0, /^[[:space:]]*/)
            print substr($0, RSTART, RLENGTH) "config_path = \"\""
            next
        }
        { print }
    ' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
}

# Docker Hub（docker.io）在中国常被墙/代理拦截：flannel、冒烟测试的 nginx/busybox 都来自
# docker.io。探测可直连的国内镜像站，把前两个可用地址写入 registry.mirrors."docker.io"。
# 候选可用 DOCKER_HUB_MIRRORS（空格分隔）覆盖。
configure_docker_hub_mirror() {
    local cfg="$1" plugin_key="$2"
    grep -q 'registry.mirrors."docker.io"' "$cfg" && return 0
    local m code chosen=()
    for m in ${DOCKER_HUB_MIRRORS:-https://docker.xuanyuan.me https://docker.1ms.run https://docker.m.daocloud.io https://hub.rat.dev}; do
        code=$(curl --noproxy '*' -s -o /dev/null -w '%{http_code}' \
            --connect-timeout 3 --max-time 6 "${m%/}/v2/" 2>/dev/null || true)
        case "$code" in
            200|401)
                chosen+=("$m")
                echo "[ok] docker.io mirror reachable: $m (HTTP $code)"
                ;;
            *)
                echo "[skip] docker.io mirror unreachable: $m (HTTP ${code:-none})"
                ;;
        esac
        [ "${#chosen[@]}" -ge 2 ] && break
    done
    if [ "${#chosen[@]}" -gt 0 ]; then
        {
            echo ""
            echo "[plugins.\"$plugin_key\".registry.mirrors.\"docker.io\"]"
            printf '  endpoint = ['
            local first=1
            for m in "${chosen[@]}"; do
                [ "$first" -eq 1 ] && first=0 || printf ', '
                printf '"%s"' "${m%/}"
            done
            printf ']\n'
        } >> "$cfg"
        echo "[ok] docker.io mirror -> ${chosen[*]}"
    else
        echo "[warn] no docker.io mirror reachable (flannel/nginx/busybox may fail to pull)" >&2
    fi
}

# 校验 CRI v1 runtime API 确实可用：kubeadm preflight 会通过 runtime.v1.RuntimeService
# 连接 containerd，版本过旧（<1.6 只有 v1alpha2）、插件被禁用或加载失败都会报
# "unknown service runtime.v1.RuntimeService"。优先用 crictl 直接打 CRI（与 kubeadm 同路径），
# 没装 cri-tools 时退回 ctr 插件表（且只认 runtime 插件，不能拿 images 插件当通过）。
verify_containerd_cri() {
    local endpoint="unix:///var/run/containerd/containerd.sock"
    local i out=""
    if command -v crictl >/dev/null 2>&1; then
        local cri_err=""
        for i in 1 2 3 4 5 6 7 8 9 10; do
            if cri_err=$(crictl --runtime-endpoint "$endpoint" info 2>&1 >/dev/null); then
                echo "[ok] containerd CRI plugin active ($(containerd_version))"
                return 0
            fi
            sleep 1
        done
        echo "[ERROR] CRI v1 API not usable at $endpoint (kubeadm would fail with unknown service runtime.v1.RuntimeService)" >&2
        printf '%s\n' "$cri_err" | tail -n 5 >&2 || true
    else
        command -v ctr >/dev/null 2>&1 || return 0
        for i in 1 2 3 4 5 6 7 8 9 10; do
            out=$(ctr plugins ls 2>/dev/null || true)
            if printf '%s\n' "$out" | awk '
                $1 == "io.containerd.cri.v1" && $2 == "runtime" && $NF == "ok" { ok = 1 }
                $1 == "io.containerd.grpc.v1" && $2 == "cri" && $NF == "ok" { ok = 1 }
                END { exit(ok ? 0 : 1) }
            '; then
                echo "[ok] containerd CRI plugin active ($(containerd_version))"
                return 0
            fi
            sleep 1
        done
        echo "[ERROR] containerd CRI runtime plugin is not active (kubeadm would fail with unknown service runtime.v1.RuntimeService)" >&2
    fi
    if command -v ctr >/dev/null 2>&1; then
        echo "--- ctr plugins ls (cri) ---" >&2
        ctr plugins ls 2>&1 | grep -i 'cri' >&2 || true
    fi
    if [ -f /etc/containerd/config.toml ]; then
        echo "--- /etc/containerd/config.toml (disabled_plugins/cri) ---" >&2
        grep -nE 'disabled_plugins|cri' /etc/containerd/config.toml >&2 | head -n 20 || true
    fi
    if command -v journalctl >/dev/null 2>&1; then
        echo "--- journalctl -u containerd (cri/errors) ---" >&2
        journalctl -u containerd -n 100 --no-pager 2>/dev/null \
            | grep -iE 'failed to load plugin|cri|level=(error|fatal)' | tail -n 10 >&2 || true
    fi
    return 1
}

# ---------- 节点准备公共函数（init 与 node-prep 共用） ----------

# 节点名即 k8s Node 名：云镜像默认主机名全一样，第二个 worker join 会撞 Node 对象；
# k8s-ops.sh drain/uncordon 也按 Node 名操作。幂等：已同名则跳过
set_hostname() {
    local hostname="$1"
    [ -n "$hostname" ] || return 0
    [[ "$hostname" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
        || die "hostname must be a lowercase DNS name (letters/digits/dots/hyphens): '$hostname'"
    if [ "$(hostname)" = "$hostname" ]; then
        echo "hostname already '$hostname', unchanged"
    else
        hostnamectl set-hostname "$hostname"
        echo "[ok] hostname set to '$hostname' (this becomes the k8s Node name)"
    fi
}

# ---------- node-prep: worker/次节点前置（hostname + swap），控制面由 init 覆盖 ----------
do_node_prep() {
    need_root "$@"
    local hostname="" disable_swap=0
    while [ $# -gt 0 ]; do
        case $1 in
            -n|--hostname) hostname=$2; shift ;;
            --disable-swap) disable_swap=1 ;;
            *) die "node-prep: unknown option $1 (supported: -n NAME, --disable-swap)" ;;
        esac
        shift
    done
    set_hostname "$hostname"
    if [ "$disable_swap" -eq 1 ]; then
        disable_swap_permanent
    fi
    # join preflight 硬性要求 ip_forward=1 + bridge-nf-call（与 master init 同款内核前置）
    k8s_kernel_sysctl
    # CNI 插件二进制（新版 flannel 清单不再自带 install-cni，缺失会让所有
    # 非 hostNetwork Pod 卡在 ContainerCreating）
    cni_binaries
}

# ---------- 集群内地址豁免代理（kubeadm/kubectl 专用） ----------
# kubeadm/kubectl 是 Go 工具，会读 http(s)_proxy 环境变量；集群网段/节点地址
# 走外网代理必然失败（代理路由不回内网）。SSH 会话的环境是连接建立时注入的，
# 之后改 /etc/environment 不会刷新——这里直接 export，不依赖会话状态。
# CIDR 写法 Go 系原生支持。
export_kube_noproxy() {
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"
    export no_proxy="$np" NO_PROXY="$np"
}

# ---------- 节点准备公共函数（init 与 node-prep 共用） ----------

# k8s 内核前置：overlay/br_netfilter 模块 + ip_forward/bridge-nf-call（join preflight
# 硬性要求 ip_forward=1，worker 侧 node-prep 与 master 侧 init 共用）
k8s_kernel_sysctl() {
    modprobe overlay 2>/dev/null || true
    modprobe br_netfilter 2>/dev/null || true
    cat > /etc/sysctl.d/k8s.conf <<EOF
net.bridge.bridge-nf-call-iptables  = 1
net.bridge.bridge-nf-call-ip6tables = 1
net.ipv4.ip_forward                 = 1
EOF
    sysctl --system >/dev/null 2>&1 || true
    echo "[ok] kernel prep: overlay/br_netfilter modules + ip_forward=1 + bridge-nf-call (join preflight ready)"
}

# kubeadm init 失败时的现场诊断：静态 Pod 起不来最常见是 pause 镜像拉取失败，
# 表现为 wait-control-plane / create ClusterRoleBinding: context deadline exceeded
dump_kube_init_diag() {
    echo "--- crictl pods ---" >&2
    crictl pods 2>&1 | tail -n 10 >&2 || true
    echo "--- crictl ps -a ---" >&2
    crictl ps -a 2>&1 | tail -n 20 >&2 || true
    local pod cid
    for pod in kube-apiserver kube-controller-manager kube-scheduler etcd; do
        cid=$(crictl ps -a 2>/dev/null | awk -v p="$pod" '$0 ~ p { print $1; exit }') || true
        if [ -n "$cid" ]; then
            echo "--- crictl logs $pod (tail) ---" >&2
            crictl logs --tail 20 "$cid" 2>&1 >&2 || true
        fi
    done
    echo "--- pause images (crictl images) ---" >&2
    crictl images 2>/dev/null | grep -i pause >&2 || true
    echo "--- config.toml sandbox/registry ---" >&2
    grep -nE 'sandbox|pinned_images|config_path|registry\.mirrors' /etc/containerd/config.toml 2>/dev/null | head -n 20 >&2 || true
    echo "--- journalctl -u kubelet (tail) ---" >&2
    journalctl -u kubelet -n 30 --no-pager 2>/dev/null >&2 || true
}

# ---------- cni: 网络插件（flannel 默认 / calico 生产可选） ----------
# pod 网段来源: -c 显式 > 集群实际值(kubeadm-config CM / 节点 podCIDR) > 默认 10.244.0.0/16。
# 自动读集群是为了跟 init -c 对齐——让用户手填必然出现两边不一致的坑
cluster_pod_cidr() {
    local kcidr
    kcidr=$(kubectl -n kube-system get cm kubeadm-config \
        -o jsonpath='{.data.ClusterConfiguration}' 2>/dev/null \
        | grep -E '^[[:space:]]*podSubnet:' | awk '{print $2}' | head -n1) || true
    [ -n "$kcidr" ] \
        || kcidr=$(kubectl get nodes -o jsonpath='{.items[0].spec.podCIDR}' 2>/dev/null) || true
    printf '%s' "$kcidr"
}
