# 跨片段常量：deb.sh / rhel.sh 读取
# shellcheck disable=SC2034
K8S_SERIES_DEFAULT="1.37"
PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10"
IMAGE_REPO="registry.aliyuncs.com/google_containers"
# ctr 拉镜像走的是 ctr 进程自己的环境（客户端出网，不吃 daemon 的 drop-in）；
# 从这里读代理注入 ctr 命令——不用会话里的环境变量（GUI 长连接是连接建立时的旧快照，
# apply 之后不会刷新，见 setup-proxy.sh / AGENTS.md）
ENV_PROXY_FILE="${ENV_PROXY_FILE:-/etc/environment}"
# S4 供应链：CNI 清单钉 release tag + SHA256 校验，不跟 master（上游未验证的改动
# 会被 kubectl apply 直接带进集群）。三个源（官方 raw / gitee / ghfast）对同一 tag
# 服务相同字节，2027-01-01 实测哈希一致；换 tag 时必须同步更新哈希（verify_
# manifest_sha256 发现无哈希会拒绝执行，见下面的函数）。
# 顶层常量：保留供后续 CNI 安装与 gen-parity 名单校验
# shellcheck disable=SC2034
CNI_URL="https://raw.githubusercontent.com/flannel-io/flannel/v0.29.0/Documentation/kube-flannel.yml"
CNI_FLANNEL_TAG="v0.29.0"
CNI_FLANNEL_SHA256="ce6648c9361be12c2fd9e6fc0d9bdce1905bc73d619bc8e8ff426737c6b29415"
# 固定 tag 而非 master：清单随版本变，生产环境要可复现；v3.32 起 CALICO_IPV4POOL_CIDR
# 块默认注释，do_cni 里做了放开+改网段的兼容处理
# 跨片段常量：deb.sh / rhel.sh 的 do_cni 读取
# shellcheck disable=SC2034
CNI_CALICO_TAG="v3.33.0"
CNI_CALICO_SHA256="2de8f47595fb9c41b3f47d7b767a1f8e72ecf84057af834738ff12689a234da5"
CALICO_URL="https://raw.githubusercontent.com/projectcalico/calico/${CNI_CALICO_TAG}/manifests/calico.yaml"

# 钉住哈希的读取口：环境变量 CNI_SHA256_FLANNEL / CNI_SHA256_CALICO 可覆盖
# （bats 桩 curl 落盘的是测试夹具字节，测试把夹具哈希报进来——生产环境没有这两个
# 环境变量，走钉住的常量；与 K8S_MANIFEST_TMP / APT_PROC_DIR 等测试接缝同款）
cni_expected_sha256() { # $1=flannel|calico -> 哈希（未钉时输出空）
    case $1 in
        flannel) printf '%s' "${CNI_SHA256_FLANNEL:-$CNI_FLANNEL_SHA256}" ;;
        calico)  printf '%s' "${CNI_SHA256_CALICO:-$CNI_CALICO_SHA256}" ;;
        *) return 1 ;;
    esac
}

# CNI 清单校验：下载完成后、sed 改写前调用（改写会动字节，校验必须在前）。
# 哈希不匹配 -> 删掉清单并 die；未钉哈希（维护者升 tag 忘了更新表）同样拒绝。
verify_manifest_sha256() { # $1=清单文件 $2=flannel|calico
    local f=$1 plugin=$2 expect actual
    expect=$(cni_expected_sha256 "$plugin")
    [ -n "$expect" ] \
        || die "no SHA256 pinned for the $plugin manifest - pin one in common.sh before installing (supply chain)"
    # 不写 command -v x >/dev/null 2>&1（log-gaps 的 swallow/full 指标）；[ -n "$(command -v ...)" ] 同义
    [ -n "$(command -v sha256sum)" ] || die "sha256sum not found - cannot verify the $plugin manifest"
    # sha256sum 失败（清单被并发删掉等）actual 为空，走下面的 mismatch 分支报错
    actual=$(sha256sum "$f" | awk '{print $1}') || :
    if [ "$actual" != "$expect" ]; then
        log_try "remove tampered manifest" rm -f "$f"
        die "manifest checksum mismatch for $plugin (expected $expect, got $actual) - \
possible tampering or tag drift; manifest deleted, NOT applied"
    fi
}

# ---------- 包索引刷新 stamp（deb/rhel 公共） ----------
# GUI 远端执行是「每个操作一次独立脚本运行」：进程内的新鲜标记活不过单次运行，
# 每个操作都会重付一次全量刷新。stamp 文件记录上次成功刷新的 epoch（秒），
# TTL 内的后续操作（连跑队列、管理页连续动作、升级链）直接跳过刷新；
# 显式刷新（换源/加仓库后）成功会重写 stamp 自然续期。
# 写入失败按「未记录」处理（fail-open：下个操作重新刷新，只多刷不漏刷）。
stamp_write() { # $1=stamp 文件
    [ -n "$1" ] || return 0
    date +%s > "$1" || return 0
}
stamp_fresh() { # $1=stamp 文件 $2=TTL 秒 -> 0=新鲜（可跳过刷新）
    [ -n "$1" ] && [ -f "$1" ] || return 1
    local now ts age
    now=$(date +%s) || return 1
    read -r ts < "$1" || return 1
    case "$ts" in ''|*[!0-9]*) return 1 ;; esac   # 空/损坏内容按不新鲜处理
    age=$((now - ts))
    [ "$age" -ge 0 ] && [ "$age" -lt "$2" ]       # 未来时间戳（时钟回拨）按不新鲜处理
}

# 调试模式: sudo DEBUG=1 bash <本脚本> <action> ...
if [ "${DEBUG:-0}" = "1" ]; then
    set -x
fi

die() {
    echo "[ERROR] $*" >&2
    log_on_die "$@"
    exit 1
}
trap 'on_error $? "$BASH_COMMAND" "$LINENO"' ERR

