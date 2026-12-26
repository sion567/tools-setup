#!/usr/bin/env bats
# openEuler 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7 / §2.4）：国产系统的代表。
# 夹具 = openEuler 24.03 LTS 的 /etc/os-release：ID 带大写（openEuler）、ID_LIKE 是空格分隔的三个值。
# 三条线：kvm-setup.sh 靠「机器上有什么命令」判家族，今天就能用；setup-deb.sh / setup-rhel.sh 靠 ID 白名单，
# 今天都会 die——这是 docs/云主机接入说明.md P0-1 的红测。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh openeuler

source "$BATS_TEST_DIRNAME/bats-helper.sh"

_openeuler() { # openEuler 24.03 LTS
    mk_os_release name=openEuler version_id=24.03 id=openEuler like="rhel fedora centos" \
        pretty="openEuler 24.03 LTS"
}

# ---------- kvm-setup.sh：能力探测，不查 ID ----------

@test "t_openeuler_kvm_family_and_label" {
    bats_load_script kvm-setup.sh
    _openeuler
    run_fn distro_label
    assert_eq "openEuler 24.03 LTS (openEuler)" "$OUT" "mixed-case ID kept as is"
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

# ---------- setup-rhel.sh：今天会 die ----------

@test "t_openeuler_setup_rhel_accepted" {
    bats_load_script setup-rhel.sh
    _openeuler
    run_fn peek_distro
    assert_eq 0 "$RC" "openEuler 24.03 is accepted via ID_LIKE"
    assert_eq "openEuler|24|" "$OUT" "keeps its own ID and major"
}

# ---------- setup-deb.sh：ID_LIKE 不含 debian / ubuntu，拒绝是对的 ----------

@test "t_openeuler_setup_deb_rejected" {
    bats_load_script setup-deb.sh
    _openeuler
    run_fn peek_distro
    assert_fails "openEuler is refused by setup-deb.sh" test "$RC" -eq 0
    assert_contains "Ubuntu/Debian only, detected: openEuler 24.03" "$ERR" "names the distro it saw"
}

# ---------- 规格：§2.4 标准步骤剩下的几条 ----------

@test "t_openeuler_mirror_source_skipped_with_reason" {
    skip "§2.4 第 3 步：镜像站没有 openEuler 仓库时明确跳过换源并说明"
}

@test "t_openeuler_external_repo_mapping" {
    skip "§2.4 第 4 步：docker-ce / kubernetes 仓库按发行版给映射表，没有官方路径时指向离线方案"
}
