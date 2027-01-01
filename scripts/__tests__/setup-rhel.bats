#!/usr/bin/env bats
# setup-rhel.sh 的单元测试：dnf 代际识别（dnf4/dnf5）、仓库 URL 布局、containerd 补齐。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh setup-rhel

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-rhel.sh

export FAKE_DNF_VERSION
FAKE_ONLY=1
FAKE_CMDS="dnf hostnamectl ip"
# FAKE_ONLY 清空时让 command -v 只看桩目录，不暴露宿主机的真实 containerd/dnf
# 限制 command -v 只看桩目录，供被测脚本读取
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

stub_dnf_version() {
    stub dnf <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_DNF_VERSION:-4.20.0}"
EOF
}
stub_dnf_version

# ---------- dnf 代际检测 ----------

@test "t_dnf_major_dnf4" {
    FAKE_DNF_VERSION="4.20.0"
    run_fn dnf_major
    assert_eq 4 "$OUT" "dnf4 bare version -> 4"
}

@test "t_dnf_major_dnf5" {
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn dnf_major
    assert_eq 5 "$OUT" "dnf5 banner -> 5"
}

@test "t_dnf_major_dnf5_localized" {
    FAKE_DNF_VERSION="dnf5 Version 5.4.3.0"
    run_fn dnf_major
    assert_eq 5 "$OUT" "localized banner -> 5"
}

@test "t_dnf_major_unparseable" {
    FAKE_DNF_VERSION="unknown"
    run_fn dnf_major
    assert_eq 4 "$OUT" "unparseable -> conservative dnf4"
}

@test "t_excl_flags_by_generation" {
    FAKE_DNF_VERSION="4.20.0"
    run_fn excl_flags
    assert_eq "--disableexcludes=kubernetes" "$OUT" "dnf4 uses disableexcludes"
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn excl_flags
    assert_eq "--setopt=disable_excludes=kubernetes" "$OUT" "dnf5 uses setopt"
}

# ---------- 元数据刷新 stamp（与 deb 家族 apt_index_fresh 同一模型） ----------

stub_dnf_refresh_log() {
    stub dnf <<'STUBEOF'
#!/usr/bin/env bash
case " $* " in
  *" makecache "*) echo makecache >> "$TMP_DIR/dnf.log"; exit 0 ;;
  *" install "*)   echo install >> "$TMP_DIR/dnf.log"; exit 0 ;;
esac
exit 0
STUBEOF
}

# stamp 跨运行生效：两个 run_fn = 两次独立脚本运行（GUI 每个操作一次运行），
# stamp 在共享的 $TMP_DIR（lib.sh 把 PKG_INDEX_STAMP 指到用例临时目录），
# 模拟同一台机器先后两个操作——第二次运行不再付全量 makecache
@test "t_pkg_index_stamp_skips_refresh_across_runs" {
    stub_dnf_refresh_log
    run_fn pkg_install curl
    assert_eq 0 "$RC" "first run rc"
    [ -s "$PKG_INDEX_STAMP" ] || { echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] pkg_refresh must write the stamp" >&2; return 1; }
    run_fn pkg_install wget
    assert_eq 0 "$RC" "second run rc"
    assert_eq "makecache install install " "$(tr '\n' ' ' < "$TMP_DIR/dnf.log")" \
        "second run skips refresh: stamp survives across script runs"
}

# makecache 失败：不阻断安装，stamp 不写入，下一条 pkg_install 重试刷新
@test "t_pkg_install_survives_refresh_failure" {
    stub dnf <<'STUBEOF'
#!/usr/bin/env bash
case " $* " in
  *" makecache "*) echo makecache >> "$TMP_DIR/dnf.log"; exit 1 ;;
  *" install "*)   echo install >> "$TMP_DIR/dnf.log"; exit 0 ;;
