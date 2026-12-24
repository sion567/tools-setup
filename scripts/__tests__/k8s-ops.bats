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
    assert_eq "drain node1 --ignore-daemonsets --delete-emptydir-data" \
        "$(sed -n 's/^kubectl //p' "$TMP_DIR/kubectl.log" | grep '^drain ')" \
        "不带 --force 时没有空参数残留"
    rm -f "$TMP_DIR/kubectl.log"
    ASSUME=1 run_fn do_drain node1 --force -y
    assert_eq 0 "$RC" "drain --force rc 0"
    assert_eq "drain node1 --ignore-daemonsets --delete-emptydir-data --force" \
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
