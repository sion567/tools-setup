#!/usr/bin/env bats
# Rocky Linux 9 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7）：RHEL 系 + SELinux / firewalld 提示。
# 夹具 = Rocky Linux 9.5 官方镜像的 /etc/os-release，通过 OS_RELEASE_FILE 喂给 setup-rhel.sh
# （T2 改造后 rhel 的 detect_distro 才读这个变量）。全部走桩，不碰系统、不联网。
# 运行: bash scripts/__tests__/run.sh rocky

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-rhel.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

need_root() { :; }
CNI_BIN_DIR="$TMP_DIR/cni-bin"
export CNI_SRC_DIR="$TMP_DIR/cni-src"

# dnf 桩：记日志；--version 由 DNF_VERSION_OUT 决定（dnf4 裸版本号 / dnf5 "dnf5 version x.y.z"）；
# install containernetworking-plugins 时把插件放进 CNI_SRC_DIR，模拟 Fedora 包落在 /usr/libexec/cni
_stub_dnf() {
    stub dnf <<'EOF'
#!/usr/bin/env bash
echo "dnf $*" >> "$TMP_DIR/dnf.log"
case "$1" in
    --version) echo "${DNF_VERSION_OUT:-4.20.0}" ;;
    install)
        mkdir -p "$CNI_SRC_DIR"
        for p in loopback bridge portmap host-local; do : > "$CNI_SRC_DIR/$p"; done ;;
esac
exit 0
EOF
}

_rocky() { # Rocky Linux 9.5 (Blue Onyx)
    mk_os_release name="Rocky Linux" version_id=9.5 id=rocky like="rhel centos fedora" \
        pretty="Rocky Linux 9.5 (Blue Onyx)"
}

# ---------- 识别 ----------

@test "t_rocky9_detect_distro" {
    _rocky
    run_fn peek_distro
    assert_eq 0 "$RC" "detect rc"
    assert_eq "rocky|9|" "$OUT" "DIST|MAJOR|CODENAME"
}

@test "t_rhel_family_ids_accepted" {
    local v
    for v in "almalinux 9.6" "rhel 8.10" "centos 9"; do
        set -- $v
        mk_os_release version_id="$2" id="$1" like="rhel centos fedora"
        run_fn peek_distro
        assert_eq 0 "$RC" "$1 $2 rc"
        assert_eq "$1|${2%%.*}|" "$OUT" "$1 $2"
    done
}

@test "t_rhel7_rejected" {
    mk_os_release version_id=7.9 id=centos like="rhel fedora"
    run_fn peek_distro
    assert_fails "EL7 is refused" test "$RC" -eq 0
    assert_contains "Only RHEL-family 8+ supported" "$ERR" "names the floor"
}

@test "t_rhel_unknown_id_rejected" {
    mk_os_release version_id=2023 id=amzn
    run_fn peek_distro
    assert_fails "Amazon Linux is refused today" test "$RC" -eq 0
    assert_contains "Rocky/AlmaLinux/RHEL/CentOS/Fedora/openEuler only, detected: amzn 2023" "$ERR" "reports the detected id"
}

# ---------- dnf4 代际：排 Exclude 的旗标、升级子命令 ----------

@test "t_rocky_dnf4_excl_flags_and_update" {
    _stub_dnf
    run_fn dnf_major
    assert_eq 4 "$OUT" "dnf4 prints a bare version number"
    run_fn excl_flags
    assert_eq "--disableexcludes=kubernetes" "$OUT" "dnf4 flag"
    run_fn pkg_upgrade check-update
    assert_contains "dnf update check-update" "$(cat "$TMP_DIR/dnf.log")" "dnf4 keeps update"
}

# ---------- CNI 二进制：包落在 /usr/libexec/cni，要复制到 /opt/cni/bin ----------