esac
exit 0
STUBEOF
    run_fn pkg_install curl
    assert_eq 0 "$RC" "refresh failure does not block install"
    assert_contains "[warn] package metadata refresh failed" "$ERR" "warns on stderr"
    run_fn pkg_install wget
    assert_eq 0 "$RC" "second run rc"
    assert_eq "makecache install makecache install " "$(tr '\n' ' ' < "$TMP_DIR/dnf.log")" \
        "no stamp on failure: next install retries refresh"
}

# ---------- docker-ce repo URL ----------

@test "t_docker_repo_url_layout" {
    DIST="rocky" MIRROR=""
    run_fn docker_ce_repo_url
    assert_eq "https://download.docker.com/linux/centos/docker-ce.repo" "$OUT" "official rhel layout"
    DIST="fedora" MIRROR="mirrors.aliyun.com"
    run_fn docker_ce_repo_url
    assert_eq "https://mirrors.aliyun.com/docker-ce/linux/fedora/docker-ce.repo" "$OUT" "mirror fedora layout"
# 被测 docker_ce_repo_url 读取的全局变量
# shellcheck disable=SC2034
    DIST="fedora" MIRROR="download.docker.com"
    run_fn docker_ce_repo_url
    assert_eq "https://download.docker.com/linux/fedora/docker-ce.repo" "$OUT" "GUI official special case"
}

# ---------- containerd 补齐 ----------

@test "t_ensure_containerd_installs_from_distro" {
    FAKE_ONLY=""
    rm -f "$STUB_DIR/containerd"
    stub dnf <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "install" ]; then
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v2.1.4 abc"\n' > "${TMP_DIR}/stubs/containerd"
    chmod +x "${TMP_DIR}/stubs/containerd"
fi
exit 0
EOF
    run_fn ensure_containerd
    assert_eq 0 "$RC" "installs containerd when missing"
    assert_contains "installed containerd from distro repo" "$OUT" "reports distro install"
    rm -f "$STUB_DIR/containerd"
    stub_dnf_version
}

@test "t_containerd_version_ok_boundaries" {
    local saved_fake_only="$FAKE_ONLY"
    FAKE_ONLY=""
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v1.5.11 abc"\n' > "$STUB_DIR/containerd"
    chmod +x "$STUB_DIR/containerd"
    run_fn containerd_version_ok
    assert_eq 1 "$RC" "1.5 is too old for CRI v1"
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v1.6.33 abc"\n' > "$STUB_DIR/containerd"
    run_fn containerd_version_ok
    assert_eq 1 "$RC" "1.6 is rejected (need >= 1.7)"
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v1.7.29 abc"\n' > "$STUB_DIR/containerd"
    run_fn containerd_version_ok
    assert_eq 0 "$RC" "1.7.29 accepted"
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v2.1.4 abc"\n' > "$STUB_DIR/containerd"
    run_fn containerd_version_ok
    assert_eq 0 "$RC" "2.1.4 accepted"
    rm -f "$STUB_DIR/containerd"
    FAKE_ONLY="$saved_fake_only"
}


@test "t_containerd_version_ok_gated_by_kubeadm_series" {
    # 台账 §6 P1 分档：kubeadm minor >= 1.36 时 containerd 1.x 不放行（需 2.x）；
    # kubeadm <= 1.35 或无 kubeadm 时 1.7.x 放行但置 EOL [warn]
    local saved_fake_only="$FAKE_ONLY"
    FAKE_ONLY=""
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v1.7.29 abc"\n' > "$STUB_DIR/containerd"
    chmod +x "$STUB_DIR/containerd"
    stub kubeadm <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in *"version -o short"*) printf 'v%s\n' "$FAKE_KUBEADM_VER";; esac
