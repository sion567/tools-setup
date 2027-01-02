#!/usr/bin/env bats
# kubeadm / kubectl 编排的用例（docs/脚本改进计划-POSIX日志与测试.md §4.4）。
# 背景：init / join / reset / cni 此前只有反向用例（已有集群状态时拒绝 init），正常路径零断言。
# kubeadm / kubectl / curl 全部是桩：调用记进合并日志 $CALLS，用来断言「跑了什么、什么顺序」；
# 碰系统的前置函数（sysctl、CNI 二进制、主机名…）换成记日志的桩。
# 不碰系统、不联网。运行: bash scripts/__tests__/run.sh test_mock_kubeadm
#
# 末尾带 skip 的几条是按《升级维护手册》9.2 的目标行为写的规格，9.2 落地时去掉 skip。

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script k8s-ops.sh          # 版本解析 / 升级用例；init / cni / reset 走 foreach_family
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1
export CALLS="$TMP_DIR/calls.log"    # 合并调用日志
NP_BASE="localhost,127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,.svc,.cluster.local"

stub kubeadm <<'EOF'
#!/usr/bin/env bash
echo "kubeadm $*" >> "$CALLS"
env | grep -iE '^no_proxy=' | sort > "$TMP_DIR/kubeadm.noproxy"
case "$*" in
    "version -o short") printf 'v%s\n' "${FAKE_KUBEADM_VERSION:-1.37.2}" ;;
    "config images list"*) cat "$TMP_DIR/kubeadm-images.txt" 2>/dev/null ;;
    "init --image-repository"*)
        echo "kubeadm: init stdout"
        if [ "${FAKE_KUBEADM_INIT_RC:-0}" -ne 0 ]; then
            echo "[preflight] some fatal error" >&2
            echo "error execution phase" >&2
            exit "$FAKE_KUBEADM_INIT_RC"
        fi
        mkdir -p "$K8S_ETC_DIR/manifests"
        : > "$K8S_ETC_DIR/admin.conf"       # 模拟真实副作用：init 成功后才有 admin.conf
        ;;
    "token create --print-join-command")
        echo "kubeadm join 10.0.0.1:6443 --token abc.123 --discovery-token-ca-cert-hash sha256:deadbeef" ;;
    "reset -f") rm -rf "$K8S_ETC_DIR" ;;
    "init phase addon all") ;;
esac
exit 0
EOF
stub kubectl <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$CALLS"
case "$*" in
    *"get ds kube-proxy"*) exit "${FAKE_KUBEPROXY_RC:-0}" ;;
    "apply -f "*) [ -f "$3" ] || { echo "kubectl: no such file: $3" >&2; exit 1; } ;;
esac
exit 0
EOF
# CNI 清单下载桩：把夹具写到 -o 指定的文件；FAKE_CURL_FAIL_FIRST / FAKE_CURL_FAIL_ALL 模拟源不可用
stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$CALLS"
out="" prev=""
for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done
case "$*" in
    *raw.githubusercontent.com*) [ -z "${FAKE_CURL_FAIL_FIRST:-}" ] || exit 22 ;;
esac
[ -z "${FAKE_CURL_FAIL_ALL:-}" ] || exit 28
[ -n "$out" ] && cat "$TMP_DIR/manifest.fixture" > "$out"
exit 0
EOF
stub systemctl <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$CALLS"
case "$*" in
    "is-active --quiet firewalld") [ -n "${FAKE_FIREWALLD_ACTIVE:-}" ] ;;
    *) exit 0 ;;
esac
EOF
stub swapon <<'EOF'
#!/usr/bin/env bash
cat "$TMP_DIR/swapon-show" 2>/dev/null || true
EOF
# S4 供应链校验要 sha256sum：真机都有（coreutils），这里透传真二进制——
# 哈希是纯本地计算，桩里做真算不碰系统；FAKE_STUBS_ONLY 下没有这条 command -v 会找不到
stub sha256sum <<'EOF'
#!/usr/bin/env bash
exec /usr/bin/sha256sum "$@"
EOF

# 在 bats_load_script 之后调用：把碰系统的前置函数换成往合并日志里记一步的桩
_init_overrides() {
    need_root() { :; }
    # init 收尾的 S1 硬化会读 kubelet 配置：指到测试临时区（不存在则跳过），不碰宿主机
    export KUBELET_CONFIG="$TMP_DIR/kubelet-config-missing.yaml"
    verify_containerd_cri() { echo "step: verify_containerd_cri" >> "$CALLS"; return 0; }
    set_hostname() { echo "step: set_hostname ${1:-}" >> "$CALLS"; }
    k8s_kernel_sysctl() { echo "step: k8s_kernel_sysctl" >> "$CALLS"; }
    cni_binaries() { echo "step: cni_binaries" >> "$CALLS"; }
    disable_swap_permanent() { echo "step: disable_swap_permanent" >> "$CALLS"; }
    use_apt_proxy() { :; }
    cluster_pod_cidr() { printf '%s' "${FAKE_CLUSTER_CIDR:-}"; }
    dump_kube_init_diag() { echo "step: dump_kube_init_diag" >> "$CALLS"; echo "--- crictl pods ---" >&2; }
}

