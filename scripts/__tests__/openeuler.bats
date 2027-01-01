#!/usr/bin/env bats
# openEuler 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7 / §2.4）：国产系统的代表。
# 夹具 25.09 = 真机 /etc/os-release（ID 带大写 openEuler、没有 ID_LIKE）；24.03 的夹具保留
# （旧版带 ID_LIKE="rhel fedora centos"）。kvm-setup.sh 靠「机器上有什么命令」判家族；
# setup-rhel.sh 显式认 ID=openEuler，换源映射到 <mirror>/openeuler/，装运行时的动作提前拒绝。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh openeuler

source "$BATS_TEST_DIRNAME/bats-helper.sh"

_openeuler() { # openEuler 25.09：os-release 没有 ID_LIKE
    mk_os_release name=openEuler version_id=25.09 id=openEuler \
        pretty="openEuler 25.09"
}

_openeuler_2403() { # openEuler 24.03 LTS：带 ID_LIKE
    mk_os_release name=openEuler version_id=24.03 id=openEuler like="rhel fedora centos" \
        pretty="openEuler 24.03 LTS"
}

# ---------- kvm-setup.sh：能力探测，不查 ID ----------

@test "t_openeuler_kvm_family_and_label" {
    bats_load_script kvm-setup.sh
    _openeuler
    run_fn distro_label
    assert_eq "openEuler 25.09 (openEuler)" "$OUT" "mixed-case ID kept as is"
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS=dnf
    run_fn detect_family
    assert_eq 0 "$RC" "family rc"
    assert_eq "rhel" "$OUT" "dnf on the box -> rhel family, whatever the ID says"
    run_fn require_family install
    assert_eq 0 "$RC" "install guidance rc"
    assert_eq "rhel" "$OUT" "install passes through"
    # shellcheck disable=SC2034
    FAKE_ONLY=""
}

# ---------- setup-rhel.sh：显式认 ID=openEuler（25.09 没有 ID_LIKE，24.03 走老路也放行） ----------

@test "t_openeuler_setup_rhel_accepted" {
    bats_load_script setup-rhel.sh
    _openeuler
    run_fn peek_distro
    assert_eq 0 "$RC" "openEuler 25.09 is accepted even without ID_LIKE"
    assert_eq "openEuler|25|" "$OUT" "keeps its own ID and major"
    _openeuler_2403
    run_fn peek_distro
    assert_eq 0 "$RC" "openEuler 24.03 is still accepted"
    assert_eq "openEuler|24|" "$OUT" "keeps its own ID and major"
}

# ---------- setup-deb.sh：ID_LIKE 不含 debian / ubuntu，拒绝是对的 ----------

@test "t_openeuler_setup_deb_rejected" {
    bats_load_script setup-deb.sh
    _openeuler_2403
    run_fn peek_distro
    assert_fails "openEuler is refused by setup-deb.sh" test "$RC" -eq 0
    assert_contains "Ubuntu/Debian only, detected: openEuler 24.03" "$ERR" "names the distro it saw"
}

# ---------- 换源：repo.openeuler.org -> <mirror>/openeuler/ ----------

@test "t_openeuler_mirror_rewrite_maps_repo_prefix" {
    bats_load_script setup-rhel.sh
    mkdir -p "$TMP_DIR/repo"
    cat > "$TMP_DIR/repo/openEuler.repo" <<'EOF'
[OS]
name=OS
baseurl=https://repo.openeuler.org/openEuler-25.09/OS/$basearch/
enabled=1

[update]
name=update
baseurl=http://repo.openeuler.org/openEuler-25.09/update/$basearch/
gpgcheck=1
EOF
    run_fn openeuler_repo_rewrite "$TMP_DIR/repo/openEuler.repo" mirrors.aliyun.com
    assert_eq 0 "$RC" "rewrite rc"
    local body
    body=$(cat "$TMP_DIR/repo/openEuler.repo")
    assert_contains 'baseurl=https://mirrors.aliyun.com/openeuler/openEuler-25.09/OS/$basearch/' "$body" "https baseurl mapped"
    assert_contains 'baseurl=https://mirrors.aliyun.com/openeuler/openEuler-25.09/update/$basearch/' "$body" "http baseurl mapped"
    assert_contains "gpgcheck=1" "$body" "unrelated settings preserved"

    printf '[OS]\nbaseurl=https://example.com/other\n' > "$TMP_DIR/repo/broken.repo"
    run_fn openeuler_repo_rewrite "$TMP_DIR/repo/broken.repo" mirrors.aliyun.com
    assert_eq 1 "$RC" "fails loudly when layout changed (no repo.openeuler.org baseurl)"
    run_fn openeuler_repo_rewrite "$TMP_DIR/repo/missing.repo" mirrors.aliyun.com
    assert_eq 1 "$RC" "fails when the repo file is missing"
}