exit 0
STUBEOF
    # 直接调用（不走 run_fn 的子 shell）：CONTAINERD_REQ_DESC/EOL_WARN 由被测函数
    # 设置，必须留在当前 shell 才能断言
    local gate_rc=0
    FAKE_CMDS="kubeadm" FAKE_KUBEADM_VER=1.38.2 containerd_version_ok || gate_rc=$?
    assert_eq 1 "$gate_rc" "kubeadm 1.38 拒绝 containerd 1.7"
    case "${CONTAINERD_REQ_DESC:-}" in *"2.0"*) ;; *) echo "  FAIL [kubeadm series gate] 门槛描述应指向 2.x" >&2; return 1;; esac
    local ok_rc=0
    FAKE_CMDS="kubeadm" FAKE_KUBEADM_VER=1.35.0 containerd_version_ok || ok_rc=$?
    assert_eq 0 "$ok_rc" "kubeadm 1.35 放行 1.7.x（原 1.7 门槛）"
    case "${CONTAINERD_EOL_WARN:-}" in *EOL*) ;; *) echo "  FAIL [kubeadm series gate] 放行 1.x 应置 EOL 警告" >&2; return 1;; esac
    rm -f "$STUB_DIR/kubeadm" "$STUB_DIR/containerd"
    FAKE_CMDS=""
    FAKE_ONLY="$saved_fake_only"
}

@test "t_ensure_containerd_noop_when_present" {
    FAKE_ONLY=""
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v2.1.4 abc"\n' > "$STUB_DIR/containerd"
    chmod +x "$STUB_DIR/containerd"
    run_fn ensure_containerd
    assert_eq 0 "$RC" "already-present containerd -> rc 0"
    assert_eq "" "$OUT" "already-present containerd -> no output"
    rm -f "$STUB_DIR/containerd"
}

@test "t_enable_containerd_certs_d" {
    local cfg="$TMP_DIR/config.toml" certs="$TMP_DIR/certs.d"
    cat > "$cfg" <<'EOF'
version = 3
[plugins]
  [plugins.'io.containerd.cri.v1.images']
    [plugins.'io.containerd.cri.v1.images'.registry]
      config_path = ""
    [plugins.'io.containerd.cri.v1.images'.registry.mirrors."docker.io"]
      endpoint = ["https://docker.1ms.run"]
EOF
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "enable certs.d rc 0"
    assert_contains "config_path = \"$certs\"" "$(cat "$cfg")" "config_path points to certs.d"
    case "$(cat "$cfg")" in
        *registry.mirrors*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] legacy registry.mirrors removed" >&2
            return 1 ;;
    esac
}

# ---------- 节点准备：set_hostname / disable_swap_permanent / node-prep ----------

# id -u 桩：need_root 要求 root；这里统一伪造 0
stub_root_id() {
    stub id <<'EOF'
#!/usr/bin/env bash
echo "0"
EOF
}