# S4 供应链校验：真机行为 = 下载的字节与钉住的哈希一致。桩 curl 落盘的是夹具字节，
# 这里把夹具的真实哈希报给脚本（模拟「上游字节没变」）；坏哈希用例故意给错值。
# 不在桩里伪造哈希：校验逻辑对桩与真机走同一份代码（verify_manifest_sha256）。
# 接缝是重定义 cni_expected_sha256（不是环境变量：GUI 远端 sudo -E 保留会话环境，
# env 覆盖会让 CNI_SHA256_* 成为产品绕过面，review P2）。
_export_fixture_sha256() {
    local h=""
    [ -f "$TMP_DIR/manifest.fixture" ] && h=$(sha256sum "$TMP_DIR/manifest.fixture" | awk '{print $1}')
    eval "cni_expected_sha256() { printf '%s' \"$h\"; }"
}

# ---------------------------------------------------------------- init
@test "t_kubeadm_init_default_flags" {
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        assert_eq 0 "$RC" "$1: init rc"
        assert_eq "kubeadm init --image-repository registry.aliyuncs.com/google_containers --pod-network-cidr 10.244.0.0/16" \
            "$(grep '^kubeadm init ' "$CALLS")" "$1: default flags, no empty argument"
        assert_contains "[ok] control plane initialized" "$OUT" "$1: success message"
        assert_eq 1 "$(test -f "$HOME/.kube/config" && echo 1 || echo 0)" "$1: kubeconfig copied from \$k8s_etc for the invoking user"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_custom_flags" {
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init -a 192.168.1.10 -c 10.10.0.0/16 --hostname node-1
        assert_eq 0 "$RC" "$1: init rc"
        assert_contains -- "--apiserver-advertise-address 192.168.1.10" "$(grep '^kubeadm init ' "$CALLS")" "$1: -a"
        assert_contains -- "--pod-network-cidr 10.10.0.0/16" "$(grep '^kubeadm init ' "$CALLS")" "$1: -c"
        assert_eq "step: set_hostname node-1" "$(grep '^step: set_hostname' "$CALLS")" "$1: --hostname reaches set_hostname"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_runs_with_noproxy" {
    export no_proxy=localhost NO_PROXY=localhost       # 旧会话：只有 localhost
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        run_fn do_init
        assert_eq 0 "$RC" "$1: init rc"
        assert_eq "no_proxy=$NP_BASE" "$(grep '^no_proxy=' "$TMP_DIR/kubeadm.noproxy")" "$1: kubeadm sees the full no_proxy baseline"
        assert_eq "NO_PROXY=$NP_BASE" "$(grep '^NO_PROXY=' "$TMP_DIR/kubeadm.noproxy")" "$1: upper-case variant too"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_refuses_existing_state" {
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        mkdir -p "$K8S_ETC_DIR"; : > "$K8S_ETC_DIR/admin.conf"
        : > "$CALLS"
        run_fn do_init
        assert_eq 1 "$RC" "$1: refuses"
        assert_contains "existing control-plane state found" "$ERR" "$1: explains"
        assert_eq "" "$(grep '^kubeadm init ' "$CALLS")" "$1: kubeadm init never runs"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_swap_requires_flag" {
    printf '/swapfile file 2G 0B -1 /swapfile\n' > "$TMP_DIR/swapon-show"
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        assert_eq 1 "$RC" "$1: swap on + no flag -> refuses"
        assert_contains "swap is ON" "$ERR" "$1: says why"
        assert_eq "" "$(grep '^kubeadm init ' "$CALLS")" "$1: kubeadm init not attempted"
        rm -rf "$K8S_ETC_DIR"; : > "$CALLS"
        run_fn do_init --disable-swap
        assert_eq 0 "$RC" "$1: with the flag init proceeds"
        assert_eq "step: disable_swap_permanent" "$(grep '^step: disable_swap' "$CALLS")" "$1: swap is turned off first"
        assert_eq 1 "$(grep -c '^kubeadm init ' "$CALLS")" "$1: then init runs"
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_failure_dumps_diagnostics" {
    export FAKE_KUBEADM_INIT_RC=1
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        assert_eq 1 "$RC" "$1: init rc"
        assert_contains "error execution phase" "$ERR" "$1: kubeadm's own stderr is not hidden"
        assert_contains "[ERROR] kubeadm init failed - diagnostics below" "$ERR" "$1: announces diagnostics"
        assert_contains "--- crictl pods ---" "$ERR" "$1: diagnostics collected"
        assert_contains "reset -y" "$ERR" "$1: tells how to retry"
        assert_contains "step: dump_kube_init_diag" "$(cat "$CALLS")" "$1: diag hook ran"
    }
    foreach_family _chk_init
}

@test "t_kube_init_diag_oom_section" {
    # 真实 dump_kube_init_diag（不走 _init_overrides 的桩）：kubeadm init 失败时要能回答
    # 「静态 Pod 是不是被 OOM Killer 杀的」——dmesg 为主、journalctl -k 兜底、两边干净要明说。
    # dmesg/journalctl 的输出由 $TMP_DIR 下的文件控制，三个场景共用一套桩。
    _chk_diag() {
        stub crictl <<'EOF'
#!/usr/bin/env bash
case "$1" in
    pods) echo "PODID   STATE   NAME" ;;
    ps) echo "cid123  Exited  kube-apiserver" ;;
    logs) echo "etcd: no entry" ;;
    images) echo "registry.local/google_containers/pause:3.10" ;;
esac
exit 0
EOF
        stub dmesg <<'EOF'
#!/usr/bin/env bash
[ -f "$TMP_DIR/dmesg-out" ] && cat "$TMP_DIR/dmesg-out"
exit 0
EOF
        stub journalctl <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-k" ]; then
    [ -f "$TMP_DIR/journal-k" ] && cat "$TMP_DIR/journal-k"
