#!/usr/bin/env bash
# setup-rhel.sh 的单元测试：dnf 代际识别（dnf4/dnf5）、仓库 URL 布局、containerd 补齐。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh setup-rhel
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_script setup-rhel.sh

export FAKE_DNF_VERSION
FAKE_ONLY=1
FAKE_CMDS="dnf"

stub_dnf_version() {
    stub dnf <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "${FAKE_DNF_VERSION:-4.20.0}"
EOF
}
stub_dnf_version

# ---------- dnf 代际检测 ----------

t_dnf_major_dnf4() {
    FAKE_DNF_VERSION="4.20.0"
    run_fn dnf_major
    assert_eq 4 "$OUT" "dnf4 bare version -> 4"
}

t_dnf_major_dnf5() {
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn dnf_major
    assert_eq 5 "$OUT" "dnf5 banner -> 5"
}

t_dnf_major_dnf5_localized() {
    FAKE_DNF_VERSION="dnf5 Version 5.4.3.0"
    run_fn dnf_major
    assert_eq 5 "$OUT" "localized banner -> 5"
}

t_dnf_major_unparseable() {
    FAKE_DNF_VERSION="unknown"
    run_fn dnf_major
    assert_eq 4 "$OUT" "unparseable -> conservative dnf4"
}

t_excl_flags_by_generation() {
    FAKE_DNF_VERSION="4.20.0"
    run_fn excl_flags
    assert_eq "--disableexcludes=kubernetes" "$OUT" "dnf4 uses disableexcludes"
    FAKE_DNF_VERSION="dnf5 version 5.4.3.0"
    run_fn excl_flags
    assert_eq "--setopt=disable_excludes=kubernetes" "$OUT" "dnf5 uses setopt"
}

# ---------- docker-ce repo URL ----------

t_docker_repo_url_layout() {
    DIST="rocky" MIRROR=""
    run_fn docker_ce_repo_url
    assert_eq "https://download.docker.com/linux/centos/docker-ce.repo" "$OUT" "official rhel layout"
    DIST="fedora" MIRROR="mirrors.aliyun.com"
    run_fn docker_ce_repo_url
    assert_eq "https://mirrors.aliyun.com/docker-ce/linux/fedora/docker-ce.repo" "$OUT" "mirror fedora layout"
    DIST="fedora" MIRROR="download.docker.com"
    run_fn docker_ce_repo_url
    assert_eq "https://download.docker.com/linux/fedora/docker-ce.repo" "$OUT" "GUI official special case"
}

# ---------- containerd 补齐 ----------

t_ensure_containerd_installs_from_distro() {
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

t_containerd_version_ok_boundaries() {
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

t_ensure_containerd_noop_when_present() {
    FAKE_ONLY=""
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v2.1.4 abc"\n' > "$STUB_DIR/containerd"
    chmod +x "$STUB_DIR/containerd"
    run_fn ensure_containerd
    assert_eq 0 "$RC" "already-present containerd -> rc 0"
    assert_eq "" "$OUT" "already-present containerd -> no output"
    rm -f "$STUB_DIR/containerd"
}

t_fix_containerd_v3_mirror_conflict() {
    local cfg="$TMP_DIR/config.toml"
    cat > "$cfg" <<'EOF'
version = 3
[plugins]
  [plugins.'io.containerd.cri.v1.images']
    [plugins.'io.containerd.cri.v1.images'.registry]
      config_path = '/etc/containerd/certs.d:/etc/docker/certs.d'
EOF
    run_fn fix_containerd_v3_mirror_conflict "$cfg"
    assert_eq 0 "$RC" "v3 conflict fix rc 0"
    assert_contains 'config_path = ""' "$(cat "$cfg")" "clears images registry config_path"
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
echo "${FAKE_HOSTNAME:-localhost}"
EOF
    stub hostnamectl <<'EOF'
#!/usr/bin/env bash
echo "hostnamectl $*" >> "$TMP_DIR/hostnamectl.log"
EOF
}

t_set_hostname_empty_is_noop() {
    stub_host_tools
    run_fn set_hostname ""
    assert_eq 0 "$RC" "空参数直接返回"
    assert_eq "" "$OUT" "空参数无输出"
}

t_set_hostname_idempotent_when_same() {
    stub_host_tools
    FAKE_HOSTNAME=worker1 run_fn set_hostname worker1
    assert_contains "unchanged" "$OUT" "同名时跳过（幂等）"
}

t_set_hostname_sets_name() {
    stub_host_tools
    FAKE_HOSTNAME=localhost run_fn set_hostname worker1
    assert_contains "hostname set to 'worker1'" "$OUT" "正常改名"
    assert_contains "set-hostname worker1" "$(cat "$TMP_DIR/hostnamectl.log")" "调用 hostnamectl"
    rm -f "$TMP_DIR/hostnamectl.log"
}

t_set_hostname_rejects_invalid() {
    stub_host_tools
    run_fn set_hostname "Bad_Name"
    assert_eq 1 "$RC" "非法主机名退出非 0"
    assert_contains "lowercase DNS name" "$ERR" "非法主机名给出原因"
}

t_disable_swap_permanent_already_off() {
    stub swapon <<'EOF'
#!/usr/bin/env bash
echo ""
EOF
    run_fn disable_swap_permanent
    assert_eq 0 "$RC" "swap 未开时 rc 0"
    assert_contains "swap already off" "$OUT" "swap 未开时幂等返回"
}

t_node_prep_disable_swap_flag() {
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

t_node_prep_no_args_leaves_swap_alone() {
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
            FAIL=$((FAIL + 1))
            echo "  FAIL [$CURRENT] 无旗标不应处理 swap" >&2 ;;
        *) PASS=$((PASS + 1)) ;;
    esac
}

t_node_prep_rejects_unknown_option() {
    stub_root_id
    stub_host_tools
    run_fn do_node_prep --bogus
    assert_eq 1 "$RC" "未知选项退出非 0"
    assert_contains "unknown option" "$ERR" "未知选项给出原因"
}

finish
