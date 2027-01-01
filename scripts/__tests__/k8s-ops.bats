#!/usr/bin/env bats
# k8s-ops.sh 的单元测试：dnf/yum 代际识别、exclude 绕过旗标、install_k8s_pkgs/drain 的命令拼装、
# workload-on/off 与无集群凭据的 smoke-test 失败路径。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh k8s-ops（WSL 下需已装 bats）

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script k8s-ops.sh

export FAKE_DNF_VERSION
# 假 command -v 查询表，供被测脚本读取
# shellcheck disable=SC2034
FAKE_CMDS="dnf"
PKG=dnf

stub dnf <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_DNF_VERSION:-4.20.0}"
EOF
# Fedora 41+ 的 yum 是 dnf5 的兼容别名，同样要有版本输出
stub yum <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_DNF_VERSION:-4.20.0}"
EOF

@test "t_dnf_excl_dnf4" {
    PKG=dnf
    FAKE_DNF_VERSION="4.20.0"
    run_fn dnf_excl
    assert_eq "--disableexcludes=kubernetes" "$OUT" "dnf4 uses disableexcludes"
}

@test "t_dnf_excl_dnf5" {
    PKG=dnf
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn dnf_excl
    assert_eq "--setopt=disable_excludes=kubernetes" "$OUT" "dnf5 uses setopt"
}

@test "t_dnf_excl_yum_on_dnf5" {
    PKG=yum
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn dnf_excl
    assert_eq "--setopt=disable_excludes=kubernetes" "$OUT" "yum alias on dnf5 uses setopt"
    PKG=dnf
}

@test "t_dnf_excl_yum_on_dnf4" {
# 被测 dnf_excl 读取的全局变量
# shellcheck disable=SC2034
    PKG=yum
    FAKE_DNF_VERSION="4.20.0"
    run_fn dnf_excl
    assert_eq "--disableexcludes=kubernetes" "$OUT" "yum alias on dnf4 keeps dnf4 flag"
}

# ---------- 控制面兼跑业务 workload-on / workload-off ----------
# 桩环境：id=0（过 need_root）、hostname=node1、KUBECONFIG 已设（过 setup_kube）、
# kubectl 按参数分派：jsonpath 查询回 FAKE_TAINTS，taint 写日志

stub_workload_env() {
    stub id <<'EOF'
#!/usr/bin/env bash
echo "0"
EOF
    stub hostname <<'EOF'
#!/usr/bin/env bash
echo "node1"
EOF
    stub kubectl <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *jsonpath*) echo "${FAKE_TAINTS:-}"; exit 0 ;;
esac
if [ "$1" = "taint" ]; then
    echo "taint $*" >> "$TMP_DIR/taint.log"
fi
exit 0
EOF
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
}

@test "t_workload_on_tainted_removes_and_changed" {
    stub_workload_env
    rm -f "$TMP_DIR/taint.log"
    FAKE_TAINTS="node-role.kubernetes.io/control-plane:NoSchedule" run_fn do_workload_on
    assert_eq 0 "$RC" "去污点成功 rc 0"
    assert_contains "[STATUS] changed" "$OUT" "有污点 → changed"
    assert_contains "control-plane:NoSchedule-" "$(cat "$TMP_DIR/taint.log")" "去掉 control-plane 污点"
}

@test "t_workload_on_untainted_skips" {
    stub_workload_env
    rm -f "$TMP_DIR/taint.log"
    run_fn do_workload_on
    assert_contains "[STATUS] skipped" "$OUT" "无污点 → skipped（幂等）"
    assert_contains "already allows workloads" "$OUT" "提示已开启"
    assert_eq "" "$(cat "$TMP_DIR/taint.log" 2>/dev/null || echo)" "无污点时不应调用 taint"
}

@test "t_workload_off_untainted_adds_and_changed" {
    stub_workload_env
    rm -f "$TMP_DIR/taint.log"
    run_fn do_workload_off
    assert_eq 0 "$RC" "重加污点成功 rc 0"
    assert_contains "[STATUS] changed" "$OUT" "无污点 → changed"
    assert_contains "control-plane:NoSchedule:NoSchedule" "$(cat "$TMP_DIR/taint.log")" "加回 control-plane 污点"
}

@test "t_workload_off_tainted_skips" {
    stub_workload_env
    rm -f "$TMP_DIR/taint.log"
    FAKE_TAINTS="node-role.kubernetes.io/control-plane:NoSchedule" run_fn do_workload_off
    assert_contains "[STATUS] skipped" "$OUT" "已有污点 → skipped（幂等）"
    assert_eq "" "$(cat "$TMP_DIR/taint.log" 2>/dev/null || echo)" "已有污点时不应调用 taint"
}

@test "t_smoke_test_without_kube_credentials_fails_cleanly" {
    # id=0（过 need_root）、kubectl 走假查询表（过 setup_kube 的 command -v），
    # 但 KUBECONFIG 未设且 admin.conf 不存在 → 应清晰报错而非半路乱跑。
    # K8S_ADMIN_CONF 指向不存在路径，避免宿主机真实集群凭据干扰。
    stub id <<'EOF'
#!/usr/bin/env bash
echo "0"
EOF
    K8S_ADMIN_CONF="$TMP_DIR/no-admin.conf" FAKE_CMDS="dnf kubectl" FAKE_ONLY=1 run_fn do_smoke_test
    assert_eq 1 "$RC" "无集群凭据 → 清晰失败"
    assert_contains "kubectl credentials not found" "$ERR" "报错指明缺凭据"
}

# ---------- SC2046 修复后的命令拼装 ----------

@test "t_install_k8s_pkgs_quotes_dnf_excl_as_single_arg" {
    # 被测 install_k8s_pkgs / dnf_excl 读取的全局变量
    # shellcheck disable=SC2034
    PKG=dnf
    FAKE_DNF_VERSION="4.20.0"
    stub dnf <<'EOF'
#!/usr/bin/env bash
case "$1" in
    --version) printf '%s\n' "${FAKE_DNF_VERSION:-4.20.0}"; exit 0 ;;