else
    echo "kubelet: starting"
fi
exit 0
EOF
        # 场景1: dmesg 有 OOM 记录 → 直接展示
        printf '[Sun Dec 29 23:59:59 2026] Out of memory: Killed process 999 (kube-apiserver) total-vm:2100000kB\n' > "$TMP_DIR/dmesg-out"
        rm -f "$TMP_DIR/journal-k"
        run_fn dump_kube_init_diag
        assert_contains "--- kernel OOM check ---" "$ERR" "$1: OOM section header"
        assert_contains "Killed process 999 (kube-apiserver)" "$ERR" "$1: dmesg OOM line shown"

        # 场景2: dmesg 沉默但 journalctl -k 有（dmesg 受限/被裁剪的机器）→ 兜底生效
        : > "$TMP_DIR/dmesg-out"
        printf 'Dec 30 08:00:00 node kernel: Out of memory: Killed process 1234 (etcd) total-vm:1500000kB\n' > "$TMP_DIR/journal-k"
        run_fn dump_kube_init_diag
        assert_contains "Killed process 1234 (etcd)" "$ERR" "$1: journalctl -k fallback"

        # 场景3: 两边都没有 OOM → 明说"不是内存压力"，别让排查的人再绕一遍
        printf 'Dec 30 08:00:00 node kernel: usb 1-1: new high-speed USB device number 4\n' > "$TMP_DIR/journal-k"
        run_fn dump_kube_init_diag
        assert_contains "(no OOM records" "$ERR" "$1: explicit no-OOM verdict"
        assert_not_contains "Killed process" "$ERR" "$1: clean case has no OOM lines"
    }
    foreach_family _chk_diag
}

@test "t_kubeadm_init_preflight_before_kubeadm" {
    # 「半好半坏」那次的回归：内核参数、CNI 二进制必须在 kubeadm init 之前就位
    # （rhel 的 CNI 二进制在 k8s 安装步骤里做，do_init 里没有这一步）
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        assert_eq 0 "$RC" "$1: init rc"
        local init_line sys_line cni_line
        init_line="$(grep -n '^kubeadm init ' "$CALLS" | cut -d: -f1)"
        sys_line="$(grep -n '^step: k8s_kernel_sysctl' "$CALLS" | cut -d: -f1)"
        assert_eq 1 "$(( ${sys_line:-999} < ${init_line:-0} ))" "$1: kernel sysctl before kubeadm init"
        if [ "$1" = setup-deb.sh ]; then
            cni_line="$(grep -n '^step: cni_binaries' "$CALLS" | cut -d: -f1)"
            assert_eq 1 "$(( ${cni_line:-999} < ${init_line:-0} ))" "setup-deb.sh: CNI binaries before kubeadm init"
        fi
    }
    foreach_family _chk_init
}

@test "t_kubeadm_init_rhel_guards_die_without_flags" {
    export FAKE_FIREWALLD_ACTIVE=1
    _chk_init() {
        _init_overrides
        export HOME="$TMP_DIR/home" K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        : > "$CALLS"
        run_fn do_init
        if [ "$1" = setup-rhel.sh ]; then
            assert_eq 1 "$RC" "rhel: active firewalld without --disable-firewall refuses"
            assert_contains "firewalld is ACTIVE" "$ERR" "rhel: explains"
            rm -rf "$K8S_ETC_DIR"; : > "$CALLS"
            run_fn do_init --disable-firewall
            assert_eq 0 "$RC" "rhel: --disable-firewall proceeds"
            assert_contains "systemctl disable --now firewalld" "$(cat "$CALLS")" "rhel: firewalld disabled first"
        else
            assert_eq 0 "$RC" "deb: has no firewalld step, init proceeds"
        fi
    }
    foreach_family _chk_init
}

# ---------------------------------------------------------------- join / reset
@test "t_kubeadm_join_prints_command" {
    _chk_join() {
        need_root() { :; }
        run_fn do_join
        assert_eq 0 "$RC" "$1: rc"
        assert_contains "Run this ON EACH WORKER node" "$OUT" "$1: says where to run it"
        assert_contains "kubeadm join 10.0.0.1:6443 --token abc.123" "$OUT" "$1: join command printed verbatim"
    }
    foreach_family _chk_join
}

@test "t_kubeadm_reset_confirmation_matrix" {
    _chk_reset() {
        need_root() { :; }
        export K8S_ETC_DIR="$TMP_DIR/k8s-etc-$1"
        mkdir -p "$K8S_ETC_DIR"; : > "$K8S_ETC_DIR/admin.conf"
        : > "$CALLS"
        run_fn do_reset                     # stdin 不是终端、没有 -y
        assert_eq 1 "$RC" "$1: refuses without -y"
        assert_contains "Non-interactive; add -y to confirm" "$ERR" "$1: explains"
        assert_eq "" "$(grep 'kubeadm reset' "$CALLS")" "$1: kubeadm reset not called"
        run_fn do_reset -y
        assert_eq 0 "$RC" "$1: -y runs"
        assert_eq "kubeadm reset -f" "$(grep 'kubeadm reset' "$CALLS")" "$1: exactly 'kubeadm reset -f'"
    }
    foreach_family _chk_reset
}

# ---------------------------------------------------------------- CNI
_FLANNEL_FIXTURE='apiVersion: v1
kind: Namespace
metadata:
  name: kube-flannel
---
  net-conf.json: |
    {
      "Network": "10.244.0.0/16",
      "Backend": {
        "Type": "vxlan"
      }
    }
