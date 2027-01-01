#!/usr/bin/env bats
# 安全基线（S1）/ 巡检（S2）用例（docs/2027-0101-todo.md 安全加固 S1/S2）：
#   * apiserver 审计日志 / kubelet readOnlyPort=0 的清单打补丁（幂等）；--anonymous-auth 不动
#   * 清单补丁的安全网：先备份、原地覆写保权限、改完等 apiserver 回来、回不来就回滚
#   * k8s-ops harden 动作（控制面限定）+ status 安全基线只提示、不判 failed
#   * 待装安全更新数量（apt security / dnf --security）
#   * 组件 EOL / 已知问题版本标记
# 全部用 $TMP_DIR 夹具与桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh security-baseline

source "$BATS_TEST_DIRNAME/bats-helper.sh"

_make_k8s_fixture() { # $1=根目录；生成 kube-apiserver 清单（未加固）与 kubelet 配置
    local root="$1"
    mkdir -p "$root/manifests" "$root/audit"
    cat > "$root/manifests/kube-apiserver.yaml" <<'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: kube-apiserver
  namespace: kube-system
spec:
  containers:
  - command:
    - kube-apiserver
    - --advertise-address=10.0.0.1
    - --secure-port=6443
    name: kube-apiserver
  volumeMounts:
    - mountPath: /etc/ssl/certs
      name: ca-certs
      readOnly: true
  hostNetwork: true
  volumes:
  - hostPath:
      path: /etc/ssl/certs
      type: DirectoryOrCreate
    name: ca-certs
EOF
    cat > "$root/kubelet.yaml" <<'EOF'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
cgroupDriver: systemd
EOF
}

_stub_systemctl_ok() {
    stub systemctl <<'STUBEOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$TMP_DIR/systemctl.log"
exit 0
STUBEOF
}

_no_swap() {
    printf 'Filename Type Size Used Priority\n' > "$TMP_DIR/swaps"
    export KUBELET_SWAPS_FILE="$TMP_DIR/swaps"
}

@test "t_hardening_patches_manifest_policy_and_kubelet_idempotently" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    _stub_systemctl_ok
    _no_swap
    export K8S_ETC_DIR="$root" KUBELET_CONFIG="$root/kubelet.yaml"
    run_fn apply_k8s_hardening
    assert_eq 0 "$RC" "first hardening run rc"
    local m; m=$(cat "$root/manifests/kube-apiserver.yaml")
    assert_contains -- "- --audit-log-path=/var/log/kubernetes/audit.log" "$m" "audit log path"
    assert_contains -- "- --audit-log-maxage=30" "$m" "audit log maxage"
    assert_contains -- "- --audit-log-maxbackup=10" "$m" "audit log maxbackup"
    assert_contains -- "- --audit-log-maxsize=100" "$m" "audit log maxsize"
    assert_contains -- "- --audit-policy-file=/etc/kubernetes/audit/audit-policy.yaml" "$m" "audit policy file"
    assert_not_contains -- "--anonymous-auth" "$m" "anonymous-auth is none of our business (kubelet probes need it)"
    assert_contains "mountPath: /etc/kubernetes/audit" "$m" "audit policy volumeMount"
    assert_contains "name: audit-policy" "$m" "audit policy volume name"
    assert_contains "mountPath: /var/log/kubernetes" "$m" "audit log volumeMount"
    assert_contains "name: audit-logs" "$m" "audit log volume name"
    assert_contains "path: /var/log/kubernetes" "$m" "hostPath for audit log"
    assert_contains "kind: Policy" "$(cat "$root/audit/audit-policy.yaml")" "audit policy written"
    assert_contains "level: Metadata" "$(cat "$root/audit/audit-policy.yaml")" "policy level Metadata"
    assert_contains "readOnlyPort: 0" "$(cat "$root/kubelet.yaml")" "kubelet readOnlyPort=0"
    assert_contains "restart kubelet" "$(cat "$TMP_DIR/systemctl.log")" "kubelet restarted after config change"

    local before="$TMP_DIR/manifest.before"
    cp "$root/manifests/kube-apiserver.yaml" "$before"
    run_fn apply_k8s_hardening
    assert_eq 0 "$RC" "second hardening run rc"
    cmp -s "$before" "$root/manifests/kube-apiserver.yaml"
    assert_eq 0 "$?" "second run is idempotent (manifest unchanged)"
    assert_eq 0 "$(grep -c -- '--anonymous-auth=' "$root/manifests/kube-apiserver.yaml")" "anonymous-auth flag never added"
    assert_eq 1 "$(grep -c -- '--audit-log-path=' "$root/manifests/kube-apiserver.yaml")" "audit-log-path flag appears once"
    assert_eq 1 "$(grep -c 'systemctl restart kubelet' "$TMP_DIR/systemctl.log")" "no second kubelet restart when already set"
}