esac
for a in "$@"; do echo "[$a]" >> "$TMP_DIR/dnf-args.log"; done
exit 0
EOF
    rm -f "$TMP_DIR/dnf-args.log"
    run_fn install_k8s_pkgs 1.38.0 kubelet kubectl
    assert_eq 0 "$RC" "install_k8s_pkgs rc 0"
    assert_contains "[--disableexcludes=kubernetes]" "$(cat "$TMP_DIR/dnf-args.log")" \
        "exclude 绕过旗标作为单个参数传递"
    assert_contains "[kubelet-1.38.0]" "$(cat "$TMP_DIR/dnf-args.log")" "包名带版本"
    assert_contains "[kubectl-1.38.0]" "$(cat "$TMP_DIR/dnf-args.log")" "第二个包名带版本"
    # dnf5 旗标同样不含空白，加引号不会把它变成一个带空格的怪参数
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn dnf_excl
    case "$OUT" in
        *[[:space:]]*) echo "  FAIL [$BATS_TEST_DESCRIPTION] dnf_excl 输出不应含空白" >&2; return 1 ;;
    esac
}

stub_drain_env() {
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    stub hostname <<'EOF'
#!/usr/bin/env bash
echo node1
EOF
    stub kubectl <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$TMP_DIR/kubectl.log"
exit 0
EOF
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
}

@test "t_drain_force_flag_only_when_requested" {
    stub_drain_env
    rm -f "$TMP_DIR/kubectl.log"
    ASSUME=1 run_fn do_drain node1 -y
    assert_eq 0 "$RC" "drain rc 0"
    assert_eq "drain node1 --ignore-daemonsets --delete-emptydir-data --timeout=5m" \
        "$(sed -n 's/^kubectl //p' "$TMP_DIR/kubectl.log" | grep '^drain ')" \
        "--timeout=5m 常驻（PDB 卡住的 drain 显式失败，不挂死流程）；不带 --force 时没有空参数残留"
    rm -f "$TMP_DIR/kubectl.log"
    ASSUME=1 run_fn do_drain node1 --force -y
    assert_eq 0 "$RC" "drain --force rc 0"
    assert_eq "drain node1 --ignore-daemonsets --delete-emptydir-data --timeout=5m --force" \
        "$(sed -n 's/^kubectl //p' "$TMP_DIR/kubectl.log" | grep '^drain ')" \
        "--force 追加在末尾"
    run_fn do_drain node1 --bogus
    assert_eq 1 "$RC" "未知选项拒绝"
}

@test "t_status_reads_node_status_from_column2" {
    stub kubectl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "get" ] && [ "$2" = "nodes" ]; then
    if [ "$3" = "-o" ]; then
        printf 'NAME   STATUS   ROLES           AGE   VERSION\n'
        printf 'o1     Ready    control-plane   85s   v1.38.0\n'
        printf 'o2     NotReady <none>          10s   v1.38.0\n'
    else
        printf 'o1 Ready control-plane 85s v1.38.0\n'
        printf 'o2 NotReady <none> 10s v1.38.0\n'
    fi
    exit 0
fi
if [ "$1" = "get" ] && [ "$2" = "pods" ]; then
    printf 'default web 1/1 Running 0 5m\n'
    exit 0
fi
exit 0
EOF
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    printf 'kind: KubeletConfiguration\nreadOnlyPort: 0\n' > "$TMP_DIR/kubelet.yaml"
    export KUBELET_CONFIG="$TMP_DIR/kubelet.yaml"
    FAKE_ONLY=1
    FAKE_CMDS="kubectl systemctl dnf"
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    K8S_ADMIN_CONF="$TMP_DIR/no-admin.conf" run_fn do_status
    assert_eq 1 "$RC" "NotReady node makes status fail"
    assert_contains "node not Ready: o2 (NotReady)" "$OUT" "warns the NotReady node with its status"
    case "$OUT" in
        *"node not Ready: o1"*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] Ready node with role must not be warned" >&2
            return 1 ;;
    esac

    stub kubectl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "get" ] && [ "$2" = "nodes" ]; then
    if [ "$3" = "-o" ]; then
        printf 'NAME   STATUS   ROLES           AGE   VERSION\n'
        printf 'o1     Ready    control-plane   85s   v1.38.0\n'
    else
        printf 'o1 Ready control-plane 85s v1.38.0\n'
    fi
    exit 0
fi
if [ "$1" = "get" ] && [ "$2" = "pods" ]; then
    printf 'default web 1/1 Running 0 5m\n'
    exit 0
fi
exit 0
EOF
    K8S_ADMIN_CONF="$TMP_DIR/no-admin.conf" run_fn do_status
    assert_eq 0 "$RC" "all Ready -> status ok"
    assert_contains "[STATUS] ok" "$OUT" "healthy cluster returns ok"
}

# ---------- 冒烟镜像来源追踪 ----------

@test "t_smoke_hosts_mirrors_and_trace_hosts" {
    local f="$TMP_DIR/hosts.toml"
    cat > "$f" <<'EOF'
server = "https://registry-1.docker.io"

[host."http://192.168.40.9:5001"]
  capabilities = ["pull", "resolve"]

[host."http://192.168.40.9:5001"]
  capabilities = ["pull", "resolve"]

[host."https://mirror.example.com"]
  capabilities = ["pull", "resolve"]
EOF
    run_fn smoke_hosts_mirrors "$f"
    assert_eq "$(printf 'http://192.168.40.9:5001\nhttps://mirror.example.com')" "$OUT" "mirror 保序去重"
    run_fn smoke_hosts_mirrors "$TMP_DIR/missing.toml"
    assert_eq "" "$OUT" "hosts.toml 不存在时为空"

    local trace='DEBU[0000] trying host   host="http://192.168.40.9:5001"
DEBU[0000] failed to resolve -> trying host   host="https://registry-1.docker.io"
DEBU[0001] trying host   host="http://192.168.40.9:5001"'
    local hosts_tried
    hosts_tried=$(printf '%s\n' "$trace" | smoke_trace_hosts | tr '\n' ' ')
    assert_eq "http://192.168.40.9:5001 https://registry-1.docker.io " "$hosts_tried" "containerd 尝试的 host 按出现顺序去重"
}