stub_host_tools() {
    stub hostname <<'EOF'
#!/usr/bin/env bash
if [ $# -gt 0 ]; then echo "$1" > "$TMP_DIR/fake_hostname"; exit 0; fi
cat "$TMP_DIR/fake_hostname" 2>/dev/null || echo "${FAKE_HOSTNAME:-localhost}"
EOF
    stub hostnamectl <<'EOF'
#!/usr/bin/env bash
echo "hostnamectl $*" >> "$TMP_DIR/hostnamectl.log"
if [ "$1" = "set-hostname" ]; then echo "$2" > "$TMP_DIR/fake_hostname"; fi
EOF
    stub ip <<'EOF'
#!/usr/bin/env bash
echo "default via 192.168.122.1 dev eth0 src 192.168.122.79"
EOF
    export HOSTS_FILE="$TMP_DIR/hosts"
    export HOSTNAME_FILE="$TMP_DIR/hostname"
    printf '127.0.0.1 localhost localhost.localdomain\n' > "$HOSTS_FILE"
    rm -f "$TMP_DIR/fake_hostname" "$TMP_DIR/hostnamectl.log" "$HOSTNAME_FILE"
}

@test "t_set_hostname_empty_is_noop" {
    stub_host_tools
    run_fn set_hostname ""
    assert_eq 0 "$RC" "空参数直接返回"
    assert_eq "" "$OUT" "空参数无输出"
}

@test "t_set_hostname_idempotent_when_same" {
    stub_host_tools
    FAKE_HOSTNAME=worker1 run_fn set_hostname worker1
    assert_contains "unchanged" "$OUT" "同名时跳过（幂等）"
}

@test "t_set_hostname_sets_name" {
    stub_host_tools
    FAKE_HOSTNAME=localhost run_fn set_hostname worker1
    assert_contains "hostname set to 'worker1'" "$OUT" "正常改名"
    assert_contains "set-hostname worker1" "$(cat "$TMP_DIR/hostnamectl.log")" "调用 hostnamectl"
    rm -f "$TMP_DIR/hostnamectl.log"
}

@test "t_set_hostname_rejects_invalid" {
    stub_host_tools
    run_fn set_hostname "Bad_Name"
    assert_eq 1 "$RC" "非法主机名退出非 0"
    assert_contains "lowercase DNS name" "$ERR" "非法主机名给出原因"
}

@test "t_set_hostname_adds_self_hosts_entry_idempotently" {
    stub_host_tools
    FAKE_HOSTNAME=localhost run_fn set_hostname worker1
    assert_eq 0 "$RC" "改名成功"
    assert_contains "192.168.122.79 worker1" "$(cat "$HOSTS_FILE")" "写入本机自解析"
    run_fn set_hostname worker1
    assert_eq 1 "$(grep -c '^192.168.122.79 worker1$' "$HOSTS_FILE")" "重复执行不追加重复行"
}

@test "t_set_hostname_preserves_manual_hosts_entry" {
    stub_host_tools
    printf '192.168.122.80 worker1\n' >> "$HOSTS_FILE"
    FAKE_HOSTNAME=localhost run_fn set_hostname worker1
    assert_eq 0 "$RC" "改名成功"
    assert_eq 0 "$(grep -c '^192.168.122.79 worker1$' "$HOSTS_FILE" || true)" "已有手工解析不覆盖"
}

@test "t_set_hostname_falls_back_when_hostnamectl_fails" {
    stub_host_tools
    stub hostnamectl <<'EOF'
#!/usr/bin/env bash
echo "hostnamectl $*" >> "$TMP_DIR/hostnamectl.log"
echo "Failed to set hostname: D-Bus unavailable" >&2
exit 1
EOF
    FAKE_HOSTNAME=localhost run_fn set_hostname worker1
    assert_eq 0 "$RC" "hostnamectl 失败时回退仍成功"
    assert_contains "falling back" "$ERR" "提示回退原因"
    assert_eq "worker1" "$(cat "$HOSTNAME_FILE")" "回退写入 /etc/hostname（测试路径）"
    assert_contains "set-hostname worker1" "$(cat "$TMP_DIR/hostnamectl.log")" "仍先尝试 hostnamectl"
}

@test "t_hosts_add_syncs_and_idempotent" {
    stub_root_id
    stub_host_tools
    run_fn do_hosts_add '192.168.122.79 k8s-master' '192.168.122.80 k8s-worker1'
    assert_eq 0 "$RC" "hosts-add 成功"
    assert_contains "192.168.122.79 k8s-master" "$(cat "$HOSTS_FILE")" "写入 master 映射"
    assert_contains "192.168.122.80 k8s-worker1" "$(cat "$HOSTS_FILE")" "写入 worker 映射"
    assert_contains "127.0.0.1 localhost" "$(cat "$HOSTS_FILE")" "保留 localhost 行"
    run_fn do_hosts_add '192.168.122.79 k8s-master' '192.168.122.80 k8s-worker1'
    assert_eq 1 "$(grep -c '^192.168.122.79 k8s-master$' "$HOSTS_FILE")" "重复执行不追加重复行"
}

@test "t_hosts_add_accepts_multiline_block" {
    stub_root_id
    stub_host_tools
    run_fn do_hosts_add $'192.168.122.79 k8s-master\n192.168.122.80 k8s-worker1'
    assert_eq 0 "$RC" "整段多行文本成功"
    assert_contains "192.168.122.79 k8s-master" "$(cat "$HOSTS_FILE")" "写入 master 映射"
    assert_contains "192.168.122.80 k8s-worker1" "$(cat "$HOSTS_FILE")" "写入 worker 映射"
}

@test "t_hosts_add_replaces_stale_mapping" {
    stub_root_id
    stub_host_tools
    printf '127.0.1.1 k8s-master\n192.168.122.99 k8s-worker1\n' >> "$HOSTS_FILE"
    run_fn do_hosts_add '192.168.122.79 k8s-master' '192.168.122.80 k8s-worker1'
    assert_eq 0 "$RC" "hosts-add 成功"
    assert_eq 0 "$(grep -c '^127.0.1.1 k8s-master$' "$HOSTS_FILE" || true)" "移除过期的 127.0.1.1 自解析"
    assert_eq 0 "$(grep -c '^192.168.122.99 k8s-worker1$' "$HOSTS_FILE" || true)" "移除旧 IP 映射"
    assert_eq 1 "$(grep -c '^192.168.122.79 k8s-master$' "$HOSTS_FILE")" "写入新 master 映射"
}

@test "t_hosts_add_rejects_invalid" {
    stub_root_id
    stub_host_tools
    run_fn do_hosts_add '192.168.122.79 Bad_Name'
    assert_eq 1 "$RC" "非法主机名退出非 0"
    assert_contains "invalid hostname" "$ERR" "给出原因"
}

@test "t_disable_swap_permanent_already_off" {
    stub swapon <<'EOF'
#!/usr/bin/env bash
echo ""
EOF
    run_fn disable_swap_permanent
    assert_eq 0 "$RC" "swap 未开时 rc 0"
    assert_contains "swap already off" "$OUT" "swap 未开时幂等返回"
}

@test "t_node_prep_disable_swap_flag" {
    stub_root_id
    stub_host_tools
    export CNI_BIN_DIR="$TMP_DIR/cni-bin"
    stub swapon <<'EOF'
#!/usr/bin/env bash
echo ""
EOF
    run_fn do_node_prep --disable-swap
    assert_eq 0 "$RC" "带旗标 node-prep 成功"
    assert_contains "swap already off" "$OUT" "旗标触发 swap 处理（未开则幂等跳过）"
    assert_contains "kernel prep" "$OUT" "内核前置已应用"
}

@test "t_node_prep_no_args_leaves_swap_alone" {
    stub_root_id
    stub_host_tools
    export CNI_BIN_DIR="$TMP_DIR/cni-bin"
    stub swapon <<'EOF'
#!/usr/bin/env bash
echo "NAME TYPE"
EOF
    run_fn do_node_prep
    assert_eq 0 "$RC" "无旗标 node-prep 成功"
    assert_contains "kernel prep" "$OUT" "内核前置仍应用（与旗标无关）"
    assert_contains "cni binaries" "$OUT" "CNI 二进制处理有反馈"
    # 无旗标不应处理 swap（GUI 里由勾选框决定）
    case "$OUT" in
        *"swap already off"*|*"swap disabled"*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] 无旗标不应处理 swap" >&2
            return 1 ;;
    esac
}

