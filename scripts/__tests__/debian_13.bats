#!/usr/bin/env bats
# Debian 系基础测试（docs/脚本改进计划-POSIX日志与测试.md §4.7）。
# 夹具 = 各版本官方镜像里 /etc/os-release 的字段（2026-12 对照各发行版 base-files 包核对），
# 通过 OS_RELEASE_FILE 喂给 setup-deb.sh；写文件一律落在 APT_DIR / DOCKER_APT_* 指向的临时目录。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh debian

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

# apt 链路的四个桩：只记调用日志。wget 由 WGET_MISSING_SUITE 控制「镜像站没有这个代号目录」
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

# detect_distro + setup_docker_apt_repo 连着跑（真机上 DIST / CODENAME 就是这么来的）
_docker_repo() { detect_distro; setup_docker_apt_repo mirrors.aliyun.com; }

# ---------- 识别 ----------

@test "t_debian13_detect_distro" {
    mk_os_release name="Debian GNU/Linux" version_id=13 id=debian \
        pretty="Debian GNU/Linux 13 (trixie)" codename=trixie
    run_fn peek_distro
    assert_eq 0 "$RC" "detect rc"
    assert_eq "debian|13|trixie" "$OUT" "DIST|MAJOR|CODENAME"
}

@test "t_debian_supported_versions" {
    local v
    for v in "12 bookworm" "11 bullseye"; do
        set -- $v
        mk_os_release version_id="$1" id=debian codename="$2"
        run_fn peek_distro
        assert_eq 0 "$RC" "Debian $1 rc"
        assert_eq "debian|$1|$2" "$OUT" "Debian $1"
    done
    # 点版本取主版本号
    mk_os_release version_id=13.1 id=debian codename=trixie
    run_fn peek_distro
    assert_eq "debian|13|trixie" "$OUT" "13.1 -> MAJOR 13"
}

@test "t_debian10_rejected" {
    mk_os_release version_id=10 id=debian codename=buster
    run_fn peek_distro
    assert_fails "Debian 10 is refused" test "$RC" -eq 0
    assert_contains "Debian 10 not supported" "$ERR" "says which version and why"
}

@test "t_debian_without_codename_rejected" {
    mk_os_release version_id=13 id=debian
    run_fn peek_distro
    assert_fails "no VERSION_CODENAME is refused" test "$RC" -eq 0
    assert_contains "Cannot read VERSION_CODENAME" "$ERR" "names the missing field"
}

@test "t_debian_derivative_via_id_like" {
    # ID 不在白名单、ID_LIKE 提到 debian 的衍生版按 debian 处理，后面的版本门槛照常
    mk_os_release version_id=12 id=raspbian like=debian codename=bookworm
    run_fn peek_distro
    assert_eq 0 "$RC" "debian-blooded derivative rc"
    assert_eq "debian|12|bookworm" "$OUT" "derivative treated as debian"
    mk_os_release version_id=12 id=deepin like=deepin codename=bookworm
    run_fn peek_distro
    assert_fails "ID_LIKE without debian/ubuntu is refused" test "$RC" -eq 0
    assert_contains "Ubuntu/Debian only, detected: deepin 12" "$ERR" "reports the detected id"
}

# ---------- 换源：独立 security 套件、keyring、组件集 ----------

@test "t_debian13_mirror_security_suite_and_keyring" {
    _stub_apt_chain
    mk_os_release version_id=13 id=debian codename=trixie
    run_fn do_mirror 1
    assert_eq 0 "$RC" "mirror rc"
    local src="$APT_DIR/sources.list.d/debian.sources" body
    body="$(cat "$src")"
    assert_contains "URIs: https://mirrors.aliyun.com/debian/" "$body" "main repo under /debian"
    assert_contains "URIs: https://mirrors.aliyun.com/debian-security/" "$body" "security suite is a separate path on Debian"
    assert_contains "Suites: trixie trixie-updates trixie-backports" "$body" "suites use the codename"
    assert_contains "Suites: trixie-security" "$body" "security suite name"
    assert_contains "Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg" "$body" "debian keyring"
    assert_grep_count 'non-free-firmware' "$src" 2 "trixie has non-free-firmware in both stanzas"
    assert_contains "update" "$(cat "$TMP_DIR/apt.log")" "refreshes the index"
}

@test "t_debian11_components_without_firmware" {
    _stub_apt_chain
    mk_os_release version_id=11 id=debian codename=bullseye
    run_fn do_mirror 1
    assert_eq 0 "$RC" "mirror rc"
    local src="$APT_DIR/sources.list.d/debian.sources"
    assert_contains "Components: main contrib non-free" "$(cat "$src")" "bullseye components"
    assert_grep_count 'non-free-firmware' "$src" 0 "non-free-firmware only exists from bookworm on"
}

# ---------- docker-ce 源：代号回退 ----------

@test "t_debian_docker_repo_falls_back_to_bookworm" {
    _stub_apt_chain
    mk_os_release version_id=13 id=debian codename=trixie
    export WGET_MISSING_SUITE=trixie
    run_fn _docker_repo
    assert_eq 0 "$RC" "docker repo rc"
    assert_contains "dists/trixie/Release" "$(cat "$TMP_DIR/wget.log")" "probes the mirror for trixie first"
    assert_contains "falling back to bookworm" "$OUT" "tells the operator about the fallback"
    assert_contains "Suites: bookworm" "$(cat "$DOCKER_APT_SOURCES")" "sources use the fallback suite"
    assert_contains "URIs: https://mirrors.aliyun.com/docker-ce/linux/debian" "$(cat "$DOCKER_APT_SOURCES")" "repo path follows DIST"
    assert_contains "/docker-ce/linux/debian/gpg" "$(cat "$TMP_DIR/curl.log")" "keyring downloaded from the same path"
}