@test "t_smoke_image_source_reports_mirror_reached" {
    mkdir -p "$TMP_DIR/certs/docker.io"
    cat > "$TMP_DIR/config.toml" <<'EOF'
[plugins."io.containerd.cri.v1.images".registry]
  config_path = "/certs"
EOF
    cat > "$TMP_DIR/certs/docker.io/hosts.toml" <<'EOF'
server = "https://registry-1.docker.io"

[host."http://192.168.40.9:5001"]
  capabilities = ["pull", "resolve"]
EOF
    stub ctr <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/ctr-args.log"
echo 'DEBU[0000] trying host   host="http://192.168.40.9:5001"' >&2
echo 'DEBU[0000] trying host   host="https://registry-1.docker.io"' >&2
exit 0
EOF
    stub curl <<'EOF'
#!/usr/bin/env bash
echo 200
EOF
    export CONTAINERD_CONFIG="$TMP_DIR/config.toml"
    export CONTAINERD_CERTS_DIR="$TMP_DIR/certs"
    export ENV_PROXY_FILE="$TMP_DIR/no-env"
    # shellcheck disable=SC2034
    FAKE_CMDS="ctr"
    FAKE_ONLY=1
    run_fn smoke_image_source
    assert_eq 0 "$RC" "rc 0"
    assert_contains "[info] docker.io mirrors (in order): http://192.168.40.9:5001" "$OUT" "列出 mirror"
    assert_contains "serves docker.io/library/nginx:1.31-alpine (manifest HTTP 200)" "$OUT" "manifest 探测成功"
    assert_contains "[ok] configured mirror reached by containerd: http://192.168.40.9:5001" "$OUT" "结论指出走私服"
    assert_contains "containerd tried hosts (in order): http://192.168.40.9:5001 https://registry-1.docker.io" "$OUT" "打印 host 顺序"
    assert_contains "images pull --hosts-dir $TMP_DIR/certs" "$(cat "$TMP_DIR/ctr-args.log")" \
        "ctr 2.x 的 --hosts-dir 是 images pull 的子命令旗标"
}

@test "t_smoke_image_source_warns_when_no_mirror" {
    mkdir -p "$TMP_DIR/certs/docker.io"
    cat > "$TMP_DIR/config.toml" <<'EOF'
config_path = "/certs"
EOF
    export CONTAINERD_CONFIG="$TMP_DIR/config.toml"
    export CONTAINERD_CERTS_DIR="$TMP_DIR/certs"
    export ENV_PROXY_FILE="$TMP_DIR/no-env"
    # shellcheck disable=SC2034
    FAKE_CMDS="ctr"
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    run_fn smoke_image_source
    assert_eq 0 "$RC" "没有 mirror 不导致函数失败"
    assert_contains '[warn] no [host.' "$OUT" "提示没配 mirror"
    assert_contains "will pull docker.io/library/nginx:1.31-alpine directly" "$OUT" "提示直连 docker.io"
}

# ---------- 冒烟等待：就绪即返回 + 不可自愈错误快失败 ----------

@test "t_smoke_wait_available_returns_immediately_when_ready" {
    stub kubectl <<'EOF'
#!/usr/bin/env bash
echo "wait $*" >> "$TMP_DIR/kubectl.log"
exit 0
EOF
    rm -f "$TMP_DIR/kubectl.log"
    run_fn smoke_wait_available k8s-smoke-hello 180
    assert_eq 0 "$RC" "ready -> rc 0"
    assert_eq 1 "$(grep -c '^wait' "$TMP_DIR/kubectl.log")" "只等一轮即返回，不空耗上限"
}

@test "t_smoke_wait_available_fails_fast_on_image_pull_backoff" {
    stub kubectl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "wait" ]; then
    echo "wait $*" >> "$TMP_DIR/kubectl.log"
    exit 1
fi
if [ "$1" = "get" ] && [ "$2" = "pods" ]; then
    printf 'ImagePullBackOff\n'
    exit 0
fi
exit 0
EOF
    rm -f "$TMP_DIR/kubectl.log"
    run_fn smoke_wait_available k8s-smoke-hello 180
    assert_eq 1 "$RC" "ImagePullBackOff -> 早退失败"
    assert_contains "[ERROR] fail-fast: ImagePullBackOff" "$ERR" "带出快失败原因"
    assert_eq 1 "$(grep -c '^wait' "$TMP_DIR/kubectl.log")" "不等满 180s"
}

@test "t_smoke_wait_available_fails_fast_on_scheduling_error" {
    stub kubectl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "wait" ]; then exit 1; fi
if [ "$1" = "get" ] && [ "$2" = "pods" ]; then exit 0; fi
if [ "$1" = "describe" ]; then
    echo '  Warning  FailedScheduling  0/1 nodes are available: 1 node(s) had taint.'
    exit 0
fi
exit 0
EOF
    run_fn smoke_wait_available k8s-smoke-hello 180
    assert_eq 1 "$RC" "调度失败 -> 早退"
    assert_contains "fail-fast: scheduling failed:" "$ERR" "带出调度失败原因"
}

@test "t_smoke_wait_available_keeps_waiting_on_progressing_state" {
    stub kubectl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "wait" ]; then
    echo "wait $*" >> "$TMP_DIR/kubectl.log"
    [ "$(grep -c '^wait' "$TMP_DIR/kubectl.log")" -ge 3 ] && exit 0
    exit 1
fi
if [ "$1" = "get" ] && [ "$2" = "pods" ]; then
    printf 'ContainerCreating\n'
    exit 0
fi
exit 0
EOF
    rm -f "$TMP_DIR/kubectl.log"
    run_fn smoke_wait_available k8s-smoke-hello 180
    assert_eq 0 "$RC" "ContainerCreating 属于进展中，不误判"
    assert_eq 3 "$(grep -c '^wait' "$TMP_DIR/kubectl.log")" "继续等到就绪"
}

@test "t_smoke_wait_available_stops_at_timeout_when_no_fatal" {
    stub kubectl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "wait" ]; then
    echo "wait $*" >> "$TMP_DIR/kubectl.log"
    exit 1
fi
exit 0
EOF
    rm -f "$TMP_DIR/kubectl.log"
    run_fn smoke_wait_available k8s-smoke-hello 4
    assert_eq 1 "$RC" "超时 -> 失败"
    assert_eq 2 "$(grep -c '^wait' "$TMP_DIR/kubectl.log")" "到上限即停止"
}