@test "t_rocky_cni_binaries_copied_from_libexec" {
    _stub_dnf
    # 钉住 CONTAINERD_CONFIG 到不存在的临时路径：镜像逻辑只认显式配置，不读宿主机
    export CONTAINERD_CONFIG="$TMP_DIR/containerd-config.toml"
    run_fn cni_binaries
    assert_eq 0 "$RC" "cni_binaries rc"
    assert_contains "cni binaries installed -> $CNI_BIN_DIR" "$OUT" "reports the target"
    assert_eq "bridge host-local loopback portmap" "$(ls "$CNI_BIN_DIR" | sort | paste -sd' ' -)" "plugins copied"
    assert_contains "install -y containernetworking-plugins" "$(cat "$TMP_DIR/dnf.log")" "package installed"
    assert_contains "dnf makecache" "$(cat "$TMP_DIR/dnf.log")" "pkg_install refreshes metadata first"
    run_fn cni_binaries
    assert_contains "cni binaries already in $CNI_BIN_DIR" "$OUT" "second run has nothing to do"
}

# ---------- CNI bin_dir 镜像：CRI 读 config.toml 的 bin_dir，与 /opt/cni/bin 不是一回事 ----------

# 发行版 config.toml 把 bin_dir 指向别处（Fedora 包默认 /usr/libexec/cni）时，装完必须
# 镜像过去，否则 containerd 侧找不到 flannel，所有非 hostNetwork Pod 卡 ContainerCreating
# （f2/f3 实测：failed to find plugin "flannel" in path [/usr/libexec/cni/]）
@test "t_rocky_cni_binaries_mirror_to_cri_bin_dir" {
    _stub_dnf
    export CONTAINERD_CONFIG="$TMP_DIR/containerd-config.toml"
    local cri_bin="$TMP_DIR/cri-cni"
    printf 'bin_dir = "%s"\n' "$cri_bin" > "$CONTAINERD_CONFIG"
    run_fn cni_binaries
    assert_eq 0 "$RC" "cni_binaries rc"
    assert_contains "cni binaries installed -> $CNI_BIN_DIR" "$OUT" "target populated"
    assert_contains "cni binaries mirrored -> $cri_bin" "$OUT" "mirrored into CRI bin_dir"
    assert_eq "bridge host-local loopback portmap" "$(ls "$cri_bin" | sort | paste -sd' ' -)" "plugins mirrored"

    # 目标已镜像过 → 静默跳过
    run_fn cni_binaries
    assert_eq 0 "$RC" "second run rc"
    assert_not_contains "mirrored" "$OUT" "second run skips mirror"
}

@test "t_rocky_cni_mirror_noop_without_bin_dir_or_config" {
    # 无 config.toml / 配置里没有 bin_dir：CRI 用上游默认（=/opt/cni/bin），无需镜像；
    # bin_dir 与目标目录一致时同样 no-op
    _stub_dnf
    export CONTAINERD_CONFIG="$TMP_DIR/containerd-config.toml"
    rm -f "$CONTAINERD_CONFIG"
    run_fn cni_binaries
    assert_eq 0 "$RC" "rc without config"
    assert_not_contains "mirrored" "$OUT" "missing config is a no-op"
    printf 'config_path = "/etc/containerd/certs.d"\n' > "$CONTAINERD_CONFIG"
    run_fn cni_binaries
    assert_eq 0 "$RC" "rc without bin_dir"
    assert_not_contains "mirrored" "$OUT" "no bin_dir is a no-op"
    printf 'bin_dir = "%s"\n' "$CNI_BIN_DIR" > "$CONTAINERD_CONFIG"
    run_fn cni_binaries
    assert_eq 0 "$RC" "rc with bin_dir == target"
    assert_not_contains "mirrored" "$OUT" "same dir is a no-op"
}

# ---------- 预检：firewalld 在跑、SELinux Enforcing 都要提示 ----------

@test "t_rocky_precheck_warns_firewalld_and_selinux" {
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"     # 本地已有 pause：让别的检查项闭嘴
    stub systemctl <<'EOF'
#!/usr/bin/env bash
case "$*" in *"firewalld"*) exit 0 ;; esac
exit 1
EOF
    stub getenforce <<'EOF'
#!/usr/bin/env bash
echo "Enforcing"
EOF
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 0 "$RC" "warnings do not fail the precheck"
    assert_contains "[warn] firewalld is active - RHEL family needs --disable-firewall" "$OUT" "firewalld hint"
    assert_contains "[warn] SELinux is Enforcing - RHEL family needs --selinux-permissive" "$OUT" "selinux hint"
    assert_contains "PASSED WITH WARNINGS" "$OUT" "summary line names the outcome"
}