@test "t_hardening_skips_kubelet_restart_when_swap_is_on" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    export K8S_ETC_DIR="$root" KUBELET_CONFIG="$root/kubelet.yaml"
    printf 'Filename Type Size Used Priority\n/dev/sdc partition 2097152 0 -2\n' > "$TMP_DIR/swaps"
    export KUBELET_SWAPS_FILE="$TMP_DIR/swaps"
    _stub_systemctl_ok
    run_fn apply_k8s_hardening
    assert_eq 1 "$RC" "swap on -> incomplete hardening rc 1"
    assert_contains "NOT restarted: swap is on" "$ERR" "warns instead of killing kubelet"
    assert_contains "readOnlyPort: 0" "$(cat "$root/kubelet.yaml")" "config still written"
    if grep -q 'restart kubelet' "$TMP_DIR/systemctl.log" 2>/dev/null; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION}] must not restart kubelet while swap is on" >&2
        return 1
    fi
}

@test "t_hardening_leaves_anonymous_auth_alone" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    local m="$root/manifests/kube-apiserver.yaml"
    # 管理员显式写了 true（kubeadm 默认）：补丁只加审计参数，不改也不重复这个开关
    sed -i 's/^    - --secure-port=6443$/    - --secure-port=6443\n    - --anonymous-auth=true/' "$m"
    run_fn patch_kube_apiserver_manifest "$m"
    assert_eq 0 "$RC" "patch rc"
    assert_contains -- "- --anonymous-auth=true" "$(cat "$m")" "explicit true is left as is"
    assert_not_contains -- "--anonymous-auth=false" "$(cat "$m")" "never flipped to false"
    assert_eq 1 "$(grep -c -- '--anonymous-auth=' "$m")" "no duplicate flag"
    assert_contains -- "- --audit-log-path=" "$(cat "$m")" "audit flags still added"
}

@test "t_manifest_patch_backs_up_and_keeps_mode" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    local m="$root/manifests/kube-apiserver.yaml" orig="$TMP_DIR/manifest.orig"
    cp "$m" "$orig"
    chmod 600 "$m"
    export K8S_MANIFEST_BACKUP_DIR="$TMP_DIR/backups"
    run_fn patch_kube_apiserver_manifest "$m"
    assert_eq 0 "$RC" "patch rc"
    assert_contains "backup: $TMP_DIR/backups/" "$OUT" "backup path reported"
    assert_eq 1 "$(ls "$TMP_DIR/backups" | wc -l)" "exactly one backup written"
    cmp -s "$orig" "$TMP_DIR/backups/"*.yaml
    assert_eq 0 "$?" "backup holds the pre-patch manifest"
    assert_eq "600" "$(stat -c %a "$m")" "manifest keeps its mode (in-place write, no mv)"
    assert_contains -- "- --audit-log-path=" "$(cat "$m")" "manifest patched"
    local f leftover=0
    for f in "$root/manifests"/*; do
        case "${f##*/}" in *.tmp.*) leftover=1 ;; esac   # 只看文件名：用例目录本身就在 /tmp 下
    done
    assert_eq 0 "$leftover" "no temp file left in the manifests dir"
    assert_eq 1 "$(ls "$root/manifests" | wc -l)" "only kube-apiserver.yaml there: the backup lives outside the dir kubelet watches"
}