@test "t_smoke_dns_resolved_accepts_busybox_formats_and_ignores_server_line" {
    local ok1='Server:    10.96.0.10
Address:   10.96.0.10:53

Name:      kubernetes.default
Address:   10.96.0.1'
    local ok2='Server:    10.96.0.10
Address:   10.96.0.10:53

Name:      kubernetes.default
Address 1: 10.96.0.1 kubernetes.default.svc.cluster.local'
    local bad='Server:    10.96.0.10
Address:   10.96.0.10:53

;; connection timed out; no servers could be reached'
    local rc=0
    printf '%s\n' "$ok1" | smoke_dns_resolved || rc=$?
    assert_eq 0 "$rc" "Address: 10.x 解析成功"
    rc=0
    printf '%s\n' "$ok2" | smoke_dns_resolved || rc=$?
    assert_eq 0 "$rc" "Address 1: 10.x 解析成功"
    rc=0
    printf '%s\n' "$bad" | smoke_dns_resolved || rc=$?
    assert_eq 1 "$rc" "仅 Server 行不能误判成功"
}


# ============================================================
# etcd 链路（备份/校验/恢复）与升级链路
# 桩环境约定：hostname=node1；kubectl 按 $* 分派 get pods / etcdutl version /
# exec 等；etcd 静态 Pod 落在 node1。全部走桩，不碰真实集群与 /etc/kubernetes。
# ============================================================

stub_etcd_env() {
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo 0
STUBEOF
    # 脚本取节点名用 uname -n（不是 hostname），桩必须对准
    stub uname <<'STUBEOF'
#!/usr/bin/env bash
echo node1
STUBEOF
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
}

@test "t_etcd_pod_targets_local_node" {
    # HA 集群两个成员，本机 node2 命名的 etcd Pod 不能误取 node1 的——
    # 快照走 hostPath，拿到远端 Pod 会把快照写到别的节点
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo 0
STUBEOF
    stub uname <<'STUBEOF'
#!/usr/bin/env bash
echo node2
STUBEOF
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
printf 'etcd-node1   node1\netcd-node2   node2\n'
exit 0
STUBEOF
    run_fn etcd_pod
    assert_eq "etcd-node2" "$OUT" "HA 下只取本节点的 etcd Pod"
}

@test "t_snapshot_bin_in_pod_prefers_etcdutl" {
    stub_etcd_env
    # 容器内有 etcdutl（3.6+ 默认）→ 优先
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"etcdutl version"*) exit 0 ;;
    *"get pods"*) printf 'etcd-node1   node1\n'; exit 0 ;;
esac
exit 1
STUBEOF
    run_fn snapshot_bin_in_pod
    assert_eq "etcdutl" "$OUT" "容器内有 etcdutl → 优先 etcdutl"
    # 老镜像（3.5-）没有 etcdutl → 退回 etcdctl
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"etcdutl version"*) exit 127 ;;
    *"get pods"*) printf 'etcd-node1   node1\n'; exit 0 ;;
esac
exit 0
STUBEOF
    run_fn snapshot_bin_in_pod
    assert_eq "etcdctl" "$OUT" "无 etcdutl → 退回 etcdctl"
}

@test "t_etcd_backup_verifies_with_detected_binary" {
    stub_etcd_env
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"etcdutl version"*) exit 0 ;;
    *"get pods"*) printf 'etcd-node1   node1\n'; exit 0 ;;
    *"exec"*) echo "kubectl $*" >> "$RECLOG"; exit 0 ;;
esac
exit 1
STUBEOF
    # mkdir/mv/rm 都走桩：备份目录 /var/backups/k8s-etcd 不能落到真实系统
    for c in mkdir mv rm du ls; do
        stub "$c" <<STUBEOF
#!/usr/bin/env bash
echo "$c \$*" >> "\$RECLOG"
exit 0
STUBEOF
    done
    RECLOG="$TMP_DIR/backup.log"
    export RECLOG
    rm -f "$RECLOG"
    # 控制面判定（is_control_plane）看的是 admin.conf + etcd 清单是否存在，必须指向夹具：
    # 否则只在「跑测试的机器自己就是控制面」时才绿（Alma 上实测 die requires a control-plane node）。
    # mkdir 已被桩掉（不会真建目录），清单目录直接用 $TMP_DIR
    touch "$TMP_DIR/admin.conf" "$TMP_DIR/etcd.yaml"
    K8S_ADMIN_CONF="$TMP_DIR/admin.conf" K8S_MANIFESTS_DIR="$TMP_DIR" run_fn do_etcd_backup
    assert_eq 0 "$RC" "etcd-backup rc 0"
    assert_contains "etcdutl snapshot status" "$(cat "$RECLOG")" \
        "校验走探测出的 etcdutl（3.6+ 的 etcdctl 已无 snapshot status）"
}

@test "t_etcd_restore_moves_manifests_before_stopping_kubelet" {
    # 关键顺序：先移清单（kubelet 保持运行）→ 等容器退出 → 再停 kubelet。
    # 走到 ctr mount 失败即止（镜像桩返回失败），此时停服动作已发生。
    stub_etcd_env
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"etcdutl version"*) exit 0 ;;
    *"get pods"*) printf 'etcd-node1   node1\n'; exit 0 ;;
    *"exec"*) echo "kubectl $*" >> "$RECLOG"; exit 0 ;;
esac
exit 1
STUBEOF
    stub pgrep <<'STUBEOF'
#!/usr/bin/env bash
exit 1   # 模拟容器已退出
STUBEOF
    stub systemctl <<'STUBEOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$RECLOG"
exit 0
STUBEOF
    stub ctr <<'STUBEOF'
#!/usr/bin/env bash
exit 1   # mount 失败，让 restore 在停服之后、动数据之前提前结束
STUBEOF
    RECLOG="$TMP_DIR/restore.log"
    export RECLOG
    rm -f "$RECLOG"
    touch "$TMP_DIR/snapshot.db"
    # 控制面环境文件用真实 mkdir/touch 建好（mkdir 桩装上后就建不了了）；
    # etcd.yaml 要带 image 行——restore 的镜像提取走真实 grep
    mkdir -p "$TMP_DIR/manifests"
    printf '  image: registry.k8s.io/etcd:3.6.11\n' > "$TMP_DIR/manifests/etcd.yaml"
    touch "$TMP_DIR/admin.conf"
    for c in mkdir cp mv rmdir rm chmod find; do
        stub "$c" <<STUBEOF