@test "t_openeuler_do_mirror_switches_repo_and_refreshes" {
    bats_load_script setup-rhel.sh
    _openeuler
    need_root() { :; }
    mkdir -p "$TMP_DIR/repo"
    cat > "$TMP_DIR/repo/openEuler.repo" <<'EOF'
[OS]
name=OS
baseurl=https://repo.openeuler.org/openEuler-25.09/OS/$basearch/
enabled=1
EOF
    stub dnf <<'STUBEOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$TMP_DIR/dnf.log"
exit 0
STUBEOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="dnf"
    export RHEL_REPO_DIR="$TMP_DIR/repo" RHEL_BACKUP_ROOT="$TMP_DIR/backups"
    run_fn do_mirror 1
    assert_eq 0 "$RC" "do_mirror rc"
    assert_contains "Switched base repos to https://mirrors.aliyun.com/openeuler" "$OUT" "reports the openEuler mirror"
    assert_contains 'baseurl=https://mirrors.aliyun.com/openeuler/openEuler-25.09/OS/$basearch/' \
        "$(cat "$TMP_DIR/repo/openEuler.repo")" "repo rewritten to the domestic mirror"
    assert_contains "makecache" "$(cat "$TMP_DIR/dnf.log")" "refreshes the package cache"
    compgen -G "$TMP_DIR/backups/*/repo" >/dev/null || {
        echo "  FAIL [$BATS_TEST_DESCRIPTION] repo config backed up before rewrite" >&2
        return 1
    }
}

# ---------- 运行时相关动作在 openEuler 上提前拒绝（选型未拍板） ----------

@test "t_openeuler_runtime_actions_die_not_supported_yet" {
    bats_load_script setup-rhel.sh
    _openeuler
    need_root() { :; }
    run_fn do_docker
    assert_eq 1 "$RC" "docker refuses on openEuler"
    assert_contains "not supported yet" "$ERR" "says it is not supported yet"
    run_fn do_docker_update
    assert_eq 1 "$RC" "docker-update refuses on openEuler"
    assert_contains "not supported yet" "$ERR" "says it is not supported yet"
    run_fn do_containerd_install
    assert_eq 1 "$RC" "containerd-install refuses on openEuler"
    assert_contains "not supported yet" "$ERR" "says it is not supported yet"
    run_fn do_containerd_config
    assert_eq 1 "$RC" "containerd-config refuses on openEuler"
    assert_contains "not supported yet" "$ERR" "says it is not supported yet"
    # 这台「机器」上没有 containerd（FAKE_ONLY 且名单为空）：走「没装、要装」的分支才会被拦；
    # 已装达标 containerd 的放行见 t_openeuler_ensure_containerd_accepts_supported_containerd
    FAKE_ONLY=1
    FAKE_CMDS=""
    DIST=openEuler run_fn ensure_containerd
    assert_eq 1 "$RC" "ensure_containerd refuses on openEuler"
    assert_contains "not supported yet" "$ERR" "says it is not supported yet"
}

@test "t_openeuler_k8s_actions_refuse_before_any_package_operation" {
    # 2027-01-01 复查 P2：do_k8s / do_init / do_k8s_update 原先没有闸——在 openEuler 上会一路装包到
    # containerd 那一步才被拒，留下半装状态。闸要放在 detect_distro 之后、动包之前
    bats_load_script setup-rhel.sh
    _openeuler
    need_root() { :; }
    : > "$TMP_DIR/calls"
    stub dnf <<'EOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$TMP_DIR/calls"
exit 0
EOF
    stub kubeadm <<'EOF'
#!/usr/bin/env bash
echo "kubeadm $*" >> "$TMP_DIR/calls"
exit 0
EOF
    local a
    for a in do_k8s do_init do_k8s_update; do
        run_fn "$a"
        assert_eq 1 "$RC" "$a refuses on openEuler"
        assert_contains "is not supported yet on openEuler" "$ERR" "$a says why"
    done
    assert_eq "" "$(cat "$TMP_DIR/calls")" "refusal comes before any dnf/kubeadm call"
}

@test "t_openeuler_ensure_containerd_accepts_supported_containerd" {
    # 闸只拦「我们要动手装/换运行时」的分支：机器上已经有达标的 containerd（手工装的也算）就放行，
    # 提示语「install the runtime manually」才是真的能走通
    bats_load_script setup-rhel.sh
    _openeuler
    need_root() { :; }
    stub containerd <<'EOF'
#!/usr/bin/env bash
case "$*" in *--version*) echo "containerd containerd.io 2.2.2 abc123" ;; esac
exit 0
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="containerd"
    DIST=openEuler run_fn ensure_containerd
    assert_eq 0 "$RC" "supported containerd passes the gate"
    assert_eq "" "$OUT$ERR" "nothing to say: no install, no refusal, no EOL warning for 2.x"
}

# ---------- 规格：§2.4 标准步骤剩下的几条 ----------

@test "t_openeuler_external_repo_mapping" {
    skip "§2.4 第 4 步 / ROADMAP 第 7 项 ③：docker-ce / kubernetes 仓库映射表与容器运行时路线后置"
}