---
        image: docker.io/rancher/mirrored-flannelcni-flannel-cni-plugin:v1.5.1
---
        image: docker.io/rancher/mirrored-flannelcni-flannel:v0.25.1
---
        image: docker.io/rancher/mirrored-flannel:v0.26.7
---
        image: ghcr.io/flannel-io/flannel-cni-plugin:v1.5.1
---
        image: ghcr.io/flannel-io/flannel:v0.26.7
'
_CALICO_FIXTURE='# - name: CALICO_IPV4POOL_CIDR
#   value: "192.168.0.0/16"
        image: docker.io/calico/node:v3.33.0
'

@test "t_kubeadm_cni_flannel_rewrites_both_image_generations" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    _chk_cni() {
        _init_overrides
        _export_fixture_sha256
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel -c 10.244.0.0/16
        assert_eq 0 "$RC" "$1: cni rc"
        local f="$K8S_MANIFEST_TMP/kube-flannel.yml"
        assert_grep_count 'image: docker.io/flannel/flannel-cni-plugin:v1.5.1$' "$f" 2 "$1: cni-plugin images -> flannel/flannel-cni-plugin"
        assert_grep_count 'image: docker.io/flannel/flannel:v0.26.7$' "$f" 2 "$1: flannel images -> flannel/flannel (not truncated by the prefix rule)"
        assert_grep_count 'image: docker.io/flannel/flannel:v0.25.1$' "$f" 1 "$1: the old mirrored-flannelcni-flannel name is rewritten too"
        assert_eq 0 "$(grep -c 'rancher/mirrored\|ghcr.io/flannel-io' "$f")" "$1: no upstream reference left"
        assert_eq 1 "$(grep -c '"Network": "10.244.0.0/16"' "$f")" "$1: network kept"
        assert_eq "kubectl apply -f $f" "$(grep '^kubectl apply' "$CALLS")" "$1: applies the rewritten file"
    }
    foreach_family _chk_cni
}

@test "t_kubeadm_cni_flannel_cidr_from_cluster" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    export FAKE_CLUSTER_CIDR=10.33.0.0/16
    _chk_cni() {
        _init_overrides
        _export_fixture_sha256
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 0 "$RC" "$1: cni rc"
        assert_eq 1 "$(grep -c '"Network": "10.33.0.0/16"' "$K8S_MANIFEST_TMP/kube-flannel.yml")" "$1: -c not given -> cluster pod CIDR"
        assert_eq "" "$(printf '%s\n' "$OUT" | sed -n '/differs from cluster pod CIDR/p')" "$1: no mismatch warning"
        rm -f "$K8S_MANIFEST_TMP/kube-flannel.yml"; : > "$CALLS"
        run_fn do_cni flannel -c 10.99.0.0/16
        assert_contains "[warn] -c 10.99.0.0/16 differs from cluster pod CIDR 10.33.0.0/16" "$OUT" "$1: explicit -c differing from the cluster warns"
    }
    foreach_family _chk_cni
}

@test "t_kubeadm_cni_source_fallback" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    export FAKE_CURL_FAIL_FIRST=1
    _chk_cni() {
        _init_overrides
        _export_fixture_sha256
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 0 "$RC" "$1: cni rc with the first source timing out"
        assert_eq 2 "$(grep -c '^curl ' "$CALLS")" "$1: two sources tried"
        assert_contains "[ok] downloaded from: https://gitee.com/mirrors/flannel/raw/v0.29.0/Documentation/kube-flannel.yml" "$OUT" "$1: second source used"
    }
    foreach_family _chk_cni
    export FAKE_CURL_FAIL_ALL=1
    unset FAKE_CURL_FAIL_FIRST
    _chk_cni() {
        _init_overrides
        _export_fixture_sha256
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 1 "$RC" "$1: all sources down -> die"
        assert_contains "download failed: all flannel manifest sources unreachable" "$ERR" "$1: explains"
        assert_eq "" "$(grep '^kubectl apply' "$CALLS")" "$1: nothing applied"
    }
    foreach_family _chk_cni
}

@test "t_kubeadm_cni_calico_pool_cidr" {
    printf '%s' "$_CALICO_FIXTURE" > "$TMP_DIR/manifest.fixture"
    _chk_cni() {
        _init_overrides
        _export_fixture_sha256
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni calico -c 10.10.0.0/16
        assert_eq 0 "$RC" "$1: cni rc"
        local f="$K8S_MANIFEST_TMP/calico.yaml"
        assert_grep_count '^ *- name: CALICO_IPV4POOL_CIDR$' "$f" 1 "$1: pool CIDR block uncommented"
        assert_grep_count '^ *value: "10.10.0.0/16"$' "$f" 1 "$1: pool CIDR = pod CIDR"
        assert_eq "" "$(grep '^kubeadm init ' "$CALLS")" "$1: calico path does not touch kubeadm"
    }
    foreach_family _chk_cni
}