#!/usr/bin/env bash
echo "$c \$*" >> "\$RECLOG"
# 目标落在 TMP_DIR 内的 mv/mkdir 真执行（restore 的 grep 要能读到移过去的清单文件），
# /var/lib、/etc 下的只记录不动真实系统
real=0
for a in "\$@"; do case "\$a" in "\$TMP_DIR"*) real=1 ;; esac; done
if [ "\$real" = 1 ]; then
    case "\$(basename \$0)" in
        mkdir) /bin/mkdir "\$@" ;;
        mv)    /bin/mv "\$@" ;;
    esac
fi
exit 0
STUBEOF
    done
    K8S_ADMIN_CONF="$TMP_DIR/admin.conf" K8S_MANIFESTS_DIR="$TMP_DIR/manifests" ASSUME=1 \
        run_fn do_etcd_restore "$TMP_DIR/snapshot.db" -y
    assert_eq 1 "$RC" "ctr mount 失败 → die"
    assert_contains "ctr images mount failed" "$ERR" "失败原因可读"
    local log; log=$(cat "$RECLOG")
    assert_contains "mv $TMP_DIR/manifests/etcd.yaml" "$log" "先移走静态 Pod 清单"
    assert_contains "systemctl stop kubelet" "$log" "停 kubelet"
    # 顺序断言：mv manifests 的行号 < systemctl stop kubelet 的行号
    local mv_line stop_line
    mv_line=$(grep -n "mv $TMP_DIR/manifests/etcd.yaml" "$RECLOG" | cut -d: -f1)
    stop_line=$(grep -n "systemctl stop kubelet" "$RECLOG" | cut -d: -f1)
    [ -n "$mv_line" ] && [ -n "$stop_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 关键动作未发生（mv=$mv_line stop=$stop_line）" >&2
        return 1
    }
    [ "$mv_line" -lt "$stop_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] mv manifests(行 $mv_line) 必须在 stop kubelet(行 $stop_line) 之前" >&2
        return 1
    }
}

@test "t_etcd_restore_ha_requires_force_with_route_hint" {
    stub_etcd_env
    # HA 集群：两个 etcd 成员
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"get pods"*) printf 'etcd-node1   node1\netcd-node2   node2\n'; exit 0 ;;
esac
exit 1
STUBEOF
    mkdir -p "$TMP_DIR/manifests"
    touch "$TMP_DIR/manifests/etcd.yaml" "$TMP_DIR/admin.conf" "$TMP_DIR/snapshot.db"
    K8S_ADMIN_CONF="$TMP_DIR/admin.conf" K8S_MANIFESTS_DIR="$TMP_DIR/manifests" \
        run_fn do_etcd_restore "$TMP_DIR/snapshot.db"
    assert_eq 1 "$RC" "HA 无 --force 拒绝"
    assert_contains "Route A" "$ERR" "拒绝信息给出路线 A 编排指引"
}

@test "t_resolve_series_version_keeps_epoch_in_full_strips_from_up" {
    PKG=apt
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
exit 0
STUBEOF
    stub apt-cache <<'STUBEOF'
#!/usr/bin/env bash
printf 'kubeadm |  1:1.38.2-1.1 | https://pkgs.k8s.io/\n'
printf 'kubeadm |  1:1.38.1-1.1 | https://pkgs.k8s.io/\n'
STUBEOF
    run_fn resolve_series_version 1.38
    assert_eq 0 "$RC" "带 epoch 的 madison 也能解析（旧写法正则匹配不上直接 no package found）"
    assert_eq "1.38.2 1:1.38.2-1.1" "$OUT" \
        "up 剥 epoch（kubeadm apply 只认纯 semver），full 保留完整串（apt 钉版必须含 epoch）"
    PKG=dnf
}

@test "t_install_k8s_pkgs_unholds_only_requested_apt" {
    PKG=apt
    stub apt-mark <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-mark $*" >> "$RECLOG"
exit 0
STUBEOF
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$RECLOG"
exit 0
STUBEOF
    RECLOG="$TMP_DIR/apt.log"
    export RECLOG
    rm -f "$RECLOG"
    run_fn install_k8s_pkgs 1.37.2-1.1 kubeadm
    assert_eq 0 "$RC" "apt 安装 rc 0"
    assert_eq "$(printf 'apt-mark unhold kubeadm\napt-mark hold kubeadm')" \
        "$(grep '^apt-mark' "$RECLOG")" "解锁面=安装面：只 unhold/hold 本次要装的包"
    assert_contains "install -y kubeadm=1.37.2-1.1" "$(cat "$RECLOG")" \
        "不带 --allow-change-held-packages（unhold 没生效时让 apt 显式报 held 错）"
    assert_contains "kubeadm=1.37.2-1.1" "$(cat "$RECLOG")" "钉版串完整"
    PKG=dnf
}

@test "t_upgrade_control_dies_when_not_first_control_plane" {
    PKG=apt
    # 头部全局 FAKE_CMDS="dnf"，detect_pkg 会把 PKG 劫持回 dnf；apt 场景要覆盖
    FAKE_CMDS="apt-get"
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo 0
STUBEOF
    stub uname <<'STUBEOF'
#!/usr/bin/env bash
echo node2
STUBEOF
    stub kubeadm <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"version -o short"*) printf 'v1.37.0\n'; exit 0 ;;
esac
exit 0
STUBEOF
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
exit 0
STUBEOF
    stub apt-cache <<'STUBEOF'
#!/usr/bin/env bash
printf 'kubeadm |  1.37.2-1.1 | https://pkgs.k8s.io/\n'
STUBEOF
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
# first_control_plane 查询：cp1 创建最早 → 本机 node2 不是首控制面
printf 'cp1    2026-01-01T00:00:00Z\n'
printf 'node2  2026-01-02T00:00:00Z\n'
exit 0
STUBEOF
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    mkdir -p "$TMP_DIR/manifests"
    touch "$TMP_DIR/manifests/etcd.yaml" "$TMP_DIR/admin.conf"
    K8S_ADMIN_CONF="$TMP_DIR/admin.conf" K8S_MANIFESTS_DIR="$TMP_DIR/manifests" \
        run_fn do_upgrade_control -k 1.37
    assert_eq 1 "$RC" "非首控制面拒绝 upgrade apply"
    assert_contains "NOT the first control plane" "$ERR" "报错指明首控制面与替代命令"
    PKG=dnf
}

