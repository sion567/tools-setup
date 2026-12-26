#!/usr/bin/env bats
# Fedora 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7）：RHEL 系的前沿版本，重点是 dnf5 代际。
# 夹具 = Fedora Workstation 官方镜像的 /etc/os-release（没有 ID_LIKE，VERSION_ID 是整数）。
# kvm 的 Fedora 云镜像解析已有用例（kvm-setup.bats 的 t_fedora_cloud_image_follows_arch），这里不重复。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh fedora

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-rhel.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

need_root() { :; }

_stub_dnf() {
    stub dnf <<'EOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$TMP_DIR/dnf.log"
case "$1" in
    --version) echo "${DNF_VERSION_OUT-dnf5 version 5.2.5.0}" ;;
esac
exit 0
EOF
}

_fedora() { # Fedora Linux 41 (Workstation Edition)
    mk_os_release name="Fedora Linux" version_id=41 id=fedora \
        pretty="Fedora Linux 41 (Workstation Edition)"
}

# ---------- 识别 ----------

@test "t_fedora41_detect_distro" {
    _fedora
    run_fn peek_distro
    assert_eq 0 "$RC" "detect rc"
    assert_eq "fedora|41|" "$OUT" "DIST|MAJOR|CODENAME"
}

@test "t_fedora39_is_the_floor" {
    mk_os_release version_id=39 id=fedora
    run_fn peek_distro
    assert_eq 0 "$RC" "39 rc"
    mk_os_release version_id=38 id=fedora
    run_fn peek_distro
    assert_fails "38 is refused" test "$RC" -eq 0
    assert_contains "Only Fedora 39+ supported (metalink layout)" "$ERR" "names the floor and why"
}

# ---------- dnf5 代际：旗标换了、升级子命令也换了 ----------

@test "t_fedora_dnf5_excl_flags_and_upgrade" {
    _stub_dnf
    run_fn dnf_major
    assert_eq 5 "$OUT" "dnf5 first line starts with the tool name"
    run_fn excl_flags
    assert_eq "--setopt=disable_excludes=kubernetes" "$OUT" "dnf5 flag"
    run_fn pkg_upgrade -y
    assert_contains "dnf upgrade -y" "$(cat "$TMP_DIR/dnf.log")" "dnf5 uses upgrade"
}

@test "t_fedora_dnf_version_unparseable_falls_back_to_dnf4" {
    _stub_dnf
    DNF_VERSION_OUT="something went wrong" run_fn dnf_major
    assert_eq 4 "$OUT" "unknown output means dnf4 behaviour"
    DNF_VERSION_OUT="" run_fn dnf_major
    assert_eq 4 "$OUT" "empty output means dnf4 behaviour"
}

# ---------- docker-ce 仓库地址：Fedora 有自己的目录 ----------

@test "t_fedora_docker_repo_uses_fedora_dir" {
    _fedora
    DIST=fedora MIRROR="" run_fn docker_ce_repo_url
    assert_eq "https://download.docker.com/linux/fedora/docker-ce.repo" "$OUT" "official"
    DIST=fedora MIRROR=mirrors.aliyun.com run_fn docker_ce_repo_url
    assert_eq "https://mirrors.aliyun.com/docker-ce/linux/fedora/docker-ce.repo" "$OUT" "mirror"
}

# ---------- 规格（待前置改造后打开） ----------

@test "t_fedora_cisco_openh264_disabled" {
    skip "待 do_mirror 的 repo 落点支持路径覆盖：Fedora 要禁用 cisco-openh264（rhel.sh do_mirror）"
}

@test "t_fedora_kvm_modular_libvirt_daemons" {
    skip "t_enable_libvirt_follows_distro_default 已覆盖判定；virtqemud 起停的命令拼装待补"
}