@test "t_node_prep_rejects_unknown_option" {
    stub_root_id
    stub_host_tools
    run_fn do_node_prep --bogus
    assert_eq 1 "$RC" "未知选项退出非 0"
    assert_contains "unknown option" "$ERR" "未知选项给出原因"
}

# ---------- precheck: init 前只读环境预检（共用逻辑 + rhel 代理钩子） ----------

stub_rhel_precheck_tools() {
    stub_root_id
    stub containerd <<'EOF'
#!/usr/bin/env bash
echo "containerd github.com/containerd/containerd/v2 v2.2.1 abc"
EOF
    stub kubeadm <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "version" ]; then echo "v1.38.0"; exit 0; fi
if [ "$1" = "config" ] && [ "$2" = "images" ] && [ "$3" = "list" ]; then
    echo "registry.aliyuncs.com/google_containers/kube-apiserver:v1.38.0"
    exit 0
fi
exit 0
EOF
    stub kubectl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub crictl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "images" ]; then
    printf 'REPOSITORY TAG IMAGE ID SIZE\n'
    exit 0
fi
for a in "$@"; do
    if [ "$a" = "info" ]; then echo "runtime ok"; exit 0; fi
done
exit 0
EOF
    stub ctr <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-n" ] && [ "$2" = "k8s.io" ] && [ "$3" = "images" ] && [ "$4" = "ls" ]; then
    printf 'registry.k8s.io/pause:3.10.2\n'
    exit 0