@test "t_upgrade_control_full_flow_backup_apply_drain_uncordon" {
    PKG=apt
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get"   # 防 detect_pkg 被 FAKE_CMDS="dnf" 劫持
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo 0
STUBEOF
    stub uname <<'STUBEOF'
#!/usr/bin/env bash
echo cp1
STUBEOF
    stub kubeadm <<'STUBEOF'
#!/usr/bin/env bash
echo "kubeadm $*" >> "$RECLOG"
case "$*" in
    *"version -o short"*) printf 'v1.37.0\n' ;;
esac
exit 0
STUBEOF
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$RECLOG"
exit 0
STUBEOF
    stub apt-cache <<'STUBEOF'
#!/usr/bin/env bash
printf 'kubeadm |  1.37.2-1.1 | https://pkgs.k8s.io/\n'
STUBEOF
    stub apt-mark <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-mark $*" >> "$RECLOG"
exit 0
STUBEOF
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"etcdutl version"*) exit 0 ;;
    *"get pods"*) printf 'etcd-cp1   cp1\n'; exit 0 ;;
    *"exec"*) echo "kubectl $*" >> "$RECLOG"; exit 0 ;;
    *"get nodes"*) echo "kubectl $*" >> "$RECLOG"; printf 'cp1    2026-01-01T00:00:00Z\n'; exit 0 ;;
    *"status.nodeInfo.kubeletVersion"*) echo "kubectl $*" >> "$RECLOG"; printf 'v1.37.2\n'; exit 0 ;;
    *"get node "*) echo "kubectl $*" >> "$RECLOG"; printf 'cp1    Ready   v1.37.2\n'; exit 0 ;;
    *"drain"*) echo "kubectl $*" >> "$RECLOG"; exit 0 ;;
    *"uncordon"*) echo "kubectl $*" >> "$RECLOG"; exit 0 ;;
esac
exit 0
STUBEOF
    stub systemctl <<'STUBEOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$RECLOG"
exit 0
STUBEOF
    RECLOG="$TMP_DIR/upgrade.log"
    export RECLOG
    rm -f "$RECLOG"
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    # 先用真实 mkdir/touch 建好控制面环境文件（mkdir 桩装上后就建不了了）
    mkdir -p "$TMP_DIR/manifests" "$TMP_DIR/k8s-etc/pki"
    touch "$TMP_DIR/manifests/etcd.yaml" "$TMP_DIR/admin.conf" "$TMP_DIR/k8s-etc/pki/ca.crt"
    for c in mkdir mv rm du ls sleep tar; do
        stub "$c" <<STUBEOF
#!/usr/bin/env bash
echo "$c \$*" >> "\$RECLOG"
exit 0
STUBEOF
    done
    K8S_ADMIN_CONF="$TMP_DIR/admin.conf" K8S_MANIFESTS_DIR="$TMP_DIR/manifests" \
        K8S_ETC_DIR="$TMP_DIR/k8s-etc" K8S_PKI_BACKUP_DIR="$TMP_DIR/pki-backup" \
        ASSUME=1 run_fn do_upgrade_control -k 1.37
    assert_eq 0 "$RC" "首控制面升级 rc 0"
    local log; log=$(cat "$RECLOG")
    # 关键动作全部发生
    assert_contains "kubeadm upgrade apply v1.37.2" "$log" "apply 目标版本正确"
    assert_contains "kubectl drain cp1" "$log" "apply 后 drain 本节点"
    assert_contains "kubectl uncordon cp1" "$log" "重启后 uncordon"
    assert_contains "install -y kubeadm=1.37.2-1.1" "$log" "kubeadm 钉版（无 held 绕过旗标）"
    assert_contains "install -y kubelet=1.37.2-1.1 kubectl=1.37.2-1.1" "$log" "kubelet/kubectl 钉版"
    assert_contains "snapshot save" "$log" "升级前自动备份 etcd"
    assert_contains "etcd-snapshot-pre-upgrade-" "$log" "升级前快照带 pre-upgrade 标记（不参与轮转）"
    assert_contains "tar -C $TMP_DIR/k8s-etc -czf $TMP_DIR/pki-backup/pki-pre-upgrade-" "$log" "升级前备份 /etc/kubernetes/pki"
    assert_contains "systemctl daemon-reload" "$log" "kubeadm 重写单元后 daemon-reload"
    assert_contains "acceptance: cp1 Ready, kubelet v1.37.2" "$OUT" "升级后验收通过（stdout，不打进命令日志）"
    # 顺序：pki 备份 -> etcd 备份 -> plan -> 装 kubeadm -> apply -> drain -> 装 kubelet
    #       -> daemon-reload -> restart -> uncordon -> 验收
    local apply_line drain_line install_kubelet_line restart_line pki_line etcd_line reload_line accept_line
    pki_line=$(grep -n "^tar -C" "$RECLOG" | cut -d: -f1)
    etcd_line=$(grep -n "snapshot save" "$RECLOG" | cut -d: -f1)
    apply_line=$(grep -n "kubeadm upgrade apply" "$RECLOG" | cut -d: -f1)
    drain_line=$(grep -n "kubectl drain cp1" "$RECLOG" | cut -d: -f1)
    install_kubelet_line=$(grep -n "kubelet=1.37.2-1.1" "$RECLOG" | cut -d: -f1)
    reload_line=$(grep -n "systemctl daemon-reload" "$RECLOG" | cut -d: -f1)
    restart_line=$(grep -n "systemctl restart kubelet" "$RECLOG" | cut -d: -f1)
    accept_line=$(grep -n "status.nodeInfo.kubeletVersion" "$RECLOG" | cut -d: -f1)
    [ -n "$apply_line" ] && [ -n "$drain_line" ] && [ -n "$install_kubelet_line" ] && [ -n "$restart_line" ] \
        && [ -n "$pki_line" ] && [ -n "$etcd_line" ] && [ -n "$reload_line" ] && [ -n "$accept_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 关键动作缺失（pki=$pki_line etcd=$etcd_line apply=$apply_line drain=$drain_line kubelet=$install_kubelet_line reload=$reload_line restart=$restart_line accept=$accept_line）" >&2
        return 1
    }
    [ "$pki_line" -lt "$etcd_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] pki 备份必须在 etcd 备份之前" >&2
        return 1
    }
    [ "$etcd_line" -lt "$apply_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 备份必须在 apply 之前" >&2
        return 1
    }
    [ "$drain_line" -gt "$apply_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] drain 必须在 apply 之后" >&2
        return 1
    }
    [ "$install_kubelet_line" -gt "$drain_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 升 kubelet 必须在 drain 之后" >&2
        return 1
    }
    [ "$restart_line" -gt "$reload_line" ] && [ "$reload_line" -gt "$install_kubelet_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] daemon-reload 必须在装包与 restart kubelet 之间" >&2
        return 1
    }
    [ "$accept_line" -gt "$restart_line" ] || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] 验收必须在 restart kubelet 之后" >&2
        return 1
    }
    # shellcheck disable=SC2034
    PKG=dnf
}

