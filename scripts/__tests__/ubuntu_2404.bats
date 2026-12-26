#!/usr/bin/env bats
# Ubuntu 24.04 套件（docs/脚本改进计划-POSIX日志与测试.md §4.7）。
# 夹具 = Ubuntu 24.04 官方镜像的 /etc/os-release（VERSION_CODENAME 不带引号、ID_LIKE=debian）。
# 换源的通用路径已有用例（setup-deb.bats 的 t_mirror_*、setup-deb.bats:817 用的就是 24.04 夹具），
# 这里只放 Ubuntu 特有的分支：ID_LIKE 归入 ubuntu、security 与主仓库同路径、docker 源代号 noble。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh ubuntu

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-deb.sh
# command -v 只看桩目录
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

need_root() { :; }
APT_DIR="$TMP_DIR/apt"
# shellcheck disable=SC2034
DOCKER_APT_KEYRING="$TMP_DIR/apt/keyrings/docker.asc"
DOCKER_APT_SOURCES="$TMP_DIR/apt/sources.list.d/docker.sources"

# Ubuntu 24.04.1 LTS 的 os-release（字段顺序照原文件）
_ubuntu_noble() {
    mk_os_release pretty="Ubuntu 24.04.1 LTS" name=Ubuntu version_id=24.04 codename=noble \
        id=ubuntu like=debian
}

_stub_apt_chain() {
    stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt.log"
exit 0
EOF
    stub apt-config <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub wget <<'EOF'
#!/usr/bin/env bash
echo "wget $*" >> "$TMP_DIR/wget.log"
case "$*" in *"dists/${WGET_MISSING_SUITE:-none}/Release"*) exit 8 ;; esac
exit 0
EOF
    stub curl <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$TMP_DIR/curl.log"
while [ $# -gt 0 ]; do
    [ "$1" = "-o" ] && : > "$2"
    shift
done
exit 0
EOF
}

_docker_repo() { detect_distro; setup_docker_apt_repo mirrors.aliyun.com; }

# ---------- 识别 ----------

@test "t_ubuntu2404_detect_distro" {
    _ubuntu_noble
    run_fn peek_distro
    assert_eq 0 "$RC" "detect rc"
    assert_eq "ubuntu||noble" "$OUT" "DIST|MAJOR|CODENAME (Ubuntu has no MAJOR gate)"
}

@test "t_ubuntu_derivative_via_id_like" {
    # ID_LIKE 同时提到 ubuntu 和 debian：归 ubuntu（debian 只排在后面才会命中）
    mk_os_release version_id=22.04 id=linuxmint like="ubuntu debian" codename=jammy
    run_fn peek_distro
    assert_eq 0 "$RC" "ubuntu-blooded derivative rc"
    assert_eq "ubuntu||jammy" "$OUT" "linuxmint is handled as ubuntu"
    mk_os_release version_id=24.04 id=pop like=ubuntu codename=noble
    run_fn peek_distro
    assert_eq "ubuntu||noble" "$OUT" "Pop!_OS is handled as ubuntu"
    mk_os_release version_id=24.04 id=fedora like="rhel centos fedora" codename=""
    run_fn peek_distro
    assert_fails "rpm-blooded distro is refused" test "$RC" -eq 0
    assert_contains "Ubuntu/Debian only, detected: fedora 24.04" "$ERR" "reports the detected id"
}

# ---------- 换源：security 与主仓库同路径 ----------

@test "t_ubuntu_mirror_single_path_for_security" {
    _stub_apt_chain
    _ubuntu_noble
    run_fn do_mirror 1
    assert_eq 0 "$RC" "mirror rc"
    local src="$APT_DIR/sources.list.d/ubuntu.sources" body
    body="$(cat "$src")"
    assert_grep_count 'URIs: https://mirrors.aliyun.com/ubuntu/' "$src" 2 "main and security share /ubuntu/"
    assert_grep_count 'debian' "$src" 0 "no debian path on ubuntu"
    assert_contains "Suites: noble noble-updates noble-backports" "$body" "suites"
    assert_contains "Suites: noble-security" "$body" "security suite"
    assert_contains "Components: main restricted universe multiverse" "$body" "ubuntu components"
    assert_contains "Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg" "$body" "ubuntu keyring"
    assert_grep_count 'non-free' "$src" 0 "no non-free component on ubuntu"
}

# ---------- docker-ce 源：代号 noble，回退目标也是 noble ----------

@test "t_ubuntu_docker_repo_suite_noble" {
    _stub_apt_chain
    _ubuntu_noble
    run_fn _docker_repo
    assert_eq 0 "$RC" "docker repo rc"
    assert_contains "URIs: https://mirrors.aliyun.com/docker-ce/linux/ubuntu" "$(cat "$DOCKER_APT_SOURCES")" "repo path follows DIST"
    assert_contains "Suites: noble" "$(cat "$DOCKER_APT_SOURCES")" "suite is the codename"
}

@test "t_ubuntu_docker_repo_no_fallback_warning_when_target_equals_fallback" {
    _stub_apt_chain
    _ubuntu_noble
    # 镜像站连 noble 都没有：代号保持 noble（回退目标就是自己），但不能再写「回退到 noble」误导人
    export WGET_MISSING_SUITE=noble
    run_fn _docker_repo
    assert_eq 0 "$RC" "docker repo rc"
    assert_contains "Suites: noble" "$(cat "$DOCKER_APT_SOURCES")" "suite unchanged"
    case "$OUT" in
        *"falling back"*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] fallback to itself must not be announced" >&2
            return 1 ;;
    esac
}

# ---------- 规格（待定口径 / 待前置改造后打开） ----------

@test "t_ubuntu_version_floor_enforced" {
    skip "文件头写 Ubuntu 18.04+，detect_distro 没有版本门槛：更老的版本要不要拒绝待定"
}

@test "t_ubuntu_swap_zram_disabled" {
    skip "待 disable_swap_permanent 的落点支持路径覆盖：桌面版 Ubuntu 的 zram swap 也要关掉"
}

@test "t_ubuntu_cloud_image_url_and_cloud_init" {
    skip "kvm create --cloud -o ubuntu24.04 的镜像 URL 与 cloud-init 参数（t_cloud_img_* 已覆盖镜像，参数拼装待补）"
}