# S4 供应链：下载的字节必须命中钉住的 SHA256，不匹配就丢弃清单并拒绝 apply。
# 两家族共用同一份 verify_manifest_sha256（common.sh），各跑一遍防漂移
@test "t_kubeadm_cni_sha256_mismatch_rejects" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        cni_expected_sha256() { printf '%s' "deadbeef0000000000000000000000000000000000000000000000000000dead"; }
        run_fn do_cni flannel
        assert_eq 1 "$RC" "$1: flannel hash mismatch -> die"
        assert_contains "checksum mismatch" "$ERR" "$1: explains"
        assert_eq "" "$(grep '^kubectl apply' "$CALLS")" "$1: nothing applied"
        assert_eq 0 "$(test -f "$K8S_MANIFEST_TMP/kube-flannel.yml" && echo 1 || echo 0)" "$1: tampered manifest removed"
    }
    foreach_family _chk_cni
    printf '%s' "$_CALICO_FIXTURE" > "$TMP_DIR/manifest.fixture"
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        cni_expected_sha256() { printf '%s' "deadbeef0000000000000000000000000000000000000000000000000000dead"; }
        run_fn do_cni calico -c 10.244.0.0/16
        assert_eq 1 "$RC" "$1: calico hash mismatch -> die"
        assert_contains "checksum mismatch" "$ERR" "$1: explains"
        assert_eq "" "$(grep '^kubectl apply' "$CALLS")" "$1: nothing applied"
        assert_eq 0 "$(test -f "$K8S_MANIFEST_TMP/calico.yaml" && echo 1 || echo 0)" "$1: tampered manifest removed"
    }
    foreach_family _chk_cni
}

# S4 供应链：维护者升 tag 忘了更新哈希表（空哈希）也必须拒绝，不能跳过校验直接 apply（review P2 补用例）
@test "t_kubeadm_cni_missing_pinned_hash_rejects" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    _chk_cni() {
        _init_overrides
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        cni_expected_sha256() { printf '%s' ""; }
        run_fn do_cni flannel
        assert_eq 1 "$RC" "$1: empty pinned hash -> die"
        assert_contains "no SHA256 pinned" "$ERR" "$1: explains"
        assert_eq "" "$(grep '^kubectl apply' "$CALLS")" "$1: nothing applied"
    }
    foreach_family _chk_cni
}

# S4 供应链：flannel 跟 master 会把没验证过的上游改动直接 apply 进集群 —— 清单 URL 必须钉 release tag。
# FAIL_FIRST 让回退真走到第二个源：日志里能看到 raw.githubusercontent 与 gitee 两条钉住 tag 的 URL
@test "t_kubeadm_cni_urls_pinned_to_release_tag" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    export FAKE_CURL_FAIL_FIRST=1
    _chk_cni() {
        _init_overrides
        _export_fixture_sha256
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 0 "$RC" "$1: cni rc"
        local urls
        urls=$(grep '^curl ' "$CALLS" | grep -o 'https://[^ ]*' || true)
        assert_eq 0 "$(printf '%s\n' "$urls" | grep -c '/master/' || true)" "$1: no manifest URL tracks master"
        assert_eq 1 "$(printf '%s\n' "$urls" | grep -c 'raw.githubusercontent.com.*v0\.29\.0/' || true)" "$1: raw.githubusercontent pinned to v0.29.0"
        assert_eq 1 "$(printf '%s\n' "$urls" | grep -c 'gitee.com/mirrors/flannel/raw/v0\.29\.0/' || true)" "$1: gitee mirror pinned to v0.29.0"
        unset FAKE_CURL_FAIL_FIRST
    }
    foreach_family _chk_cni
}

@test "t_kubeadm_cni_addon_backfill_only_when_kube_proxy_missing" {
    printf '%s' "$_FLANNEL_FIXTURE" > "$TMP_DIR/manifest.fixture"
    export FAKE_KUBEPROXY_RC=1
    _chk_cni() {
        _init_overrides
        _export_fixture_sha256
        export K8S_MANIFEST_TMP="$TMP_DIR/manifest-$1"
        mkdir -p "$K8S_MANIFEST_TMP"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq 0 "$RC" "$1: cni rc"
        assert_contains "kubeadm init phase addon all" "$(cat "$CALLS")" "$1: kube-proxy missing -> addon phase"
        export FAKE_KUBEPROXY_RC=0
        rm -f "$K8S_MANIFEST_TMP/kube-flannel.yml"; : > "$CALLS"
        run_fn do_cni flannel
        assert_eq "" "$(grep 'init phase addon' "$CALLS")" "$1: kube-proxy present -> no addon phase"
    }
    foreach_family _chk_cni
}

# ---------------------------------------------------------------- 版本解析 / 升级（k8s-ops.sh）
stub apt-get <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
stub apt-cache <<'EOF'
#!/usr/bin/env bash
echo "   kubeadm | ${FAKE_APT_KUBEADM:-1.37.2-1.1} | https://pkgs.k8s.io/core:/stable:/v1.37/deb  Packages"
echo "   kubeadm | 1.37.1-1.1 | https://pkgs.k8s.io/core:/stable:/v1.37/deb  Packages"
EOF
# dnf 桩按真机行为建模（Alma 9 dnf 4.14 / Alma 10 dnf 4.20 / openEuler 25.09 dnf 4.16 / Fedora 45 dnf5 5.4.6 实测）：
#  - k8s_repo 写的 repo 文件带 exclude= 版本锁：不带绕过旗标（dnf_excl 给的两个之一）一行都不出。
#    旧桩无条件出行，resolve_series_version 漏了旗标在真机上恒为 no package found，套件却是绿的；
#  - repoquery 按版本升序输出，行尾带一个空格（dnf4 实测如此）；
#  - FAKE_DNF_VERSION 是 dnf5 横幅（"dnf5 version 5.x"）时按 dnf5 建模：repoquery 没有 --showduplicates
#    （默认就列全部版本），带了就 Unknown argument rc=2；
#  - 每次调用的参数记到 $TMP_DIR/dnf-query.log 供断言
stub dnf <<'EOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$TMP_DIR/dnf-query.log"
case " $* " in
    *" --version "*) printf '%s\n' "${FAKE_DNF_VERSION:-4.20.0}"; exit 0 ;;