fi
exit 0
EOF
    stub curl <<'EOF'
#!/usr/bin/env bash
args="$*"
case "$args" in
    *"/manifests/"*) printf '200' ;;
    *"%{http_code}"*) printf '200' ;;
    *"-D -"*) printf 'HTTP/1.1 200 OK\r\n\r\n' ;;
esac
exit 0
EOF
    stub df <<'EOF'
#!/usr/bin/env bash
printf 'Filesystem 1048576-blocks Used Available Capacity Mounted on\n'
printf '/dev/vda1 100000 10000 90000 10%% /var/lib/containerd\n'
EOF
    stub swapon <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    stub getenforce <<'EOF'
#!/usr/bin/env bash
echo "Permissive"
EOF
    stub timedatectl <<'EOF'
#!/usr/bin/env bash
echo "yes"
EOF
    stub sysctl <<'EOF'
#!/usr/bin/env bash
echo "1"
EOF
}

@test "t_precheck_rhel_uses_env_proxy_and_checks_dropin" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub_rhel_precheck_tools
    local certs="$TMP_DIR/containerd-certs.d"
    cat > "$TMP_DIR/containerd-config.toml" <<EOF
version = 3
[plugins.'io.containerd.cri.v1.images'.pinned_images]
  sandbox = 'registry.k8s.io/pause:3.10.2'
[plugins."io.containerd.cri.v1.images".registry]
  config_path = "$certs"
EOF
    mkdir -p "$certs/docker.io"
    printf '# generated by setup script\nserver = "https://registry-1.docker.io"\n\n[host."https://docker.1ms.run"]\n  capabilities = ["pull", "resolve"]\n' \
        > "$certs/docker.io/hosts.toml"
    export CONTAINERD_CERTS_DIR="$certs"
    export CONTAINERD_CONFIG="$TMP_DIR/containerd-config.toml"
    export CONTAINERD_PROXY_DROPIN="$TMP_DIR/containerd-proxy.conf"
    export K8S_ETC_DIR="$TMP_DIR/k8s-etc"
    rm -f "$CONTAINERD_PROXY_DROPIN"
    declare -f env_proxy > "$TMP_DIR/env_proxy.orig"
    env_proxy() { echo "http://proxy.example:8080"; }
    FAKE_ONLY=1
    FAKE_CMDS="kubeadm kubectl containerd crictl ctr systemctl getenforce timedatectl sysctl swapon"
    run_fn do_precheck
    assert_eq 0 "$RC" "rhel precheck missing drop-in is a warning -> rc 0"
    assert_contains "download proxy from system config: http://proxy.example:8080" "$OUT" "reads /etc/environment proxy"
    assert_contains "[warn] system proxy configured but containerd proxy drop-in missing" "$OUT" "reports missing drop-in as warn"
    printf '[Service]\nEnvironmentFile=-/etc/environment\n' > "$CONTAINERD_PROXY_DROPIN"
    run_fn do_precheck
    assert_eq 0 "$RC" "rhel precheck happy path rc 0"
    assert_contains "ENVIRONMENT CHECK PASSED" "$OUT" "reports pass"
    eval "$(cat "$TMP_DIR/env_proxy.orig")"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_prepull_pause_reports_real_pull_error" {
    # 依赖 ctr 桩：Bats 每用例独立进程，不再继承旧 harness 前面用例泄漏的 FAKE_ONLY=""
    FAKE_ONLY=""
    # 预拉失败的报错不能吞：[warn] 必须带出 ctr 真实报错与依赖链提示。
    # 另一条关键回归：ctr 是独立进程（拉取走客户端自己的环境，不吃 daemon drop-in），
    # 脚本必须从 /etc/environment 现读代理注入 ctr 命令——旧版 do_runtime 有这一步，
    # 0.1 重构一度丢失，GUI 旧会话（apply 前建立）里没有 http_proxy 导致预拉必失败
    printf 'http_proxy="http://puser:secret@192.168.40.198:8888"\nhttps_proxy="http://puser:secret@192.168.40.198:8888"\n' \
        > "$TMP_DIR/environment"
    stub ctr <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-n" ] && [ "$2" = "k8s.io" ]; then
    case "${4:-}" in
        inspect) exit 1 ;;
        pull)    echo "ctr env check: https_proxy=[${https_proxy:-none}]" >&2
                 echo "ctr: failed to resolve: dial tcp 1.2.3.4:443: connect: connection refused" >&2; exit 1 ;;
        tag)     exit 1 ;;
    esac