# ---------- docker-ce 仓库地址：RHEL 系走 centos 目录 ----------

@test "t_rocky_docker_repo_uses_centos_dir" {
    _rocky
    DIST=rocky MIRROR="" run_fn docker_ce_repo_url
    assert_eq "https://download.docker.com/linux/centos/docker-ce.repo" "$OUT" "official"
    DIST=rocky MIRROR=mirrors.aliyun.com run_fn docker_ce_repo_url
    assert_eq "https://mirrors.aliyun.com/docker-ce/linux/centos/docker-ce.repo" "$OUT" "mirror"
}

# ---------- 规格（待前置改造后打开） ----------

@test "t_rocky_repo_rewrite_keeps_local_overrides" {
    skip "待 do_mirror 的 repo 落点支持路径覆盖：rocky.repo / rocky-addons 改写，baseurl 之外的本地设置保留"
}

@test "t_rocky_selinux_permissive_flag_sets_config" {
    skip "待 --selinux-permissive 的落点支持路径覆盖：setenforce 0 + config 文件，重启后仍是 Permissive"
}

# ---------- repo-switch / k8s-update 跨 minor 闸（手册 5.0.1、9.3 禁区；改进文档 §7.3-3） ----------
@test "t_repo_switch_dnf_baseurl_and_gpgkey" {
    _stub_dnf
    _rocky
    K8S_YUM_REPO="$TMP_DIR/kubernetes.repo"
    run_fn do_repo_switch -k 1.38
    assert_eq 0 "$RC" "repo-switch rc 0"
    assert_contains "baseurl=https://pkgs.k8s.io/core:/stable:/v1.38/rpm/" "$(cat "$K8S_YUM_REPO")" \
        "baseurl 指向目标系列"
    assert_contains "gpgkey=https://pkgs.k8s.io/core:/stable:/v1.38/rpm/repodata/repomd.xml.key" \
        "$(cat "$K8S_YUM_REPO")" "gpgkey 随系列一起切"
    assert_contains "exclude=kubelet kubeadm kubectl cri-tools" "$(cat "$K8S_YUM_REPO")" "exclude 版本锁保留"
    assert_contains "[ok] kubernetes repo switched to v1.38" "$OUT" "只切源，不装包"
    assert_contains "dnf makecache" "$(cat "$TMP_DIR/dnf.log")" "刷新了包索引"
    assert_not_contains "upgrade" "$(cat "$TMP_DIR/dnf.log")" "全程没有升级任何包"
}

@test "t_k8s_update_refuses_minor_bump" {
    # §7.3-3：与 deb 家族对称——已装 kubeadm 1.36 时，-k 1.37 / -k 1.35 拒绝；同系列放行
    _stub_dnf
    _rocky
    stub kubeadm <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"version -o short"*) printf 'v1.36.1\n' ;;
esac
exit 0
EOF
    run_fn do_k8s_update -k 1.37
    assert_eq 1 "$RC" "向上跨 minor 拒绝"
    assert_contains "k8s-update refuses to cross minors: installed kubeadm is v1.36, -k targets v1.37" "$ERR"
    assert_not_contains "upgrade" "$(cat "$TMP_DIR/dnf.log")" "拒绝路径不升级任何包"
    run_fn do_k8s_update -k 1.35
    assert_eq 1 "$RC" "向下跨 minor 同样拒绝"
    # 同系列补丁：闸放行
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub kubelet <<'EOF'
#!/usr/bin/env bash
printf 'Kubelet Version: v1.36.1\n'
EOF
    : > "$TMP_DIR/dnf.log"
    K8S_YUM_REPO="$TMP_DIR/kubernetes.repo" run_fn do_k8s_update -k 1.36
    assert_eq 0 "$RC" "同系列补丁放行"
    assert_contains "dnf update -y kubelet kubeadm kubectl --disableexcludes=kubernetes" \
        "$(cat "$TMP_DIR/dnf.log")" "放行后正常升包（pkg_upgrade：dnf4 走 update，exclude 显式绕过）"
}