esac
case "${FAKE_DNF_VERSION:-}" in
    *"version 5"*)
        case " $* " in *" repoquery "*)
            case " $* " in
                *" --showduplicates "*|*" --showduplicates="*)
                    echo 'Unknown argument "--showduplicates" for command "repoquery".' >&2; exit 2 ;;
            esac ;;
        esac ;;
esac
bypass=0
for a in "$@"; do
    case "$a" in
        --disableexcludes=kubernetes|--setopt=disable_excludes=kubernetes) bypass=1 ;;
    esac
done
[ "$bypass" = 1 ] || exit 0
s="${FAKE_DNF_SERIES:-1.37}"
printf '%s.0-150500.1.1 \n%s.1-150500.1.1 \n%s \n' "$s" "$s" "${FAKE_DNF_KUBEADM:-$s.2-150500.1.1}"
exit 0
EOF

@test "t_kubeadm_series_version_parsing" {
    # shellcheck disable=SC2034
    PKG=apt
    run_fn resolve_series_version 1.37
    assert_eq "1.37.2 1.37.2-1.1" "$OUT" "apt: upstream version + full package version"
    PKG=dnf
    run_fn resolve_series_version 1.37
    assert_eq "1.37.2 1.37.2-150500.1.1" "$OUT" "dnf: distro suffix stripped for kubeadm"
}

@test "t_kubeadm_series_version_dnf_bypasses_exclude_and_takes_newest" {
    # 真机事实（Alma 9/10 实测）：查询不绕过 repo 的 exclude 就一行都查不到；列表按版本升序，
    # 取第一行会拿到系列里最老的补丁版（apt 的 madison 才是新到旧）
    # shellcheck disable=SC2034
    PKG=dnf
    rm -f "$TMP_DIR/dnf-query.log"
    run_fn resolve_series_version 1.37
    assert_eq 0 "$RC" "dnf: resolves with the repo exclude in place"
    assert_eq "1.37.2 1.37.2-150500.1.1" "$OUT" "newest patch of the series, trailing space trimmed"
    local args; args=$(cat "$TMP_DIR/dnf-query.log")
    assert_contains "--disableexcludes=kubernetes" "$args" "query bypasses the repo exclude (same flag as install)"
    assert_contains "repoquery" "$args" "goes through repoquery (native arch only, self-defined format)"
    PKG=apt
}

@test "t_kubeadm_series_version_dnf5_repoquery_has_no_showduplicates" {
    # 真机事实（Fedora 45 / dnf5 5.4.6 实测）：repoquery 没有 --showduplicates（默认就列全部版本），
    # 带了就 Unknown argument rc=2；--disableexcludes 也不认，绕过 exclude 只能走 setopt
    # shellcheck disable=SC2034
    PKG=dnf
    export FAKE_DNF_VERSION="dnf5 version 5.4.6.0"
    rm -f "$TMP_DIR/dnf-query.log"
    run_fn resolve_series_version 1.37
    assert_eq 0 "$RC" "dnf5: resolves with the repo exclude in place"
    assert_eq "1.37.2 1.37.2-150500.1.1" "$OUT" "dnf5: newest patch of the series"
    local args; args=$(cat "$TMP_DIR/dnf-query.log")
    assert_contains "--setopt=disable_excludes=kubernetes" "$args" "dnf5 bypasses the repo exclude via setopt"
    assert_not_contains "--showduplicates" "$args" "repoquery is called without the dnf4-only flag"
    unset FAKE_DNF_VERSION
    PKG=apt
}

@test "t_kubeadm_series_version_strips_apt_epoch" {
    # 回归（升级维护手册 9.1 第二行）：apt-cache 带 epoch 时，传给 kubeadm upgrade apply 的版本不能带 "1:"
    # shellcheck disable=SC2034
    PKG=apt
    export FAKE_APT_KUBEADM=1:1.38.2-1.1
    run_fn resolve_series_version 1.38
    assert_eq "1.38.2 1:1.38.2-1.1" "$OUT" "apt epoch stripped from the upstream version, kept for the package version"
    unset FAKE_APT_KUBEADM
}

@test "t_kubeadm_resolve_target_stays_clean_while_apt_is_busy" {
    # 回归（2027-01-01 复查 P1）：apt_wait_idle 的进度行原本打 stdout，而 resolve_series_version 是在
    # $(…) 里被 resolve_upgrade_target 调用的——真机复现 "Target: v[info] (from v1.37.2)"：
    # 进度行混进解析结果，read 把第一行 "[info] waiting …" 当成了版本号
    # shellcheck disable=SC2034
    PKG=apt
    export FAKE_APT_KUBEADM=1.37.3-1.1
    mkdir -p "$TMP_DIR/proc/777"
    printf 'dpkg\n' > "$TMP_DIR/proc/777/comm"
    export APT_PROC_DIR="$TMP_DIR/proc" APT_IDLE_WAIT=10 APT_IDLE_POLL=1
    stub sleep <<'EOF'
#!/usr/bin/env bash
printf 'sleep\n' > "$TMP_DIR/proc/777/comm"
exit 0
EOF
    run_fn resolve_upgrade_target ""
    assert_eq 0 "$RC" "resolves while the package manager is busy"
    assert_eq "No series given; using current series: v1.37
Target: v1.37.3 (from v1.37.2)" "$OUT" "stdout is only the resolution lines"
    assert_contains "waiting for package manager to become idle (dpkg)" "$ERR" "progress goes to stderr"
    # 还原全局 no-op sleep 桩，别让后面的用例吃到这里的行为
    stub sleep <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    unset FAKE_APT_KUBEADM
    PKG=dnf
}