@test "t_manifest_patch_refuses_when_backup_is_impossible" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    local m="$root/manifests/kube-apiserver.yaml" orig="$TMP_DIR/manifest.orig"
    cp "$m" "$orig"
    # /proc 下建不出目录（root 也不行）：备不了份就一根手指都别动清单
    export K8S_MANIFEST_BACKUP_DIR="/proc/no-such-dir/backups"
    run_fn patch_kube_apiserver_manifest "$m"
    assert_eq 1 "$RC" "patch refused"
    assert_contains "cannot create backup dir" "$ERR" "explains why"
    cmp -s "$orig" "$m"
    assert_eq 0 "$?" "manifest untouched"
}

_stub_curl() { # $1=每次应答的 http 状态码 $2=退出码（缺省 0）
    stub curl <<STUBEOF
#!/usr/bin/env bash
echo "curl \$*" >> "\$TMP_DIR/curl.log"
printf '%s' "$1"
exit "${2:-0}"
STUBEOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="curl"
}

@test "t_harden_rolls_back_when_apiserver_never_answers" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    local m="$root/manifests/kube-apiserver.yaml" orig="$TMP_DIR/manifest.orig"
    cp "$m" "$orig"
    _stub_systemctl_ok
    _no_swap
    export K8S_ETC_DIR="$root" KUBELET_CONFIG="$root/kubelet.yaml"
    export K8S_MANIFEST_BACKUP_DIR="$TMP_DIR/backups"
    _stub_curl 000
    export K8S_HARDEN_WAIT=60 K8S_HARDEN_SETTLE=0
    run_fn apply_k8s_hardening
    assert_eq 1 "$RC" "apiserver never came back -> rc 1"
    assert_contains "kube-apiserver did not answer" "$ERR" "names the failed check"
    assert_contains "restored the previous kube-apiserver manifest" "$ERR" "says it rolled back"
    assert_contains "still waiting for kube-apiserver (30s/60s)" "$OUT" "long wait reports progress every 30s"
    assert_eq 1 "$(printf '%s\n' "$OUT$ERR" | grep -c '\[warn\].*failed')" "one verdict for the whole wait, not a warn per probe"
    cmp -s "$orig" "$m"
    assert_eq 0 "$?" "manifest restored to the pre-patch content"
    local calls; calls=$(wc -l < "$TMP_DIR/curl.log")
    if [ "$calls" -lt 2 ]; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION}] expected repeated probes, got $calls" >&2
        return 1
    fi
}

@test "t_harden_treats_curl_failure_as_apiserver_down" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    local m="$root/manifests/kube-apiserver.yaml" orig="$TMP_DIR/manifest.orig"
    cp "$m" "$orig"
    _stub_systemctl_ok
    _no_swap
    export K8S_ETC_DIR="$root" KUBELET_CONFIG="$root/kubelet.yaml"
    export K8S_MANIFEST_BACKUP_DIR="$TMP_DIR/backups" K8S_HARDEN_WAIT=6 K8S_HARDEN_SETTLE=0
    # 连不上（curl exit 7、没有输出）：空 code 不能被当成「非 000 = 活着」
    _stub_curl "" 7
    run_fn apply_k8s_hardening
    assert_eq 1 "$RC" "curl failing every probe -> rolled back, rc 1"
    cmp -s "$orig" "$m"
    assert_eq 0 "$?" "manifest restored"
    assert_contains "restored the previous kube-apiserver manifest" "$ERR" "says it rolled back"
}