# ---------- upgrade-node：角色顺序 + 默认 drain + daemon-reload + 验收（手册 5.1/5.2、§7.3-5/9） ----------
_upgrade_node_env() { # 共用桩：worker 节点 w1 视角，kubectl 全部记日志并按参数应答
    # 被测脚本读取的全局变量
    # shellcheck disable=SC2034
    PKG=apt
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get"
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo 0
STUBEOF
    stub uname <<'STUBEOF'
#!/usr/bin/env bash
echo "${FAKE_NODE_NAME:-w1}"
STUBEOF
    stub kubeadm <<'STUBEOF'
#!/usr/bin/env bash
echo "kubeadm $*" >> "$RECLOG"
case "$*" in
    *"version -o short"*) printf 'v1.37.0\n' ;;
    *"upgrade node"*) : ;;
esac
exit 0
STUBEOF
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$RECLOG"
exit 0
STUBEOF
    stub apt-cache <<'STUBEOF'
#!/usr/bin/env bash
printf 'kubeadm |  1.37.2-1.1 | https://pkgs.k8s.io/\n'
STUBEOF
    stub apt-mark <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-mark $*" >> "$RECLOG"
exit 0
STUBEOF
    stub kubelet <<'STUBEOF'
#!/usr/bin/env bash
printf 'kubelet v1.37.2\n'
STUBEOF
    stub systemctl <<'STUBEOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$RECLOG"
exit 0
STUBEOF
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$RECLOG"
case "$*" in
    *"get nodes"*) : ;;   # worker 视角：查不到 CP 行 -> first_control_plane 为空
    *"status.nodeInfo.kubeletVersion"*) printf 'v1.37.2\n'; exit 0 ;;
    *"get node "*) printf '%s    Ready   v1.37.2\n' "$(uname -n)"; exit 0 ;;
esac
exit 0
STUBEOF
    RECLOG="$TMP_DIR/upnode.log"
    export RECLOG
    rm -f "$RECLOG"
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
}

@test "t_upgrade_node_refuses_first_control_plane" {
    _upgrade_node_env
    export FAKE_NODE_NAME=cp1   # 桩 uname 是子进程，必须导出
    # 首控制面环境：admin.conf + etcd 清单都在，first_control_plane 查到本机
    mkdir -p "$TMP_DIR/manifests"
    touch "$TMP_DIR/manifests/etcd.yaml" "$TMP_DIR/admin.conf"
    K8S_ADMIN_CONF="$TMP_DIR/admin.conf" K8S_MANIFESTS_DIR="$TMP_DIR/manifests" \
        stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$RECLOG"
case "$*" in
    *"get nodes"*) printf 'cp1    2026-01-01T00:00:00Z\n'; exit 0 ;;
esac
exit 0
STUBEOF
    ASSUME=1 K8S_ADMIN_CONF="$TMP_DIR/admin.conf" K8S_MANIFESTS_DIR="$TMP_DIR/manifests" \
        run_fn do_upgrade_node -k 1.37
    assert_eq 1 "$RC" "首控制面拒绝 upgrade-node"
    assert_contains "is the FIRST control plane" "$ERR" "报错指向 upgrade-control"
    assert_not_contains "install -y kube" "$(cat "$RECLOG")" "拒绝发生在动任何包之前"
}

@test "t_upgrade_node_full_flow_default_drain_timeout_daemon_reload_acceptance" {
    _upgrade_node_env
    ASSUME=1 run_fn do_upgrade_node -k 1.37     # 不带 --drain：默认就 drain
    assert_eq 0 "$RC" "worker 升级 rc 0"
    local log; log=$(cat "$RECLOG")
    assert_contains "kubectl drain w1 --ignore-daemonsets --delete-emptydir-data --timeout=5m" "$log" \
        "默认 drain 且带 --timeout=5m（§7.3-5）"
    assert_contains "install -y kubeadm=1.37.2-1.1" "$log" "kubeadm 钉版"
    assert_contains "install -y kubelet=1.37.2-1.1 kubectl=1.37.2-1.1" "$log" "kubelet/kubectl 钉版"
    assert_contains "systemctl daemon-reload" "$log" "kubeadm upgrade node 重写单元后 daemon-reload"
    assert_contains "kubectl uncordon w1" "$log" "默认 drain 后要 uncordon"
    assert_contains "acceptance: w1 Ready, kubelet v1.37.2" "$OUT" "升级后验收通过（stdout）"
    local drain_line install_line reload_line restart_line uncordon_line accept_line
    drain_line=$(grep -n "kubectl drain w1" "$RECLOG" | head -n1 | cut -d: -f1)
    install_line=$(grep -n "install -y kubeadm" "$RECLOG" | head -n1 | cut -d: -f1)
    reload_line=$(grep -n "systemctl daemon-reload" "$RECLOG" | cut -d: -f1)
    restart_line=$(grep -n "systemctl restart kubelet" "$RECLOG" | cut -d: -f1)
    uncordon_line=$(grep -n "kubectl uncordon w1" "$RECLOG" | cut -d: -f1)
    accept_line=$(grep -n "status.nodeInfo.kubeletVersion" "$RECLOG" | cut -d: -f1)
    [ "$drain_line" -lt "$install_line" ] || { echo "  FAIL [顺序] drain 必须在装包之前" >&2; return 1; }
    [ "$reload_line" -gt "$install_line" ] && [ "$restart_line" -gt "$reload_line" ] || {
        echo "  FAIL [顺序] daemon-reload 必须在装包与 restart 之间" >&2; return 1; }
    [ "$uncordon_line" -gt "$restart_line" ] || { echo "  FAIL [顺序] uncordon 必须在 restart 之后" >&2; return 1; }
    [ "$accept_line" -gt "$restart_line" ] || { echo "  FAIL [顺序] 验收必须在 restart 之后" >&2; return 1; }
}