@test "t_kubeadm_upgrade_already_latest" {
    # shellcheck disable=SC2034
    PKG=apt
    run_fn resolve_upgrade_target ""
    assert_eq 0 "$RC" "already at the latest patch -> exit 0"
    assert_contains "using current series: v1.37" "$OUT" "series defaults to the running one"
    assert_eq "[STATUS] skipped" "$(printf '%s\n' "$OUT" | sed -n '$p')" "reports skipped (last line, as the GUI reads it)"
}

@test "t_kubeadm_upgrade_no_package_for_series" {
    # shellcheck disable=SC2034
    PKG=apt
    export FAKE_APT_KUBEADM=1.36.2-1.1          # 仓库里只剩 1.36 / 1.37
    run_fn resolve_upgrade_target 1.30
    assert_eq 1 "$RC" "no package -> die"
    assert_contains "no package found for series v1.30 (pkgs.k8s.io keeps only the last 3 minors)" "$ERR" "explains the 3-minor window"
}

# ---- 9.2 升级链（规格原为 skip 占位，随落地逐条转实；规格见改进文档 §7.2 / §7.3）----
# （原 skip 占位 t_kubeadm_install_pkgs_unlock_scope / t_kubeadm_upgrade_control_sequence /
#   t_upgrade_node_role_order 已随 9.2 落地转为实装，断言见 k8s-ops.bats 的
#   t_install_k8s_pkgs_unholds_only_requested_apt、
#   t_upgrade_control_full_flow_backup_apply_drain_uncordon、
#   t_upgrade_node_refuses_first_control_plane / t_upgrade_node_full_flow_*；
#   t_k8s_update_refuses_minor_bump 是生成物动作，两家族对称用例在
#   debian_13.bats / rocky_9.bats。）

@test "t_upgrade_target_refuses_downgrade_and_minor_skip" {
    # §7.3-4：装 kubeadm 包之前拒绝降级和跳 minor——脚本是先装目标版本的 kubeadm
    # 再 upgrade apply，传低系列会先把 kubeadm 降级，等 apply 失败已经晚了
    # shellcheck disable=SC2034
    PKG=apt
    export FAKE_KUBEADM_VERSION=1.38.2
    export FAKE_APT_KUBEADM=1.37.4-1.1
    run_fn resolve_upgrade_target 1.37
    assert_eq 1 "$RC" "降级拒绝"
    assert_contains "refusing to downgrade: current v1.38.2 -> target v1.37.4" "$ERR" "报错带当前与目标版本"

    export FAKE_KUBEADM_VERSION=1.37.2
    export FAKE_APT_KUBEADM=1.39.1-1.1
    run_fn resolve_upgrade_target 1.39
    assert_eq 1 "$RC" "跳 minor 拒绝"
    assert_contains "refusing to skip minors" "$ERR" "报错说明逐 minor 升级"
    assert_contains "v1.37 -> v1.38" "$ERR" "给出合法路径提示"

    # 放行面：同系列更高补丁 + 跨一个 minor
    export FAKE_APT_KUBEADM=1.37.3-1.1
    run_fn resolve_upgrade_target 1.37
    assert_eq 0 "$RC" "同系列更高补丁放行"
    export FAKE_APT_KUBEADM=1.38.2-1.1
    run_fn resolve_upgrade_target 1.38
    assert_eq 0 "$RC" "跨一个 minor 放行"
    unset FAKE_KUBEADM_VERSION FAKE_APT_KUBEADM
}

# ---------------------------------------------------------------- upgrade-precheck（手册 5.0、§7.3-1/2/11）
_precheck_env() { # 共用桩：worker/控制面无关的只读检查；FAKE_* 控制各项结论
    # shellcheck disable=SC2034
    PKG=apt
    export FAKE_KUBEADM_VERSION="${FAKE_KUBEADM_VERSION:-1.37.2}"
    # CNI 二进制落点重定向到临时目录（k8s-ops.sh 的 precheck 读同名变量）
    mkdir -p "$TMP_DIR/cni-bin"
    printf '#!/bin/sh\n' > "$TMP_DIR/cni-bin/loopback"
    chmod +x "$TMP_DIR/cni-bin/loopback"
    export CNI_BIN_DIR="$TMP_DIR/cni-bin"
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    stub stat <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *%T*) printf '%s\n' "${FAKE_CGROUP:-cgroup2fs}" ;;
esac
exit 0
EOF
    stub containerd <<'EOF'
#!/usr/bin/env bash
# 默认 2.x：目标系列默认取当前（1.37），1.36+ 要求 containerd 2.x
printf 'containerd github.com/containerd/containerd %s 8e5b673\n' "${FAKE_CONTAINERD_VERSION:-v2.1.3}"
EOF
    stub crictl <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *info*) exit "${FAKE_CRI_RC:-0}" ;;
esac
exit 0
EOF
    stub ctr <<'EOF'
#!/usr/bin/env bash
cat "$TMP_DIR/ctr-images.txt" 2>/dev/null
exit 0
EOF
    stub kubectl <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"get cm kubeadm-config"*) cat "$TMP_DIR/kubeadm-cm" 2>/dev/null; exit 0 ;;
    *"kube-flannel"*) exit "${FAKE_FLANNEL_RC:-0}" ;;
esac
exit 0
EOF
}