fi
exit 0
EOF
    ENV_PROXY_FILE="$TMP_DIR/environment" \
        PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10" \
        run_fn prepull_pause_image "registry.k8s.io/pause:3.10.2" \
        "registry.aliyuncs.com/google_containers/pause:3.10.2"
    assert_contains "pause pull via proxy from" "$OUT" "从 /etc/environment 现读代理注入 ctr（不依赖会话快照）"
    assert_contains "https_proxy=[http://puser:secret@192.168.40.198:8888]" "$ERR" "ctr 命令真的注入了代理（引号被剥掉）"
    assert_contains "[warn] pause pre-pull failed" "$ERR" "预拉失败出 warn"
    assert_contains "connection refused" "$ERR" "ctr 真实报错带出来（不再静默吞掉）"
    assert_contains "the pull runs in the ctr client" "$ERR" "提示出网通道是 ctr 客户端"
    assert_eq 1 "$RC" "预拉失败必须返回非零，批量步骤才能判失败"

    # 成功路径：pull 成功 → tag 成功 → [ok]，不出 warn
    stub ctr <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-n" ] && [ "$2" = "k8s.io" ]; then
    case "${4:-}" in
        inspect) exit 1 ;;
        pull)    exit 0 ;;
        tag)     exit 0 ;;
    esac
fi
exit 0
EOF
    ENV_PROXY_FILE="$TMP_DIR/environment" \
        PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10" \
        run_fn prepull_pause_image "registry.k8s.io/pause:3.10.2" \
        "registry.aliyuncs.com/google_containers/pause:3.10.2"
    assert_contains "[ok] pause pre-pulled and tagged: registry.k8s.io/pause:3.10.2" "$OUT" "成功时 [ok] 带 ref"
    assert_eq 0 "$RC" "预拉成功返回 0"
    case "$OUT" in
        *warn*) echo "  FAIL [$BATS_TEST_DESCRIPTION] 成功路径不应出 warn" >&2; return 1 ;;
    esac
}

@test "t_rhel_init_refuses_existing_control_plane" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    # init 开头 detect_distro（openEuler 在动包之前就要拒绝）：用例自带 RHEL 家族夹具，
    # 不依赖跑测试的机器碰巧是什么发行版（Debian 上会先被家族检查拦下）
    mk_os_release name="Rocky Linux" version_id=9.5 id=rocky like="rhel centos fedora" pretty="Rocky Linux 9.5"
    local etc="$TMP_DIR/rhel-init-existing-k8s"
    mkdir -p "$etc/manifests"
    : > "$etc/manifests/kube-apiserver.yaml"
    FAKE_ONLY=1
    FAKE_CMDS=""
    K8S_ETC_DIR="$etc" run_fn do_init
    assert_eq 1 "$RC" "existing control-plane state: rhel init refused"
    assert_contains "existing control-plane state found" "$ERR" "rhel init explains refusal"
    assert_contains "refusing to init" "$ERR" "rhel init does not run kubeadm on existing state"
    assert_contains "reset -y" "$ERR" "rhel init points at reset only for intentional re-init"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}