@test "t_harden_keeps_patch_when_apiserver_answers_401" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    local m="$root/manifests/kube-apiserver.yaml"
    _stub_systemctl_ok
    _no_swap
    export K8S_ETC_DIR="$root" KUBELET_CONFIG="$root/kubelet.yaml"
    export K8S_MANIFEST_BACKUP_DIR="$TMP_DIR/backups"
    # 401/403 也是「活着」：探针不带凭据，不能把它们当成 apiserver 没起来
    _stub_curl 401
    export K8S_HARDEN_WAIT=30 K8S_HARDEN_SETTLE=0
    run_fn apply_k8s_hardening
    assert_eq 0 "$RC" "apiserver answers -> hardening stands"
    assert_contains "[ok] kube-apiserver is back on port 6443" "$OUT" "reports apiserver back"
    assert_contains -- "- --audit-log-path=" "$(cat "$m")" "patch kept"
    assert_not_contains "restored the previous" "$OUT$ERR" "no rollback"
    local log; log=$(sed -n '1p' "$TMP_DIR/curl.log")
    assert_contains -- "--noproxy *" "$log" "probe bypasses the proxy (session env may carry one)"
    assert_contains "https://127.0.0.1:6443/readyz" "$log" "probes the local readyz endpoint"
}

@test "t_harden_wait_disabled_skips_probe_entirely" {
    bats_load_script setup-deb.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    _stub_systemctl_ok
    _no_swap
    export K8S_ETC_DIR="$root" KUBELET_CONFIG="$root/kubelet.yaml"
    export K8S_MANIFEST_BACKUP_DIR="$TMP_DIR/backups" K8S_HARDEN_WAIT=0
    _stub_curl 000
    run_fn apply_k8s_hardening
    assert_eq 0 "$RC" "K8S_HARDEN_WAIT=0 means no readiness verdict"
    if [ -f "$TMP_DIR/curl.log" ]; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION}] curl must not be called when the wait is disabled" >&2
        return 1
    fi
}

@test "t_k8s_ops_harden_changed_then_skipped" {
    bats_load_script k8s-ops.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    : > "$root/admin.conf"
    : > "$root/manifests/etcd.yaml"
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo 0
STUBEOF
    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
exit 0
STUBEOF
    _stub_systemctl_ok
    _no_swap
    export K8S_ETC_DIR="$root" KUBELET_CONFIG="$root/kubelet.yaml"
    export K8S_ADMIN_CONF="$root/admin.conf" K8S_MANIFESTS_DIR="$root/manifests" KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    run_fn do_harden
    assert_eq 0 "$RC" "harden rc"
    assert_contains "[STATUS] changed" "$OUT" "first run reports changed"
    assert_contains -- "--audit-log-path=/var/log/kubernetes/audit.log" "$(cat "$root/manifests/kube-apiserver.yaml")" "manifest patched"
    assert_not_contains -- "--anonymous-auth" "$(cat "$root/manifests/kube-apiserver.yaml")" "anonymous-auth untouched"
    assert_contains "readOnlyPort: 0" "$(cat "$root/kubelet.yaml")" "kubelet hardened"
    run_fn do_harden
    assert_eq 0 "$RC" "second harden rc"
    assert_contains "[STATUS] skipped" "$OUT" "second run reports skipped"
}

@test "t_k8s_ops_harden_refuses_on_worker" {
    bats_load_script k8s-ops.sh
    local root="$TMP_DIR/k8s"
    mkdir -p "$root"
    stub id <<'STUBEOF'
#!/usr/bin/env bash
echo 0
STUBEOF
    export K8S_ETC_DIR="$root" KUBELET_CONFIG="$root/kubelet.yaml"
    export K8S_ADMIN_CONF="$root/admin.conf" K8S_MANIFESTS_DIR="$root/manifests" KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    run_fn do_harden
    if [ "$RC" -eq 0 ]; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION}] harden must refuse on a node without admin.conf" >&2
        return 1
    fi
    assert_contains "requires a control-plane node" "$OUT$ERR" "says why"
    if [ -e "$root/audit" ]; then
        echo "  FAIL [${BATS_TEST_DESCRIPTION}] refused run must not create the audit dir" >&2
        return 1
    fi
}