@test "t_upgrade_node_no_drain_opts_out_and_skips_uncordon" {
    _upgrade_node_env
    ASSUME=1 run_fn do_upgrade_node -k 1.37 --no-drain
    assert_eq 0 "$RC" "--no-drain rc 0"
    local log; log=$(cat "$RECLOG")
    assert_not_contains "kubectl drain" "$log" "--no-drain 不排空"
    assert_not_contains "kubectl uncordon" "$log" "没排空就不 uncordon"
    assert_contains "acceptance: w1 Ready, kubelet v1.37.2" "$OUT" "验收照跑（stdout）"
}

@test "t_etcd_backup_pre_upgrade_snapshot_survives_rotation" {
    # §7.3-6：升级前快照带 pre-upgrade 标记，轮转只收敛日常快照、不碰标记快照
    stub_etcd_env
    ETCD_DATA_DIR="$TMP_DIR/etcd-data"
    mkdir -p "$ETCD_DATA_DIR" "$TMP_DIR/backups" "$TMP_DIR/manifests"
    touch "$TMP_DIR/manifests/etcd.yaml" "$TMP_DIR/admin.conf"
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    export K8S_ADMIN_CONF="$TMP_DIR/admin.conf" K8S_MANIFESTS_DIR="$TMP_DIR/manifests"
    # 两份日常快照 + 一份更早的 pre-upgrade 快照；ls/mv/rm 全走真实（目录在 TMP_DIR 里）。
    # mtime 用 touch -d 定死：同一秒连续 touch 的纳秒排序在个别文件系统上不可靠
    : > "$TMP_DIR/backups/etcd-snapshot-20260101-000000.db"
    : > "$TMP_DIR/backups/etcd-snapshot-20260102-000000.db"
    : > "$TMP_DIR/backups/etcd-snapshot-pre-upgrade-20260101-120000.db"
    touch -d '2026-01-01 00:00:00' "$TMP_DIR/backups/etcd-snapshot-20260101-000000.db"
    touch -d '2026-01-02 00:00:00' "$TMP_DIR/backups/etcd-snapshot-20260102-000000.db"
    touch -d '2026-01-01 12:00:00' "$TMP_DIR/backups/etcd-snapshot-pre-upgrade-20260101-120000.db"
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"etcdutl version"*) exit 0 ;;
    *"get pods"*) printf 'etcd-node1   node1\n'; exit 0 ;;
    *"snapshot save"*) : > "${!#}"; exit 0 ;;   # hostPath：Pod 里写 = 宿主机上写
    *"exec"*) exit 0 ;;
esac
exit 1
STUBEOF
    run_fn do_etcd_backup "$TMP_DIR/backups" -k 1 --pre-upgrade
    assert_eq 0 "$RC" "etcd-backup --pre-upgrade rc 0"
    assert_eq 1 "$(ls "$TMP_DIR/backups"/etcd-snapshot-2*.db 2>/dev/null | wc -l)" "日常快照收敛到 keep=1"
    assert_eq "etcd-snapshot-20260102-000000.db" "$(cd "$TMP_DIR/backups" && ls etcd-snapshot-2*.db)" \
        "留下的是最新一份日常快照"
    assert_eq 2 "$(find "$TMP_DIR/backups" -maxdepth 1 -name '*pre-upgrade*' | wc -l)" \
        "旧标记快照不被轮转 + 本次新增标记快照，共 2 份"
    assert_contains "etcd-snapshot-pre-upgrade-" "$OUT" "新快照文件名带 pre-upgrade 标记"
}

# ---------- 冒烟 DNS 检查：必须查集群内 FQDN；RBAC 诊断用斜杠形式 ----------

# 裸名 kubernetes.default 不在 CoreDNS 权威区（cluster.local），会经 forward 落到
# 上游公网 DNS 吃 NXDOMAIN——f2 实测 CoreDNS 明明健康却误报 DNS 失败。查询用
# kubernetes.default.svc.cluster.local 才是判据
@test "t_smoke_dns_check_queries_cluster_fqdn_and_passes" {
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo "0"
STUBEOF
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$TMP_DIR/kubectl.log"
case "$1 $2" in
    "logs k8s-smoke-dns")
        printf 'Server:\t\t10.96.0.10\nName:      kubernetes.default.svc.cluster.local\nAddress 1: 10.96.0.10 kube-dns.kube-system.svc.cluster.local\n' ;;
esac
exit 0
STUBEOF
    stub ctr <<'STUBEOF'
#!/usr/bin/env bash
exit 0
STUBEOF
    FAKE_CMDS="kubectl ctr" FAKE_ONLY=1 ENV_PROXY_FILE="$TMP_DIR/no-env" \
        run_fn smoke_dns_check
    assert_eq 0 "$RC" "dns 检查通过 rc 0"
    assert_contains "[ok] dns: kubernetes.default.svc.cluster.local resolved" "$OUT" "通过文案带 FQDN"
    assert_contains "nslookup kubernetes.default.svc.cluster.local" "$(cat "$TMP_DIR/kubectl.log")" "查询用集群内 FQDN"
}

@test "t_smoke_dns_check_failure_diag_uses_slash_form" {
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo "0"
STUBEOF
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$TMP_DIR/kubectl.log"
case "$1 $2" in
    "logs k8s-smoke-dns") printf 'Server:\t\t10.96.0.10\nNXDOMAIN for kubernetes.default.svc.cluster.local\n' ;;
esac
exit 0
STUBEOF
    stub ctr <<'STUBEOF'
#!/usr/bin/env bash
exit 0
STUBEOF
    FAKE_CMDS="kubectl ctr" FAKE_ONLY=1 ENV_PROXY_FILE="$TMP_DIR/no-env" \
        run_fn smoke_dns_check
    assert_eq 1 "$RC" "dns 失败 rc 1"
    assert_contains "[FAIL] dns test" "$OUT" "失败文案"
    assert_contains "get clusterrole/system:coredns clusterrolebinding/system:coredns" \
        "$(cat "$TMP_DIR/kubectl.log")" "RBAC 诊断用斜杠形式（裸排会把中间词当名字）"
}