@test "t_debian13_docker_repo_keeps_trixie_when_mirror_has_it" {
    _stub_apt_chain
    mk_os_release version_id=13 id=debian codename=trixie
    run_fn _docker_repo
    assert_eq 0 "$RC" "docker repo rc"
    assert_contains "Suites: trixie" "$(cat "$DOCKER_APT_SOURCES")" "no fallback when the mirror has trixie"
    case "$OUT" in
        *"falling back"*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] must not warn about a fallback" >&2
            return 1 ;;
    esac
}

# ---------- 规格（待前置改造后打开） ----------

@test "t_debian_derivative_mirror_layout" {
    skip "§2.4 第 3 步：镜像站没有该衍生版的仓库时要明确跳过换源并说明（现在只有代号回退）"
}

# ---------- repo-switch / k8s-update 跨 minor 闸（手册 5.0.1、9.3 禁区；改进文档 §7.3-3） ----------
@test "t_repo_switch_deb822_points_to_target_series" {
    _stub_apt_chain
    mk_os_release name="Debian GNU/Linux" version_id=13 id=debian \
        pretty="Debian GNU/Linux 13 (trixie)" codename=trixie
    stub gpg <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" = "-o" ] && : > "$2"; shift; done
exit 0
EOF
    K8S_APT_KEYRING="$TMP_DIR/apt/keyrings/kubernetes-apt-keyring.gpg"
    K8S_APT_SOURCES="$TMP_DIR/apt/kubernetes.sources"
    run_fn do_repo_switch -k 1.38
    assert_eq 0 "$RC" "repo-switch rc 0"
    assert_contains "URIs: https://pkgs.k8s.io/core:/stable:/v1.38/deb/" "$(cat "$K8S_APT_SOURCES")" \
        "deb822 指向目标系列"
    assert_contains "Signed-By: $K8S_APT_KEYRING" "$(cat "$K8S_APT_SOURCES")" "keyring 路径一致"
    assert_contains "[ok] kubernetes repo switched to v1.38" "$OUT" "只切源并刷新索引，不装包"
    assert_eq "[STATUS] changed" "$(printf '%s\n' "$OUT" | sed -n '$p')" "[STATUS] 收尾"
    assert_not_contains "kubelet" "$(cat "$TMP_DIR/apt.log")" "全程没有动 kubelet 包"
}

@test "t_k8s_update_refuses_minor_bump" {
    # §7.3-3：已装 kubeadm 1.36 时，-k 1.37 / -k 1.35 都拒绝，装包不得发生；同系列放行
    _stub_apt_chain
    mk_os_release name="Debian GNU/Linux" version_id=13 id=debian \
        pretty="Debian GNU/Linux 13 (trixie)" codename=trixie
    stub kubeadm <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"version -o short"*) printf 'v1.36.1\n' ;;
esac
exit 0
EOF
    run_fn do_k8s_update -k 1.37
    assert_eq 1 "$RC" "向上跨 minor 拒绝"
    assert_contains "k8s-update refuses to cross minors: installed kubeadm is v1.36, -k targets v1.37" "$ERR" "报错带两个版本"
    assert_contains "repo-switch -> upgrade-precheck -> upgrade-control -> upgrade-node" "$ERR" "给出替代链路"
    assert_not_contains "kubelet" "$(cat "$TMP_DIR/apt.log")" "拒绝路径不装包"
    run_fn do_k8s_update -k 1.35
    assert_eq 1 "$RC" "向下跨 minor 同样拒绝"
    # 同系列补丁：闸放行，正常走到装包收尾
    stub gpg <<'EOF'
#!/usr/bin/env bash
while [ $# -gt 0 ]; do [ "$1" = "-o" ] && : > "$2"; shift; done
exit 0
EOF
    stub apt-mark <<'EOF'
#!/usr/bin/env bash
echo "apt-mark $*" >> "$TMP_DIR/apt.log"
exit 0
EOF
    stub systemctl <<'EOF'
#!/usr/bin/env bash
echo "systemctl $*" >> "$TMP_DIR/apt.log"
exit 0
EOF
    stub kubelet <<'EOF'
#!/usr/bin/env bash
printf 'Kubelet Version: v1.36.1\n'
EOF
    : > "$TMP_DIR/apt.log"
    K8S_APT_KEYRING="$TMP_DIR/apt/keyrings/k8s.gpg" K8S_APT_SOURCES="$TMP_DIR/apt/k8s.sources" \
        run_fn do_k8s_update -k 1.36
    assert_eq 0 "$RC" "同系列补丁放行"
    # apt_install 会在 install 前带 -o 加固参数（锁等待/重试/超时）：断言用子串，不带 apt-get 前缀
    assert_contains "install -y kubelet kubeadm kubectl cri-tools" "$(cat "$TMP_DIR/apt.log")" \
        "放行后正常装包（无 --allow-change-held-packages）"
}