@test "t_k8s_ops_status_baseline_is_advisory" {
    bats_load_script k8s-ops.sh
    local root="$TMP_DIR/k8s"
    _make_k8s_fixture "$root"
    printf 'readOnlyPort: 0\n' >> "$root/kubelet.yaml"
    : > "$root/admin.conf"
    : > "$root/manifests/etcd.yaml"
    export K8S_ETC_DIR="$root" K8S_ADMIN_CONF="$root/admin.conf" K8S_MANIFESTS_DIR="$root/manifests" \
        KUBELET_CONFIG="$root/kubelet.yaml" KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    _no_swap
    run_fn apply_k8s_hardening
    assert_eq 0 "$RC" "hardening fixture rc"

    stub kubectl <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in
    *"version --client"*) echo "Client Version: v1.37.4" ;;
    *"get nodes -o wide"*) printf 'NAME STATUS ROLES AGE VERSION\nn1 Ready control-plane 1d v1.37.4\n' ;;
    *"get nodes --no-headers"*) printf 'n1 Ready control-plane 1d v1.37.4\n' ;;
    *"get pods -A --no-headers"*) printf 'kube-system coredns 1/1 Running 0 1d\n' ;;
    *"get pods -l component=etcd"*)
        case "$*" in
            *jsonpath*) echo "registry.k8s.io/etcd:3.7.0-0" ;;
            *) echo "etcd-n1    n1" ;;
        esac ;;
    *"exec"*) echo "ok" ;;
    *) exit 0 ;;
esac
exit 0
STUBEOF
    stub kubeadm <<'STUBEOF'
#!/usr/bin/env bash
exit 0
STUBEOF
    stub systemctl <<'STUBEOF'
#!/usr/bin/env bash
exit 0
STUBEOF
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt-get.log"
printf 'Inst foo [1.0] (1.1 Debian-Security:13/stable-security [amd64])\n'
printf 'Inst bar [1.0] (1.0 Debian:13/stable [amd64])\n'
printf 'Inst baz [1.0] (1.1 Ubuntu:24.04/security [amd64])\n'
exit 0
STUBEOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get kubectl kubeadm systemctl"
    run_fn do_status
    assert_eq 0 "$RC" "hardened cluster status ok"
    assert_contains "[ok] apiserver audit log configured" "$OUT" "audit log check"
    assert_contains "[ok] kubelet readOnlyPort=0" "$OUT" "kubelet readOnlyPort check"
    assert_not_contains "anonymous-auth" "$OUT" "status does not judge anonymous-auth"
    assert_contains "[warn] security updates: 2 pending" "$OUT" "counts security updates only"
    assert_contains "[ok] k8s v1.37.4" "$OUT" "k8s version in window"
    assert_contains "[ok] etcd 3.7.0-0" "$OUT" "etcd version marked ok"
    assert_contains "[STATUS] ok" "$OUT" "status ok"
    assert_contains "DPkg::Lock::Timeout=600" "$(cat "$TMP_DIR/apt-get.log")" "apt query still waits for the lock"
    assert_contains "Debug::NoLocking=1" "$(cat "$TMP_DIR/apt-get.log")" "apt query takes no lock itself"

    # 去掉审计参数：没做加固是「建议」，status 照样 ok、只打 [tip]
    grep -v -- '--audit-log-path=' "$root/manifests/kube-apiserver.yaml" > "$root/manifests/ap.tmp"
    mv "$root/manifests/ap.tmp" "$root/manifests/kube-apiserver.yaml"
    run_fn do_status
    assert_eq 0 "$RC" "missing audit log is advisory, not a failure"
    assert_contains "[tip] apiserver audit log not configured" "$OUT" "tips about the audit log"
    assert_contains "run: k8s-ops.sh harden" "$OUT" "tip names the fix"
    assert_not_contains "[STATUS] failed" "$OUT" "status not failed"
    assert_contains "[STATUS] ok" "$OUT" "status still ok"
}