@test "t_upgrade_precheck_cgroup_v2" {
    _precheck_env
    export FAKE_CGROUP="cgroup2fs"
    run_fn do_upgrade_precheck
    assert_eq 0 "$RC" "cgroup v2 rc 0"
    assert_contains "[ok]   cgroup v2 : cgroup2fs" "$OUT"
    export FAKE_CGROUP="tmpfs"   # cgroup v1 / 混合层级
    run_fn do_upgrade_precheck
    assert_eq 1 "$RC" "cgroup v1 判失败"
    assert_contains "[fail] cgroup v2 : got 'tmpfs'" "$OUT"
    assert_contains "[STATUS] failed" "$OUT" "有失败项按 failed 收尾"
}

@test "t_upgrade_precheck_containerd_by_series" {
    _precheck_env
    # 目标 1.38：kubeadm >= 1.36 只配 containerd 2.x，1.x 拒绝（不按已装 kubeadm 判）
    export FAKE_APT_KUBEADM=1.38.2-1.1
    export FAKE_CONTAINERD_VERSION="v1.7.27"
    run_fn do_upgrade_precheck -k 1.38
    assert_eq 1 "$RC" "目标 1.38 拒绝 containerd 1.x"
    assert_contains "v1.38 requires containerd 2.x" "$OUT"
    export FAKE_CONTAINERD_VERSION="v2.1.3"
    export FAKE_KUBEADM_VERSION=1.38.2
    run_fn do_upgrade_precheck -k 1.38
    assert_eq 0 "$RC" "containerd 2.x 放行"
    # 目标 1.35：1.7 仍够（1.35 是最后一个支持 1.7 的系列），但要打 EOL 提示
    export FAKE_KUBEADM_VERSION=1.35.1
    export FAKE_APT_KUBEADM=1.35.3-1.1
    export FAKE_CONTAINERD_VERSION="v1.7.27"
    run_fn do_upgrade_precheck -k 1.35
    assert_eq 0 "$RC" "目标 1.35 放行 containerd 1.7"
    assert_contains "EOL upstream" "$OUT"
    unset FAKE_KUBEADM_VERSION FAKE_APT_KUBEADM
}

@test "t_upgrade_precheck_images_for_target" {
    _precheck_env
    export FAKE_KUBEADM_VERSION=1.37.2
    printf 'imageRepository: registry.aliyuncs.com/google_containers\n' > "$TMP_DIR/kubeadm-cm"
    cat > "$TMP_DIR/kubeadm-images.txt" <<'EOF'
registry.aliyuncs.com/google_containers/kube-apiserver:v1.37.2
registry.aliyuncs.com/google_containers/kube-controller-manager:v1.37.2
registry.aliyuncs.com/google_containers/pause:3.10
EOF
    cp "$TMP_DIR/kubeadm-images.txt" "$TMP_DIR/ctr-images.txt"
    run_fn do_upgrade_precheck
    assert_eq 0 "$RC" "目标镜像全部在场 rc 0"
    assert_contains "all 3 target images already in the local store" "$OUT"
    # 缺 2 张只 warn 不 fail；pause tag 与 sandbox_image 不一致也 warn（§7.3-2）
    printf 'registry.aliyuncs.com/google_containers/kube-apiserver:v1.37.2\n' > "$TMP_DIR/ctr-images.txt"
    printf '    sandbox_image = "registry.aliyuncs.com/google_containers/pause:3.9"\n' > "$TMP_DIR/containerd-config.toml"
    CONTAINERD_CONFIG_FILE="$TMP_DIR/containerd-config.toml" run_fn do_upgrade_precheck
    assert_eq 0 "$RC" "缺镜像 / pause 偏差只 warn，不判失败"
    assert_contains "2 of 3 missing locally" "$OUT" "缺镜像逐条 warn 并计数"
    assert_contains "not in local image store: registry.aliyuncs.com/google_containers/pause:3.10" "$OUT"
    assert_contains "sandbox_image is registry.aliyuncs.com/google_containers/pause:3.9" "$OUT" \
        "sandbox_image 与目标 pause 不一致要提示"
    assert_contains "target needs pause:3.10" "$OUT"
    unset FAKE_KUBEADM_VERSION
}

@test "t_upgrade_precheck_version_skew_and_repo_hint" {
    _precheck_env
    export FAKE_KUBEADM_VERSION=1.37.2
    # 跳 minor：precheck 报失败（硬闸在 resolve_upgrade_target，这里先报给人看）
    export FAKE_APT_KUBEADM=1.39.1-1.1
    FAKE_CONTAINERD_VERSION="v2.1.3"
    run_fn do_upgrade_precheck -k 1.39
    assert_eq 1 "$RC" "跳 minor 判失败"
    assert_contains "[fail] version   : v1.39 skips minors from v1.37.2" "$OUT"
    # 仓库没切到目标系列：解析不到目标补丁版，提示先跑 repo-switch（§7.3-1 的前置链）
    export FAKE_APT_KUBEADM=1.30.0-1.1
    run_fn do_upgrade_precheck -k 1.38
    assert_contains "cannot resolve latest patch of v1.38" "$OUT"
    assert_contains "repo-switch -k 1.38" "$OUT"
    # 窗口内：报 ok
    export FAKE_APT_KUBEADM=1.38.2-1.1
    run_fn do_upgrade_precheck -k 1.38
    assert_contains "[ok]   version   : v1.37.2 -> v1.38.x (in-window)" "$OUT"
    unset FAKE_KUBEADM_VERSION FAKE_APT_KUBEADM
}