# 可选参数仅用于失败提示里回显命令；主流程不传参
# shellcheck disable=SC2120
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
# 会报 unknown service runtime.v1.RuntimeService）；基础门槛 >= 1.7。
# 分档（台账 §6 P1）：上游对 containerd 1.x 的支持只到 K8s 1.35——节点已装
# kubeadm minor >= 1.36 时要求 >= 2.0（返回 1，调用方走 containerd.io=2.x 升级路径）。
# $CONTAINERD_REQ_DESC：当前生效的门槛描述（提示文案引用）；
# $CONTAINERD_EOL_WARN：放行已 EOL 的 1.x 线时置非空，调用方可打 [warn]。
containerd_version_ok() {
    local v major minor k8s_ver k8s_minor
    CONTAINERD_REQ_DESC=">= 1.7"
    CONTAINERD_EOL_WARN=""
    v=$(containerd_version)
    [ -n "$v" ] || return 1
    major=${v%%.*}
    minor=${v#*.}; minor=${minor%%.*}
    [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1
    (( major > 1 || (major == 1 && minor >= 7) )) || return 1
    if [ "$major" -eq 1 ]; then
        # kubeadm 在场时按其 minor 分档：1.36+ 只配 containerd 2.x
        if command -v kubeadm >/dev/null 2>&1 \
            && k8s_ver=$(kubeadm version -o short 2>/dev/null | sed 's/^v//') \
            && k8s_minor=$(printf '%s' "$k8s_ver" | awk -F. '{print $2}') \
            && [[ "$k8s_minor" =~ ^[0-9]+$ ]] \
            && [ "$k8s_minor" -ge 36 ]; then
            CONTAINERD_REQ_DESC=">= 2.0 (kubeadm $k8s_ver requires containerd 2.x)"
            return 1
        fi
        CONTAINERD_EOL_WARN="containerd 1.x is EOL upstream (k8s >= 1.36 needs containerd 2.x); plan an upgrade"
    fi
    return 0
}

# containerd 统一使用 certs.d/<registry>/hosts.toml 机制（config_path 机制）：
#   * 所有 registry 段的 config_path 必须指向 certs_dir，不能为空（空了 hosts.toml 不生效）
#   * containerd 2.x 里 config_path 非空与旧式 registry.mirrors 互斥（会报
#     `mirrors` cannot be set when `config_path` is provided，导致 CRI 不可用），
#     因此把遗留的 registry.mirrors 段整体移除（迁移由 migrate_containerd_mirrors 先做）
enable_containerd_certs_d() {
    local cfg="$1" certs_dir="$2"
    # 先记下 CRI 插件大版本：下面的 awk 会删掉旧式 mirror 段，事后就认不出了
    local plugin_key='io.containerd.grpc.v1.cri'
    grep -q 'io.containerd.cri.v1.images' "$cfg" && plugin_key='io.containerd.cri.v1.images'
    awk -v certs="$certs_dir" '
        function is_registry_header(s) {
            return s ~ /^[[:space:]]*\[.*\.registry\][[:space:]]*$/
        }
        function is_mirror_header(s) {
            return s ~ /^[[:space:]]*\[.*\.registry\.mirrors\.[^]]*\][[:space:]]*$/
        }
        /^[[:space:]]*\[/ {
            if (in_reg && !seen_cfg) {
                print "  config_path = \"" certs "\""
            }
            seen_cfg = 0
            if (is_mirror_header($0)) {
                in_mirror = 1
                in_reg = 0
                next
            }
            in_mirror = 0
            in_reg = is_registry_header($0)
            print
            next
        }
        in_mirror { next }
        in_reg && /^[[:space:]]*config_path[[:space:]]*=/ {
            match($0, /^[[:space:]]*/)
            print substr($0, RSTART, RLENGTH) "config_path = \"" certs "\""
            seen_cfg = 1
            next
        }
        { print }
        END {
            if (in_reg && !seen_cfg) {
                print "  config_path = \"" certs "\""
            }
        }
    ' "$cfg" > "$cfg.tmp" && mv "$cfg.tmp" "$cfg"
    # 模板里若没有 registry 段，按大版本补一个（已有段已在上面原地补 config_path，避免重复表）
    if ! grep -Eq '^[[:space:]]*\[.*\.registry\][[:space:]]*$' "$cfg"; then
        cat >> "$cfg" <<EOF

[plugins."$plugin_key".registry]
  config_path = "$certs_dir"
EOF
    fi
    echo "[ok] containerd config_path -> $certs_dir (certs.d mechanism)"
}

# 写 certs.d/<host>/hosts.toml（增量：已有文件一律不覆盖，保护用户/私服接入步骤的配置）
# $1=certs_dir $2=host $3=server 上游 $4...=端点 URL（可多个，按序回退）
# 可选环境变量 CERTS_SKIP_VERIFY_HOSTS：空格分隔的 host:port，命中端点时写 skip_verify = true
write_certs_d_hosts() {
    local certs_dir="$1" host="$2" server="$3"; shift 3
    local dir="$certs_dir/$host"
    local f="$dir/hosts.toml"
    [ -f "$f" ] && { echo "[info] $f already exists, keeping it"; return 0; }
    local ep seen=" " ep_host skip_hosts="${CERTS_SKIP_VERIFY_HOSTS:-}"
    mkdir -p "$dir"
    {
        echo "# generated by setup-registry-client.sh"
        echo "server = \"$server\""
        for ep in "$@"; do
            [ -n "$ep" ] || continue
            ep="${ep%/}"
            case "$seen" in *" $ep "*) continue ;; esac
            seen="$seen$ep "
            echo ""
            echo "[host.\"$ep\"]"
            echo '  capabilities = ["pull", "resolve"]'
            ep_host="${ep#*://}"
            ep_host="${ep_host%%/*}"
            if [ -n "$skip_hosts" ]; then
                case " $skip_hosts " in
                    *" $ep_host "*) echo '  skip_verify = true' ;;
                esac
            fi
        done
    } > "$f"
    echo "[ok] containerd hosts.toml -> $f"
}