@test "t_security_updates_count_dnf4_dnf5" {
    bats_load_script k8s-ops.sh
    stub dnf <<'STUBEOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$TMP_DIR/dnf.log"
case "$*" in
    *"check-upgrade --security"*)
        printf 'Upgrades\ncurl.x86_64 8.12.1-9.el10 baseos\nbash.x86_64 5.2-1.el10 baseos\n'
        exit 100 ;;
esac
exit 0
STUBEOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="dnf"
    run_fn security_updates_count
    assert_eq 0 "$RC" "dnf4/dnf5 query rc"
    assert_eq 2 "$OUT" "header line Upgrades is not a package row"
    assert_contains "--cacheonly check-upgrade --security" "$(cat "$TMP_DIR/dnf.log")" "cached metadata only (status must not hit the network)"
    stub dnf <<'STUBEOF'
#!/usr/bin/env bash
exit 1
STUBEOF
    run_fn security_updates_count
    assert_eq 1 "$RC" "query failure returns non-zero"
}

@test "t_security_updates_count_apt_stdout_is_only_the_number" {
    bats_load_script k8s-ops.sh
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt-get.log"
printf 'Inst foo [1.0] (1.1 Debian-Security:13/stable-security [amd64])\n'
printf 'Inst bar [1.0] (1.0 Debian:13/stable [amd64])\n'
exit 0
STUBEOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get"
    run_fn security_updates_count
    assert_eq 0 "$RC" "apt query rc"
    assert_eq 1 "$OUT" "stdout is exactly the count (no waiting/progress lines)"
    assert_contains "Debug::NoLocking=1" "$(cat "$TMP_DIR/apt-get.log")" "apt query takes no lock itself"
}

@test "t_security_updates_count_same_in_k8s_ops_and_setup_security" {
    local a b
    a=$(awk '/^security_updates_count\(\)/,/^}/' "$SCRIPTS_DIR/k8s-ops.sh")
    b=$(awk '/^security_updates_count\(\)/,/^}/' "$SCRIPTS_DIR/setup-security.sh")
    [ -n "$a" ] || { echo "  FAIL [${BATS_TEST_DESCRIPTION}] security_updates_count missing in k8s-ops.sh" >&2; return 1; }
    assert_eq "$a" "$b" "security_updates_count identical in k8s-ops.sh and setup-security.sh"
}

@test "t_hardening_block_same_in_wizard_and_k8s_ops" {
    # 向导（deb/rhel 的 do_init 收尾）和 k8s-ops harden 共用同一套清单补丁：两份拷贝逐字一致
    local ref f fn
    for fn in ensure_k8s_audit_policy patch_kube_apiserver_manifest \
              wait_k8s_apiserver_back ensure_kubelet_readonly_port apply_k8s_hardening; do
        ref=$(awk "/^${fn}\\(\\)/,/^}/" "$SCRIPTS_DIR/k8s-ops.sh")
        [ -n "$ref" ] || { echo "  FAIL [${BATS_TEST_DESCRIPTION}] $fn missing in k8s-ops.sh" >&2; return 1; }
        for f in setup-deb.sh setup-rhel.sh; do
            assert_eq "$ref" "$(awk "/^${fn}\\(\\)/,/^}/" "$SCRIPTS_DIR/$f")" "$fn identical in k8s-ops.sh and $f"
        done
    done
}

@test "t_setup_security_status_reports_pending_security_updates" {
    bats_load_script setup-security.sh
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
printf 'Inst foo [1.0] (1.1 Debian-Security:13/stable-security [amd64])\n'
printf 'Inst bar [1.0] (1.0 Debian:13/stable [amd64])\n'
exit 0
STUBEOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get"
    run_fn do_status
    assert_eq 0 "$RC" "status rc"
    assert_contains "security updates : 1 pending" "$OUT" "setup-security status shows pending security updates"
}