# 把旧式 config.toml 的 registry.mirrors."<host>" 迁移到 certs.d/<host>/hosts.toml，
# 再由 enable_containerd_certs_d 删除旧式段；已有 hosts.toml 不覆盖。
# endpoint 数组支持单行或多行写法，host 支持单/双引号；旧 registry.configs.<host>.tls 的
# insecure_skip_verify = true 会迁移为对应端点的 skip_verify = true。
migrate_containerd_mirrors() {
    local cfg="$1" certs_dir="$2"
    grep -q 'registry\.mirrors\.' "$cfg" || return 0
    local rows host endpoint
    rows=$(awk -v sq="'" '
        function flush_buf(   s) {
            if (buf == "") return
            gsub(sq, "\"", buf)
            while (match(buf, /"[^"]*"/)) {
                s = substr(buf, RSTART, RLENGTH)
                gsub(/"/, "", s)
                if (s != "") print cur_host "\t" s
                buf = substr(buf, RSTART + RLENGTH)
            }
            buf = ""
        }
        /^[[:space:]]*\[/ {
            if (in_ep) { flush_buf(); in_ep = 0 }
            in_sec = 0
            if ($0 ~ /^[[:space:]]*\[.*registry\.mirrors\.[^]]+\][[:space:]]*$/) {
                h = $0
                sub(/^.*registry\.mirrors\./, "", h)
                sub(/\][[:space:]]*$/, "", h)
                gsub(sq, "", h)
                gsub(/"/, "", h)
                cur_host = h
                in_sec = 1
            }
            next
        }
        in_sec && !in_ep && $0 ~ /^[[:space:]]*endpoint[[:space:]]*=/ {
            buf = $0
            sub(/^[^=]*=[[:space:]]*/, "", buf)
            if (index(buf, "[") > 0) {
                sub(/^\[/, "", buf)
                if (index(buf, "]") > 0) {
                    sub(/\].*$/, "", buf)
                } else {
                    in_ep = 1
                }
            }
            if (!in_ep) flush_buf()
            next
        }
        in_ep {
            b = $0
            if (index(b, "]") > 0) {
                sub(/\].*$/, "", b)
                buf = buf " " b
                in_ep = 0
                flush_buf()
            } else {
                buf = buf " " b
            }
        }
    ' "$cfg")
    if [ -z "$rows" ]; then
        echo "[warn] legacy registry.mirrors found in $cfg but no endpoint could be parsed; leaving it untouched" >&2
        return 1
    fi
    local skip_hosts
    skip_hosts=$(awk -v sq="'" '
        /^[[:space:]]*\[/ {
            in_tls = 0
            if ($0 ~ /^[[:space:]]*\[.*registry\.configs\.[^]]+\.tls\][[:space:]]*$/) {
                h = $0
                sub(/^.*registry\.configs\./, "", h)
                sub(/\.tls\][[:space:]]*$/, "", h)
                gsub(sq, "", h)
                gsub(/"/, "", h)
                tls_host = h
                in_tls = 1
            }
            next
        }
        in_tls && /^[[:space:]]*insecure_skip_verify[[:space:]]*=[[:space:]]*true/ { print tls_host }
    ' "$cfg" | tr '\n' ' ')
    local CERTS_SKIP_VERIFY_HOSTS="$skip_hosts"
    echo "[info] migrating legacy registry.mirrors sections to $certs_dir"
    local cur_host="" eps=() server
    while IFS=$'\t' read -r host endpoint; do
        [ -n "$host" ] || continue
        if [ -n "$cur_host" ] && [ "$cur_host" != "$host" ]; then
            server="https://$cur_host"
            [ "$cur_host" = "docker.io" ] && server="https://registry-1.docker.io"
            write_certs_d_hosts "$certs_dir" "$cur_host" "$server" "${eps[@]}"
            eps=()
        fi
        cur_host="$host"
        eps+=("$endpoint")
    done <<< "$rows"
    if [ -n "$cur_host" ]; then
        server="https://$cur_host"
        [ "$cur_host" = "docker.io" ] && server="https://registry-1.docker.io"
        write_certs_d_hosts "$certs_dir" "$cur_host" "$server" "${eps[@]}"
    fi
}

# 校验 CRI v1 runtime API 确实可用：kubeadm preflight 会通过 runtime.v1.RuntimeService
# 连接 containerd，版本过旧（<1.6 只有 v1alpha2）、插件被禁用或加载失败都会报
# "unknown service runtime.v1.RuntimeService"。优先用 crictl 直接打 CRI（与 kubeadm 同路径），
# 没装 cri-tools 时退回 ctr 插件表（且只认 runtime 插件，不能拿 images 插件当通过）。
verify_containerd_cri() {
    local endpoint="unix:///var/run/containerd/containerd.sock"
    local out=""
    if command -v crictl >/dev/null 2>&1; then
        local cri_err=""
        for _ in 1 2 3 4 5 6 7 8 9 10; do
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
        for _ in 1 2 3 4 5 6 7 8 9 10; do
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

# ctr 2.x 拉镜像时带 --hosts-dir 读 containerd 的 hosts.toml（私服/加速器）；
# 老版本 ctr 不认该旗标时退回直连原仓库。成功时静默，失败时把真实报错透传到 stderr。
ctr_pull_with_hosts() { # $1=镜像引用 $2=http(s)_proxy $3=no_proxy
    local ref=$1 sp=$2 np=$3 certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
    local out="" rc=0 choice
    local -a pull_opts=() env_args=(no_proxy="$np" NO_PROXY="$np")
    [ -n "$sp" ] && env_args=(http_proxy="$sp" https_proxy="$sp" "${env_args[@]}")
    for choice in "--hosts-dir $certs_dir" ""; do
        pull_opts=()
        if [ -n "$choice" ]; then
            read -r -a pull_opts <<< "$choice"
        fi
        rc=0
        out=$(env "${env_args[@]}" ctr -n k8s.io images pull "${pull_opts[@]}" "$ref" 2>&1) || rc=$?
        if [ "$rc" -eq 0 ] || ! printf '%s\n' "$out" | grep -qE 'unknown flag|flag provided but not defined'; then
            break
        fi
    done
    if [ "$rc" -ne 0 ]; then
        printf '%s\n' "$out" >&2
    fi
    return "$rc"
}

# 预拉 pause 并打上配置/kubeadm 会用到的名字（do_containerd_config 调用）。
# $1=pause_ref（config.toml/kubeadm 侧的完整引用）$2=pause_src（实际拉取的上游引用）
# 拉取由 ctr **客户端**出网（不吃 daemon 的 drop-in）——所以这里从 /etc/environment
# 现读代理注入 ctr 命令（会话变量可能是 apply 之前建立的旧快照，不可靠）。
# 拉取报错不能吞：预拉失败是 init/节点 NotReady 的常见根因，[warn] 里必须带出
# ctr 的真实报错；网络抖动自动重试 3 次，最终失败必须返回非零让批量步骤判失败。
prepull_pause_image() {
    local pause_ref="$1" pause_src="$2"
    command -v ctr >/dev/null 2>&1 || return 0
    [ -n "$pause_src" ] || return 0
    # ctr 是独立进程，拉取走它自己的环境：会话变量可能是旧快照（apply 之前建立的
    # GUI 长连接不会刷新），所以直接从 /etc/environment 现读现注入本条命令。
    # 旧版 do_runtime 有这一步（apt_proxy_url + export），0.1 重构时一度丢失，
    # 导致无直连机器首次配置 containerd 时 pause 预拉必失败
    local sys_proxy=""
    if [ -r "$ENV_PROXY_FILE" ]; then
        sys_proxy=$(grep -m1 -E '^https_proxy=' "$ENV_PROXY_FILE" || true)
        [ -n "$sys_proxy" ] || sys_proxy=$(grep -m1 -E '^http_proxy=' "$ENV_PROXY_FILE" || true)
        sys_proxy="${sys_proxy#*=}"
        sys_proxy="${sys_proxy%\"}"; sys_proxy="${sys_proxy#\"}"
        sys_proxy="${sys_proxy%\'}"; sys_proxy="${sys_proxy#\'}"
    fi
    # no_proxy 同理：基线（RFC1918 / .svc）+ 环境文件里的，pause 指向内网私服时才不会被送进代理
    local np="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local" sn=""
    if [ -r "$ENV_PROXY_FILE" ]; then
        sn=$(grep -m1 -E '^no_proxy=' "$ENV_PROXY_FILE" || true)
        sn=$(printf '%s' "${sn#*=}" | tr -d '"\047')
    fi
    [ -n "$sn" ] && np="$np,$sn"
    local pull_err="" pull_log="/tmp/setup-pause-pull-$$.log"
    if ! ctr -n k8s.io images inspect "$pause_src" >/dev/null 2>&1; then
        if [ -n "$sys_proxy" ]; then
            echo "[info] pause pull via proxy from $ENV_PROXY_FILE (ctr does not use the daemon's drop-in)"
            log_net "pause image pull" retry_run_to "$pull_log" "pause image pull" \
                ctr_pull_with_hosts "$pause_src" "$sys_proxy" "$np" || true
        else
            log_net "pause image pull" retry_run_to "$pull_log" "pause image pull" \
                ctr_pull_with_hosts "$pause_src" "" "$np" || true
        fi
        pull_err=$(cat "$pull_log" 2>/dev/null || true)
        rm -f "$pull_log"
    fi
    if ctr -n k8s.io images tag "$pause_src" "$pause_ref" 2>/dev/null; then
        [ "$pause_ref" != "$PAUSE_IMAGE" ] && \
            ctr -n k8s.io images tag "$pause_src" "$PAUSE_IMAGE" >/dev/null 2>&1 || true
        echo "[ok] pause pre-pulled and tagged: $pause_ref"
        return 0
    fi
    echo "[warn] pause pre-pull failed (tag $pause_ref); kubelet may fail to start control-plane pods" >&2
    if [ -n "$pull_err" ]; then
        printf '%s\n' "$pull_err" | tail -n 3 | sed 's/^/    /' >&2
    fi
    echo "       the pull runs in the ctr client (not the containerd daemon); its proxy comes" >&2
    echo "       from $ENV_PROXY_FILE - written by 'proxy apply'. Check that file and the proxy" >&2
    echo "       service, then re-run containerd-config, or pull manually:" >&2
    echo "         ctr -n k8s.io images pull $pause_src" >&2
    return 1
}

# ---------- 节点准备公共函数（init 与 node-prep 共用） ----------

# /etc/hosts 是否已有映射：wip="*" 匹配任意非 127.0.0.1/::1 的 IP；
# 否则要求首字段精确等于 wip。路径可用 HOSTS_FILE 覆盖（测试用）
hosts_has_mapping() {
    local wip="$1" hostname="$2" hosts_file="${3:-${HOSTS_FILE:-/etc/hosts}}"
    [ -f "$hosts_file" ] || return 1
    awk -v wip="$wip" -v wh="$hostname" '
        /^[[:space:]]*#/ { next }
        { sub(/#.*/, "")
          if ($1 == "127.0.0.1" || $1 == "::1") next
          if (wip == "*" || $1 == wip)
              for (i = 2; i <= NF; i++) if ($i == wh) found = 1 }
        END { exit(found ? 0 : 1) }
    ' "$hosts_file"
}

# 幂等补本机 /etc/hosts 自解析：已有指向该主机名的非 localhost 行就不动
# （尊重用户/前面步骤手工写的 IP 映射）；Fedora/云镜像常只有 localhost 行，
# 改名后本机解析不到自己，kubeadm/kubelet 会告警甚至异常。
ensure_self_hosts_entry() {
    local hostname="$1" ip="" hosts_file="${HOSTS_FILE:-/etc/hosts}"
    [ -n "$hostname" ] && [ "$hostname" != "localhost" ] || return 0
    [ -f "$hosts_file" ] || return 0
    if hosts_has_mapping "*" "$hostname" "$hosts_file"; then
        return 0
    fi
    # 本机主 IP 取默认路由 src；无路由（如未完成静态 IP 配置）时退回 127.0.1.1
    if command -v ip >/dev/null 2>&1; then
        ip=$(ip -4 -o route get 1.1.1.1 2>/dev/null \
            | awk '{ for (i = 1; i <= NF; i++) if ($i == "src") { print $(i+1); exit } }') || true
    fi
    [ -n "$ip" ] || ip="127.0.1.1"
    printf '%s %s\n' "$ip" "$hostname" >> "$hosts_file"
    echo "[ok] /etc/hosts self-resolution added: $ip $hostname"
}

# ---------- hosts-add: 批量写入集群节点 /etc/hosts 解析 ----------
# 用法: hosts-add 'IP1 host1' 'IP2 host2' ... 或传一整段多行文本
# （每行一条 'IP 主机名 [别名...]'；GUI 的文本参数会整体 shell_quote 成一个参数）
# 幂等：同名旧行（含 127.0.1.1）移除后按新映射重写，localhost 行与其它条目不动
do_hosts_add() {
    need_root
    local hosts_file="${HOSTS_FILE:-/etc/hosts}"
    [ -f "$hosts_file" ] || : > "$hosts_file"
    local -a pairs=()
    local arg line ip h seen=" " f
    for arg in "$@"; do
        while IFS= read -r line; do
            [ -n "${line//[[:space:]]/}" ] || continue
            read -r -a f <<< "$line"
            [ "${#f[@]}" -ge 2 ] || die "hosts-add: expected 'IP HOSTNAME', got: '$line'"
            ip="${f[0]}"
            [[ "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || die "hosts-add: invalid IP '$ip'"
            for h in "${f[@]:1}"; do
                [[ "$h" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
                    || die "hosts-add: invalid hostname '$h'"
                case " $seen " in *" $ip $h "*) continue ;; esac
                seen+="$ip $h "
                pairs+=("$ip $h")
            done
        done <<< "$arg"
    done
    [ "${#pairs[@]}" -gt 0 ] || die "hosts-add: no entries given"
    local managed="" pair
    for pair in "${pairs[@]}"; do
        managed+="${pair#* }"$'\n'
    done
    local bak="$hosts_file.k8s-bak" tmp
    cp -a "$hosts_file" "$bak"
    tmp=$(mktemp)
    MANAGED="$managed" awk '
        BEGIN { n = split(ENVIRON["MANAGED"], names, "\n"); for (i = 1; i <= n; i++) if (names[i] != "") want[names[i]] = 1 }
        /^[[:space:]]*#/ { print; next }
        {
            line = $0; sub(/#.*/, "", line)
            nf = split(line, fields, /[[:space:]]+/)
            drop = 0
            if (nf >= 2 && fields[1] != "127.0.0.1" && fields[1] != "::1") {
                for (i = 2; i <= nf; i++) if (want[fields[i]]) { drop = 1; break }
            }
            if (!drop) print $0
        }
    ' "$hosts_file" > "$tmp"
    local added=0
    for pair in "${pairs[@]}"; do
        ip="${pair%% *}"; h="${pair#* }"
        if hosts_has_mapping "$ip" "$h" "$tmp"; then
            continue
        fi
        printf '%s\n' "$pair" >> "$tmp"
        added=$((added + 1))
    done
    cat "$tmp" > "$hosts_file"
    rm -f "$tmp"
    echo "[ok] /etc/hosts synced (${#pairs[@]} mappings, $added added; backup: $bak)"
}

# 节点名即 k8s Node 名：云镜像默认主机名全一样，第二个 worker join 会撞 Node 对象；
# k8s-ops.sh drain/uncordon 也按 Node 名操作。幂等：已同名则跳过。
# hostnamectl 在 SSH+sudo / 精简镜像 / 容器里可能因为缺 systemd-hostnamed 或 D-Bus
# 失败，回退写 /etc/hostname + hostname，并校验实际生效，防止静默留下 localhost。
set_hostname() {
    local hostname="$1" hn_err=""
    [ -n "$hostname" ] || return 0
    [[ "$hostname" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] \
        || die "hostname must be a lowercase DNS name (letters/digits/dots/hyphens): '$hostname'"
    if [ "$(hostname)" = "$hostname" ]; then
        echo "hostname already '$hostname', unchanged"
    else
        if ! { hn_err=$(hostnamectl set-hostname "$hostname" 2>&1) \
            && [ "$(hostname)" = "$hostname" ]; }; then
            if [ -n "$hn_err" ]; then
                echo "[warn] hostnamectl: $hn_err" >&2
            fi
            echo "[warn] hostnamectl did not apply '$hostname'; falling back to /etc/hostname + hostname" >&2
            printf '%s\n' "$hostname" > "${HOSTNAME_FILE:-/etc/hostname}"
            hostname "$hostname"
        fi
        [ "$(hostname)" = "$hostname" ] \
            || die "failed to set hostname to '$hostname' (hostnamectl and /etc/hostname fallback both failed)"
        echo "[ok] hostname set to '$hostname' (this becomes the k8s Node name)"
    fi
    ensure_self_hosts_entry "$hostname"
}

# ---------- node-prep: worker/次节点前置（hostname + swap），控制面由 init 覆盖 ----------
do_node_prep() {
    need_root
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

# 把 /opt/cni/bin 的插件镜像到 containerd CRI 生效的 cni.bin_dir。
# 两者不是一回事：kubelet/CNI 约定在 /opt/cni/bin，但 CRI 插件路径由 config.toml
# 的 bin_dir 决定——发行版自带配置常指向别处（Fedora 包默认 /usr/libexec/cni）。
# cni_binaries 只保证 /opt/cni/bin 时，CRI 照样找不到插件：所有非 hostNetwork Pod
# 卡 ContainerCreating，报 failed to find plugin "flannel" in path [/usr/libexec/cni/]
# （f2/f3 实测）。往已配置目录加文件不需要重启 containerd，kubelet 下次建 sandbox
# 即生效；bin_dir 未配置（containerd 上游默认就是 /opt/cni/bin）或与目标一致时不动作。
mirror_cni_to_bin_dir() {
    local conf="${CONTAINERD_CONFIG:-/etc/containerd/config.toml}"
    [ -f "$conf" ] || return 0
    local dir
    # awk 全量读入（exit 保证无 SIGPIPE）且恒退出 0，无匹配时 dir 为空即可，不必吞错；
    # 只取 bin_dir 行第一个引号串的内层（路径可能含空格，不能按词切）
    dir=$(awk '/bin_dir[ \t]*=/ && match($0, /"[^"]+"/) { print substr($0, RSTART+1, RLENGTH-2); exit }' "$conf")
    [ -n "$dir" ] || return 0
    local target="${CNI_BIN_DIR:-/opt/cni/bin}"
    if [ "$dir" = "$target" ]; then return 0; fi
    if [ -e "$dir/loopback" ]; then return 0; fi
    mkdir -p "$dir"
    local f
    for f in "$target"/*; do
        if [ -e "$f" ]; then
            cp -a "$f" "$dir/"
        fi
    done
    if [ -e "$dir/loopback" ]; then
        echo "[ok] cni binaries mirrored -> $dir (containerd CRI bin_dir)"
    else
        echo "[warn] cni bin_dir $dir has no plugins (source $target empty?)"
    fi
    return 0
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

# ---------- 安全基线（S1）：apiserver 审计日志 / kubelet readOnlyPort=0 ----------
# 与 scripts/k8s-ops.sh 的 harden 动作同口径（单文件分发，各带一份）：
#   * 审计策略写到 /etc/kubernetes/audit/audit-policy.yaml（已存在不覆盖，尊重自定义）
#   * kube-apiserver 静态 Pod 清单补 --audit-log-* / --audit-policy-file，
#     并挂 hostPath /etc/kubernetes/audit 与 /var/log/kubernetes。改之前备份、原地覆写保留权限；
#     改完等 kubelet 重建的 apiserver 恢复应答，起不回来就放回备份——一次加固不能把控制面打停
#   * kubelet config.yaml 显式写 readOnlyPort: 0（改了才重启 kubelet）
#   * 不动 --anonymous-auth：kubelet 对 apiserver 的启动/存活/就绪探针都不带凭据，关掉匿名访问后
#     探针拿到 401，kubelet 会反复杀 apiserver（2027-01-01 真机踩到，Event 原文
#     "Startup probe failed: … statuscode: 401" / "failed startup probe, will be restarted"；
#     kubeadm #3174 同一个问题）。匿名用户默认只能读健康检查和 /version（RBAC
#     system:public-info-viewer），暴露面本来就小，不值得拿控制面的命去换。
ensure_k8s_audit_policy() {
    local etc="${K8S_ETC_DIR:-/etc/kubernetes}"
    local dir="$etc/audit" f="$etc/audit/audit-policy.yaml"
    mkdir -p "$dir"
    if [ -s "$f" ]; then
        echo "[ok] audit policy exists: $f"
        return 0
    fi
    cat > "$f" <<'EOF'
apiVersion: audit.k8s.io/v1
kind: Policy
omitStages:
- RequestReceived
rules:
- level: Metadata
EOF
    K8S_HARDEN_CHANGED=1
    echo "[ok] wrote audit policy: $f"
    return 0
}

patch_kube_apiserver_manifest() { # $1=manifest（默认 ${K8S_ETC_DIR:-/etc/kubernetes}/manifests/kube-apiserver.yaml）
    local m="${1:-${K8S_ETC_DIR:-/etc/kubernetes}/manifests/kube-apiserver.yaml}"
    K8S_APISERVER_PATCHED=0
    if [ ! -f "$m" ]; then
        echo "[warn] kube-apiserver manifest not found: $m (skip apiserver hardening)" >&2
        return 1
    fi
    local tmp="$m.tmp.$$" bdir="${K8S_MANIFEST_BACKUP_DIR:-/var/backups/kubernetes-manifests}"
    if ! awk '
        { line[NR] = $0 }
        END {
            n = NR
            if (n == 0) { print "[warn] empty kube-apiserver manifest" > "/dev/stderr"; exit 1 }
            mount_start = 0; vol_start = 0; anchor = 0; all = ""
            for (i = 1; i <= n; i++) {
                l = line[i]
                all = all "\n" l
                if (l ~ /^[[:space:]]*- kube-apiserver[[:space:]]*$/) anchor = i
                if (l ~ /^[[:space:]]*volumeMounts:[[:space:]]*$/) mount_start = i
                if (l ~ /^[[:space:]]*volumes:[[:space:]]*$/) vol_start = i
            }
            if (anchor == 0) {
                print "[warn] command anchor (- kube-apiserver) not found in manifest" > "/dev/stderr"
                exit 1
            }
            # 已有的 volumeMounts / volumes 条目（按 section 识别，避免误判）
            sec = ""; sec_ind = 0
            for (i = 1; i <= n; i++) {
                l = line[i]
                if (i == mount_start) { sub(/[^[:space:]].*/, "", l); sec = "mount"; sec_ind = length(l); continue }
                if (i == vol_start) { sub(/[^[:space:]].*/, "", l); sec = "vol"; sec_ind = length(l); continue }
                if (sec == "") continue
                match(l, /^[[:space:]]*/); ind = RLENGTH
                if (l ~ /^[[:space:]]*[A-Za-z_][A-Za-z0-9_-]*:/ && ind <= sec_ind) { sec = ""; continue }
                if (sec == "mount") {
                    if (l ~ /name:[[:space:]]*audit-policy([[:space:]]|$)/) have_mp = 1
                    if (l ~ /name:[[:space:]]*audit-logs([[:space:]]|$)/) have_ml = 1
                } else {
                    if (l ~ /name:[[:space:]]*audit-policy([[:space:]]|$)/) have_vp = 1
                    if (l ~ /name:[[:space:]]*audit-logs([[:space:]]|$)/) have_vl = 1
                }
            }
            if ((!have_mp || !have_vp) && mount_start == 0) {
                print "[warn] manifest has no volumeMounts: section for the audit policy" > "/dev/stderr"
                exit 1
            }
            if ((!have_ml || !have_vl) && vol_start == 0) {
                print "[warn] manifest has no volumes: section for the audit log" > "/dev/stderr"
                exit 1
            }
            key[1] = "--audit-log-path=";           val[1] = "--audit-log-path=/var/log/kubernetes/audit.log"
            key[2] = "--audit-log-maxage=";         val[2] = "--audit-log-maxage=30"
            key[3] = "--audit-log-maxbackup=";      val[3] = "--audit-log-maxbackup=10"
            key[4] = "--audit-log-maxsize=";        val[4] = "--audit-log-maxsize=100"
            key[5] = "--audit-policy-file=";        val[5] = "--audit-policy-file=/etc/kubernetes/audit/audit-policy.yaml"
            nm = 0
            for (k = 1; k <= 5; k++) if (index(all, key[k]) == 0) missing[++nm] = val[k]
            for (i = 1; i <= n; i++) {
                l = line[i]
                print l
                if (i == anchor) {
                    sub(/[^[:space:]].*/, "", l); ind = l
                    for (k = 1; k <= nm; k++) print ind "- " missing[k]
                }
                if (i == mount_start && (!have_mp || !have_ml)) {
                    sub(/[^[:space:]].*/, "", l); ind = l
                    if (!have_mp) {
                        print ind "- mountPath: /etc/kubernetes/audit"
                        print ind "  name: audit-policy"
                        print ind "  readOnly: true"
                    }
                    if (!have_ml) {
                        print ind "- mountPath: /var/log/kubernetes"
                        print ind "  name: audit-logs"
                    }
                }
                if (i == vol_start && (!have_vp || !have_vl)) {
                    sub(/[^[:space:]].*/, "", l); ind = l
                    if (!have_vp) {
                        print ind "- hostPath:"
                        print ind "    path: /etc/kubernetes/audit"
                        print ind "    type: DirectoryOrCreate"
                        print ind "  name: audit-policy"
                    }
                    if (!have_vl) {
                        print ind "- hostPath:"
                        print ind "    path: /var/log/kubernetes"
                        print ind "    type: DirectoryOrCreate"
                        print ind "  name: audit-logs"
                    }
                }
            }
        }
    ' "$m" > "$tmp"; then
        rm -f "$tmp"
        echo "[warn] failed to patch kube-apiserver manifest: $m" >&2
        return 1
    fi
    # 不用 cmp（最小镜像可能没装 diffutils）：两边按字符串比，$(…) 天然去掉尾部换行
    if [ "$(cat "$tmp")" = "$(cat "$m")" ]; then
        rm -f "$tmp"
        echo "[ok] kube-apiserver hardening already in place"
        return 0
    fi
    # 备份放在 manifests 目录之外（kubelet 只认 .yaml/.yml/.json，但没必要让它看见）；备不了就不动清单
    if ! mkdir -p "$bdir"; then
        rm -f "$tmp"
        echo "[warn] cannot create backup dir $bdir - kube-apiserver manifest left untouched" >&2
        return 1
    fi
    K8S_APISERVER_BACKUP="$bdir/kube-apiserver-$(date +%Y%m%d-%H%M%S).yaml"
    if ! cp -p "$m" "$K8S_APISERVER_BACKUP"; then
        rm -f "$tmp"
        echo "[warn] cannot back up $m - kube-apiserver manifest left untouched" >&2
        return 1
    fi
    # 原地覆写而不是 mv：保留清单的属主/权限/SELinux 上下文（kubeadm 写的是 root 600）
    cat "$tmp" > "$m"
    rm -f "$tmp"
    K8S_APISERVER_PATCHED=1
    K8S_HARDEN_CHANGED=1
    echo "[ok] hardened kube-apiserver manifest: $m (backup: $K8S_APISERVER_BACKUP)"
    return 0
}

# 由 apply_k8s_hardening 经 log_cmd 调用：起止/耗时/心跳记一次，超时只 [warn] 一次（别把探针逐次包起来，
# 等 150s 会刷出 50 行 warn）。清单变更后等 kubelet 重建 apiserver 并恢复应答；上限 K8S_HARDEN_WAIT（默认 150s）
wait_k8s_apiserver_back() {
    local wait="${K8S_HARDEN_WAIT:-150}" settle="${K8S_HARDEN_SETTLE:-25}" t=0 next=30 code
    case "$wait" in ''|*[!0-9]*) wait=150 ;; esac
    case "$settle" in ''|*[!0-9]*) settle=25 ;; esac
    # K8S_HARDEN_WAIT=0：不等待也不校验（bats 套件用；真机上别关，改坏了清单要靠这里回滚）
    [ "$wait" -gt 0 ] || return 0
    if [ -z "$(command -v curl)" ]; then
        echo "[info] curl not found - skipping the kube-apiserver readiness check"
        return 0
    fi
    # 刚改完清单时旧容器还在应答：先给 kubelet 一点时间动手，再开始等「回来」
    sleep "$settle"
    while [ "$t" -lt "$wait" ]; do
        # 探针不带凭据：任何 HTTP 应答都算 apiserver 活着（200/401/403），000 或 curl 失败才是没起来。
        # stderr 不并进 code：curl 的告警混进来会让「非空且不是 000」被当成活着
        code=$(curl -sk -o /dev/null -m 5 -w '%{http_code}' --noproxy '*' \
            "https://127.0.0.1:${K8S_APISERVER_PORT:-6443}/readyz") || code=""
        if [ -n "$code" ] && [ "$code" != "000" ]; then
            echo "[ok] kube-apiserver is back on port ${K8S_APISERVER_PORT:-6443} (${t}s)"
            return 0
        fi
        sleep 3
        t=$((t + 3))
        if [ "$t" -ge "$next" ]; then
            echo "[info] still waiting for kube-apiserver (${t}s/${wait}s)"
            next=$((next + 30))
        fi
    done
    return 1
}

ensure_kubelet_readonly_port() {
    local cfg="${KUBELET_CONFIG:-/var/lib/kubelet/config.yaml}"
    KUBELET_READONLY_CHANGED=0
    if [ ! -f "$cfg" ]; then
        echo "[warn] kubelet config not found: $cfg (skip readOnlyPort hardening)" >&2
        return 1
    fi
    if grep -qE '^[[:space:]]*readOnlyPort:[[:space:]]*0[[:space:]]*$' "$cfg"; then
        echo "[ok] kubelet readOnlyPort=0 already set"
        return 0
    fi
    if grep -qE '^[[:space:]]*readOnlyPort:' "$cfg"; then
        sed -i -E 's/^([[:space:]]*)readOnlyPort:.*/\1readOnlyPort: 0/' "$cfg"
    else
        printf '\nreadOnlyPort: 0\n' >> "$cfg"
    fi
    KUBELET_READONLY_CHANGED=1
    K8S_HARDEN_CHANGED=1
    echo "[ok] kubelet readOnlyPort=0 written to $cfg"
    return 0
}

apply_k8s_hardening() {
    local k8s_etc="${K8S_ETC_DIR:-/etc/kubernetes}" rc=0 m
    K8S_HARDEN_CHANGED=0
    K8S_APISERVER_PATCHED=0
    ensure_k8s_audit_policy || rc=1
    m="$k8s_etc/manifests/kube-apiserver.yaml"
    if patch_kube_apiserver_manifest "$m"; then
        if [ "${K8S_APISERVER_PATCHED:-0}" = "1" ] \
            && ! log_cmd "wait for kube-apiserver after the manifest change" wait_k8s_apiserver_back; then
            echo "[ERROR] kube-apiserver did not answer within ${K8S_HARDEN_WAIT:-150}s after the manifest change" >&2
            if [ -n "${K8S_APISERVER_BACKUP:-}" ] && [ -f "${K8S_APISERVER_BACKUP:-}" ]; then
                cat "$K8S_APISERVER_BACKUP" > "$m"
                echo "[info] restored the previous kube-apiserver manifest from $K8S_APISERVER_BACKUP" >&2
            fi
            rc=1
        fi
    else
        rc=1
    fi
    if ensure_kubelet_readonly_port; then
        if [ "${KUBELET_READONLY_CHANGED:-0}" = "1" ]; then
            local swaps="${KUBELET_SWAPS_FILE:-/proc/swaps}" swap_on=0
            if [ -r "$swaps" ] && [ "$(awk 'NR > 1 && $1 != "" { c++ } END { print c+0 }' "$swaps")" -gt 0 ] \
                && ! grep -qE '^[[:space:]]*failSwapOn:[[:space:]]*false' "${KUBELET_CONFIG:-/var/lib/kubelet/config.yaml}"; then
                swap_on=1
            fi
            if [ "$swap_on" = "1" ]; then
                # 重启注定失败（kubelet 拒绝 swap on）：保留旧进程，提示手工先关 swap 再重启
                echo "[warn] kubelet config updated but NOT restarted: swap is on (kubelet would fail to start); run 'swapoff -a' then 'systemctl restart kubelet'" >&2
                rc=1
            else
                log_try "restart kubelet (readOnlyPort=0)" systemctl restart kubelet
                if ! systemctl is-active --quiet kubelet; then
                    echo "[warn] kubelet did not come back after restart (journalctl -u kubelet)" >&2
                    rc=1
                fi
            fi
        fi
    else
        rc=1
    fi
    return "$rc"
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
        # awk 读完全部输入再 END 输出（提前 exit 会让 crictl 收 SIGPIPE 141，pipefail 下中止脚本）
        cid=$(crictl ps -a 2>/dev/null | awk -v p="$pod" '$0 ~ p && !found { print $1; found = 1 }') || true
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
    # 控制面容器集体消失且容器日志为空时，优先怀疑低内存机器被 OOM Killer 清场；
    # dmesg 受限（kernel.dmesg_restrict/无输出）时用 journalctl -k 兜底，
    # 两边都干净就明说"不是内存压力"，排查时少一条弯路。
    echo "--- kernel OOM check ---" >&2
    local oom_out=""
    oom_out=$(dmesg -T 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -n 5) || true
    if [ -z "$oom_out" ]; then
        oom_out=$(journalctl -k --no-pager -n 200 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process' | tail -n 5) || true
    fi
    if [ -n "$oom_out" ]; then
        printf '%s\n' "$oom_out" >&2
    else
        echo "(no OOM records - static pods did not die from memory pressure)" >&2
    fi
}

# ---------- precheck: init 前的只读环境预检 ----------
# 不改配置/不写文件/不装包；把镜像仓库、CRI、本地 pause、代理 drop-in 等
# 环境问题在 kubeadm init 之前暴露出来，失败时明确“这是环境问题而非脚本问题”。
# 返回 0 = 无阻塞项（可有 [warn]），1 = 有 [fail] 阻塞项。

# 探测已有控制面是否真的可用（只读、限时、绕过代理）:
# 有 admin.conf 且 apiserver /readyz 可响应 → 视为已初始化完成的正常集群；
# 只有残留文件但探测失败 → 视为半途/失效状态，才提示 reset。
cluster_ready_probe() { # $1=kubeconfig 路径
    local kc=$1
    [ -r "$kc" ] || return 1
    command -v kubectl >/dev/null 2>&1 || return 1
    if command -v timeout >/dev/null 2>&1; then
        NO_PROXY='*' no_proxy='*' timeout 6 \
            kubectl --kubeconfig "$kc" --request-timeout=3s get --raw=/readyz >/dev/null 2>&1
    else
        NO_PROXY='*' no_proxy='*' \
            kubectl --kubeconfig "$kc" --request-timeout=3s get --raw=/readyz >/dev/null 2>&1
    fi
}

do_precheck() {
    need_root
    local fails=0 warns=0 proxy="" cfg="" dropin=""
    local sandbox_ref="" imgs="" present=0 img rel name tag full url mcode
    local hdrs code auth realm service tj mtok attempt
    local img_ok=0 img_fail=0 swap_out="" free_mb="" ntp="" se="" ipfwd=""
    local repo_host repo_path pause_repo pause_tag k8s_etc cri_out

    echo "== Environment precheck (setup script v$VERSION, READ-ONLY) =="
    echo "Nothing is changed by this step. [fail] items are environment/network/registry problems, not a script bug."

    precheck_load_proxy || true
    log_env_proxy "precheck"
    proxy="${PRECHECK_PROXY:-}"
    if [ -n "$proxy" ]; then
        export http_proxy="$proxy" https_proxy="$proxy"
        echo "[ok] download proxy from system config: $proxy"
    else
        echo "[info] no system download proxy configured (using ambient environment)"
    fi

    if command -v kubeadm >/dev/null 2>&1; then
        echo "[ok] kubeadm present ($(kubeadm version -o short 2>/dev/null || true))"
    else
        echo "[fail] kubeadm not found (run the k8s install step first)"
        fails=$((fails + 1))
    fi
    if command -v kubectl >/dev/null 2>&1; then
        echo "[ok] kubectl present"
    else
        echo "[fail] kubectl not found (run the k8s install step first)"
        fails=$((fails + 1))
    fi

    if ! command -v containerd >/dev/null 2>&1; then
        echo "[fail] containerd not found (run the containerd-install step first)"
        fails=$((fails + 1))
    elif ! containerd_version_ok; then
        echo "[fail] containerd $(containerd_version) is too old (need $CONTAINERD_REQ_DESC; run containerd-install step)"
        fails=$((fails + 1))
    else
        echo "[ok] containerd $(containerd_version) ($CONTAINERD_REQ_DESC)"
        [ -n "${CONTAINERD_EOL_WARN:-}" ] && echo "[warn] $CONTAINERD_EOL_WARN"
        if cri_out=$(verify_containerd_cri 2>&1); then
            echo "[ok] containerd CRI runtime active"
        else
            echo "[fail] containerd CRI runtime not usable (run containerd-config step; check journalctl -u containerd)"
            printf '%s\n' "$cri_out" | tail -n 6 | sed 's/^/    /'
            fails=$((fails + 1))
        fi
    fi

    if command -v swapon >/dev/null 2>&1; then
        swap_out=$(LC_ALL=C swapon --show 2>/dev/null || true)
        if [ -n "$swap_out" ]; then
            echo "[warn] swap is ON - keep --disable-swap selected for init (or run node-prep --disable-swap)"
            warns=$((warns + 1))
        else
            echo "[ok] swap is OFF"
        fi
    else
        echo "[warn] swapon not available; cannot check swap state"
        warns=$((warns + 1))
    fi

    if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        echo "[warn] firewalld is active - RHEL family needs --disable-firewall (or open required ports)"
        warns=$((warns + 1))
    else
        echo "[ok] firewalld not active"
    fi
    if command -v getenforce >/dev/null 2>&1; then
        se=$(getenforce 2>/dev/null || true)
        if [ "$se" = "Enforcing" ]; then
            echo "[warn] SELinux is Enforcing - RHEL family needs --selinux-permissive (or a suitable policy)"
            warns=$((warns + 1))
        else
            echo "[ok] SELinux: ${se:-unknown}"
        fi
    fi

    k8s_etc="${K8S_ETC_DIR:-/etc/kubernetes}"
    if [ -e "$k8s_etc/admin.conf" ] || [ -e "$k8s_etc/manifests/kube-apiserver.yaml" ]; then
        if cluster_ready_probe "$k8s_etc/admin.conf"; then
            echo "[info] existing active cluster in $k8s_etc (control plane reachable; init already done - skip init, or run reset -y only if you intend to destroy and re-init)"
        else
            echo "[fail] previous cluster state found in $k8s_etc but control plane is unreachable (run reset -y before re-init)"
            fails=$((fails + 1))
        fi
    else
        echo "[ok] no existing control-plane state in $k8s_etc"
    fi

    if command -v sysctl >/dev/null 2>&1; then
        ipfwd=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || true)
        if [ "$ipfwd" = "1" ]; then
            echo "[ok] net.ipv4.ip_forward = 1"
        else
            echo "[warn] net.ipv4.ip_forward=${ipfwd:-unknown} (init applies kernel sysctl before kubeadm)"
            warns=$((warns + 1))
        fi
    fi
    if command -v timedatectl >/dev/null 2>&1; then
        ntp=$(timedatectl show -p NTPSynchronized --value 2>/dev/null || true)
        if [ "$ntp" = "yes" ]; then
            echo "[ok] system clock synchronized (NTP)"
        else
            echo "[warn] system clock not reported synchronized (check chrony/timesyncd)"
            warns=$((warns + 1))
        fi
    fi

    cfg="${CONTAINERD_CONFIG:-/etc/containerd/config.toml}"
    dropin="${CONTAINERD_PROXY_DROPIN:-/etc/systemd/system/containerd.service.d/proxy.conf}"
    if [ -n "$proxy" ]; then
        if [ -r "$dropin" ] && grep -q 'EnvironmentFile' "$dropin" 2>/dev/null; then
            echo "[ok] containerd proxy drop-in present: $dropin"
        else
            echo "[warn] system proxy configured but containerd proxy drop-in missing ($dropin; run 'proxy containerd' action only if CRI needs outbound internet)"
            warns=$((warns + 1))
        fi
    fi

    if [ ! -r "$cfg" ]; then
        echo "[fail] containerd config not readable: $cfg (run containerd-config step first)"
        fails=$((fails + 1))
    else
        sandbox_ref=$(awk -v sq="'" '
            function clean(s) {
                sub(/^[[:space:]]*[^=]*=[[:space:]]*/, "", s)
                gsub("\"", "", s)
                gsub(sq, "", s)
                sub(/[[:space:]]*(#.*)?$/, "", s)
                return s
            }
            /^[[:space:]]*(sandbox_image|sandbox)[[:space:]]*=/ { print clean($0); exit }
        ' "$cfg")
        if [ -z "$sandbox_ref" ]; then
            echo "[warn] sandbox image not found in $cfg (using $PAUSE_IMAGE)"
            sandbox_ref="$PAUSE_IMAGE"
            warns=$((warns + 1))
        fi
        echo "[info] containerd sandbox = $sandbox_ref"

        if command -v ctr >/dev/null 2>&1; then
            imgs=$(ctr -n k8s.io images ls -q 2>/dev/null || true)
        fi
        if [ -n "$imgs" ] && awk -v r="$sandbox_ref" '$0 == r { f = 1 } END { exit(f ? 0 : 1) }' <<< "$imgs"; then
            present=1
        fi
        if [ "$present" -eq 0 ] && command -v crictl >/dev/null 2>&1; then
            pause_repo="${sandbox_ref%:*}"
            pause_tag="${sandbox_ref##*:}"
            if crictl images 2>/dev/null | awk -v r="$pause_repo" -v t="$pause_tag" '$1 == r && $2 == t { f = 1 } END { exit(f ? 0 : 1) }'; then
                present=1
            fi
        fi
        if [ "$present" -eq 1 ]; then
            echo "[ok] pause image present locally: $sandbox_ref"
        else
            echo "[fail] pause image not present locally: $sandbox_ref (run containerd-config step to pre-pull/tag it; kubelet cannot create sandboxes)"
            fails=$((fails + 1))
        fi

        certs_dir="${CONTAINERD_CERTS_DIR:-/etc/containerd/certs.d}"
        if ! awk -v sq="'" '
            /^[[:space:]]*\[/ { in_reg = ($0 ~ /^[[:space:]]*\[.*\.registry\][[:space:]]*$/) }
            in_reg && /^[[:space:]]*config_path[[:space:]]*=/ {
                line = $0
                sub(/^[^=]*=[[:space:]]*/, "", line)
                sub(/[[:space:]]*(#.*)?$/, "", line)
                gsub(/"/, "", line)
                gsub(sq, "", line)
                if (line != "") ok = 1
            }
            END { exit(ok ? 0 : 1) }
        ' "$cfg"; then
            echo "[fail] containerd config_path not enabled (certs.d/*/hosts.toml would not work; run containerd-config step)"
            fails=$((fails + 1))
        elif [ -f "$certs_dir/docker.io/hosts.toml" ] && grep -q '^\[host\.' "$certs_dir/docker.io/hosts.toml"; then
            echo "[ok] docker.io mirror configured in $certs_dir/docker.io/hosts.toml"
        else
            echo "[fail] no docker.io mirror in $certs_dir/docker.io/hosts.toml (run k8s-registry-accelerator / 设置公共加速器 first; flannel/smoke nginx/busybox cannot pull)"
            fails=$((fails + 1))
        fi
    fi

    repo_host="${IMAGE_REPO%%/*}"
    if [ "$repo_host" = "$IMAGE_REPO" ]; then repo_path=""; else repo_path="${IMAGE_REPO#*/}"; fi
    hdrs=$(curl -sS -D - -o /dev/null --connect-timeout 4 --max-time 8 "https://${repo_host}/v2/" 2>/dev/null || true)
    code=$(printf '%s\n' "$hdrs" | awk 'toupper($1) ~ /^HTTP\// { c = $2 } END { print c }')
    case "$code" in
        200|401)
            echo "[ok] registry reachable: https://${repo_host}/v2/ (HTTP $code)"
            auth=$(printf '%s\n' "$hdrs" | tr -d '\r' | awk 'tolower($1) == "www-authenticate:" { sub(/^[^:]*:[[:space:]]*/, ""); print }')
            realm=""
            service=""
            case "$auth" in
                *[Bb][Ee][Aa][Rr][Ee][Rr]*)
                    realm=$(printf '%s' "$auth" | sed -n 's/.*realm="\([^"]*\)".*/\1/p')
                    service=$(printf '%s' "$auth" | sed -n 's/.*service="\([^"]*\)".*/\1/p')
                    ;;
            esac
            if command -v kubeadm >/dev/null 2>&1; then
                imgs=$(kubeadm config images list --image-repository "$IMAGE_REPO" 2>/dev/null || true)
                if [ -z "$imgs" ]; then
                    echo "[warn] cannot list kubeadm images (kubeadm config images list returned empty)"
                    warns=$((warns + 1))
                else
                    img_ok=0
                    img_fail=0
                    while IFS= read -r img; do
                        case "$img" in
                            "$IMAGE_REPO"/*) ;;
                            *) continue ;;
                        esac
                        rel="${img#"$IMAGE_REPO"/}"
                        name="${rel%:*}"
                        tag="${rel##*:}"
                        if [ "$name" = "$rel" ] || [ -z "$name" ] || [ -z "$tag" ]; then
                            continue
                        fi
                        full="${repo_path:+$repo_path/}$name"
                        url="https://${repo_host}/v2/${full}/manifests/${tag}"
                        # 首次失败常是瞬态抖动：代理握手慢 → token 抓取超时 → 裸请求必 401，
                        # 被误判成「镜像不可用」（现场：7 张里 1 张 401，重跑就好）。
                        # 除 404（镜像确实不存在）外都重取 token 再试一次；
                        # token 没拿到时不裸请求——registry 对无鉴权请求必回 401，纯属噪音。
                        mcode=""
                        attempt=0
                        while :; do
                            mtok=""
                            if [ -n "$realm" ] && [ -n "$service" ]; then
                                tj=$(curl -sS --connect-timeout 3 --max-time 6 \
                                    "${realm}?service=${service}&scope=repository:${full}:pull" 2>/dev/null || true)
                                mtok=$(printf '%s' "$tj" | sed -n 's/.*"token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
                                [ -n "$mtok" ] || mtok=$(printf '%s' "$tj" | sed -n 's/.*"access_token"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')
                            fi
                            if [ -n "$mtok" ]; then
                                mcode=$(curl -sS -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $mtok" \
                                    --connect-timeout 3 --max-time 6 "$url" 2>/dev/null || true)
                            elif [ -n "$realm" ] && [ -n "$service" ]; then
                                mcode=""
                            else
                                mcode=$(curl -sS -o /dev/null -w '%{http_code}' \
                                    --connect-timeout 3 --max-time 6 "$url" 2>/dev/null || true)
                            fi
                            case "$mcode" in
                                200|206|301|302|307) break ;;
                                404) break ;;
                                *) ;;    # 401/000/5xx/空(token 没拿到)：视为瞬态，重试
                            esac
                            if [ "$attempt" -ge 1 ]; then break; fi
                            attempt=$((attempt + 1))
                            echo "[info] $img: first check failed (${mcode:-token fetch failed}), retrying once"
                            sleep 1
                        done
                        case "$mcode" in
                            200|206|301|302|307)
                                img_ok=$((img_ok + 1))
                                ;;
                            *)
                                if [ -z "$mcode" ]; then
                                    echo "[fail] registry image unavailable: $img (bearer token fetch failed after retry; transient proxy/registry issue - re-run precheck)"
                                elif [ "$mcode" = 401 ]; then
                                    echo "[fail] registry image unavailable: $img (manifest HTTP 401 even with a fresh token; registry/auth issue - re-run precheck)"
                                else
                                    echo "[fail] registry image unavailable: $img (manifest HTTP $mcode)"
                                fi
                                img_fail=$((img_fail + 1))
                                ;;
                        esac
                    done <<< "$imgs"
                    if [ "$img_fail" -gt 0 ]; then
                        fails=$((fails + img_fail))
                        echo "[fail] $img_fail of $((img_ok + img_fail)) kubeadm images unreachable at $IMAGE_REPO (registry/proxy issue, not a script bug; retry later or fix proxy)"
                    elif [ "$img_ok" -gt 0 ]; then
                        echo "[ok] all $img_ok kubeadm images reachable at $IMAGE_REPO"
                    else
                        echo "[warn] kubeadm image list had no $IMAGE_REPO entries; skipped image manifest check"
                        warns=$((warns + 1))
                    fi
                fi
            fi
            ;;
        *)
            echo "[fail] registry unreachable: https://${repo_host}/v2/ (HTTP ${code:-000}; check proxy/network or retry later)"
            fails=$((fails + 1))
            ;;
    esac

    free_mb=$(df -Pm /var/lib/containerd 2>/dev/null | awk 'END { print $4 }' || true)
    case "${free_mb:-}" in
        ''|*[!0-9]*)
            echo "[warn] cannot read free space under /var/lib/containerd"
            warns=$((warns + 1))
            ;;
        *)
            if [ "$free_mb" -lt 1024 ]; then
                echo "[warn] low free space on /var/lib/containerd: ${free_mb}MB (kubeadm images need ~300MB+)"
                warns=$((warns + 1))
            else
                echo "[ok] free space on /var/lib/containerd: ${free_mb}MB"
            fi
            ;;
    esac

    echo ""
    if [ "$fails" -gt 0 ]; then
        echo "ENVIRONMENT CHECK FAILED ($fails fail, $warns warn): fix the [fail] items above first."
        echo "These are environment/network/registry problems, not a script bug. Re-run init after fixing."
        # 这是预期失败结论，不是脚本异常：摘掉 ERR trap，避免打印 aborted/failed command
        trap - ERR
        return 1
    fi
    if [ "$warns" -gt 0 ]; then
        echo "ENVIRONMENT CHECK PASSED WITH WARNINGS ($warns warn)"
    else
        echo "ENVIRONMENT CHECK PASSED"
    fi
    return 0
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
