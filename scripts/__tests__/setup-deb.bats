#!/usr/bin/env bats
# setup-deb.sh 的单元测试：containerd 缺失时自动补齐（K8s 不再要求先装 Docker）。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh setup-deb
source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-deb.sh

# 测试里轮询间隔缩短到 50ms，避免每装一次都等心跳周期
# 缩短被测脚本心跳等待，仅测试用
# shellcheck disable=SC2034
HEARTBEAT_INTERVAL=0.05

# 默认让 command -v 只看桩目录（桩文件放进 $STUB_DIR 即视为已安装）；
# 不暴露宿主机真实命令，避免 WSL 上预装的 containerd 等让用例失真。
FAKE_ONLY=""
# 限制 command -v 只看桩目录，供被测脚本读取
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

# apt-config 桩：未配置代理，use_apt_proxy 输出空
stub apt-config <<'EOF'
#!/usr/bin/env bash
exit 0
EOF

# apt-get 桩：只有安装 $1 指定的包时才"装上" containerd，其余包视为仓库缺包失败
stub_apt_get_installs() { # $1=能装成的包名（containerd 或 containerd.io）
    local pkg="$1"
    stub apt-get <<EOF
#!/usr/bin/env bash
echo "apt-get \$*" >> "\$TMP_DIR/apt.log"
echo "env DEBIAN_FRONTEND=\${DEBIAN_FRONTEND:-} NEEDRESTART_MODE=\${NEEDRESTART_MODE:-}" >> "\$TMP_DIR/apt.log"
is_install=0
for a in "\$@"; do
    [ "\$a" = "install" ] && is_install=1
done
if [ "\$is_install" = "1" ]; then
    case " \$* " in
        *" ${pkg} "*)
            printf '#!/usr/bin/env bash\\necho "containerd github.com/containerd/containerd/v2 v2.1.4 abc"\\n' > "\$TMP_DIR/stubs/containerd"
            chmod +x "\$TMP_DIR/stubs/containerd"
            exit 0 ;;
    esac
    case " \$* " in
        *" containerd"*) exit 100 ;;
    esac
fi
exit 0
EOF
}

# curl 桩：把 -o 指向的目标写成假 keyring
stub_curl_ok() {
    stub curl <<'EOF'
#!/usr/bin/env bash
out=""
while [ $# -gt 0 ]; do
    if [ "$1" = "-o" ]; then out="$2"; shift; fi
    shift
done
[ -n "$out" ] && printf 'fake-key\n' > "$out"
exit 0
EOF
}

# 隔离产物路径：docker-ce apt 源写到临时目录而不是 /etc/apt
reset_containerd_env() {
    rm -f "$STUB_DIR/containerd" "$TMP_DIR/apt.log" \
        "$TMP_DIR/docker.sources" "$TMP_DIR/docker.asc"
    export DOCKER_APT_KEYRING="$TMP_DIR/docker.asc"
    export DOCKER_APT_SOURCES="$TMP_DIR/docker.sources"
    FAKE_ONLY=""
}

# 装包前固定刷新索引（「刷新软件源索引」步骤已移除，刷新内置于 apt_install）：
# 每轮运行刷一次（显式 apt_update 之后跳过）；run_sh 让两条 apt_install 同处一轮运行
@test "t_apt_install_refreshes_index_once_per_run" {
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
case " $* " in
  *" update "*)  echo update >> "$TMP_DIR/apt.log"; touch "$TMP_DIR/fresh"; exit 0 ;;
  *" install "*) echo install >> "$TMP_DIR/apt.log"
                 [ -f "$TMP_DIR/fresh" ] || { echo "E: no installation candidate" >&2; exit 100; } ;;
esac
exit 0
STUBEOF
    # 两次 apt_install 必须在同一进程里（run_sh 的 bash -c 会开新进程丢掉 sourced 函数）
    run_fn bash -c 'unset DEBUG; set -Eeuo pipefail; source "$1"; apt_install ca-certificates; apt_install gnupg' \
        _ "$SCRIPTS_DIR/setup-deb.sh"
    assert_eq 0 "$RC" "install rc"
    assert_eq "update install install " "$(tr '\n' ' ' < "$TMP_DIR/apt.log")" \
        "first install refreshes once, later installs skip (freshness flag)"
}

# 刷新失败不阻断安装（离线机器可能靠本地已有索引装包）；新鲜标记不置位，
# 下一条 apt_install 会重试刷新
@test "t_apt_install_survives_index_refresh_failure" {
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
case " $* " in
  *" update "*)  echo update >> "$TMP_DIR/apt.log"; exit 100 ;;
  *" install "*) echo install >> "$TMP_DIR/apt.log"; exit 0 ;;
esac
exit 0
STUBEOF
    run_fn bash -c 'unset DEBUG; set -Eeuo pipefail; source "$1"; apt_install curl; apt_install gnupg' \
        _ "$SCRIPTS_DIR/setup-deb.sh"
    assert_eq 0 "$RC" "refresh failure does not block install"
    assert_eq "update install update install " "$(tr '\n' ' ' < "$TMP_DIR/apt.log")" \
        "flag not set on failure: next install retries refresh"
    assert_contains "[warn] apt index refresh failed" "$ERR" "warns on stderr"
}

# stamp 跨运行生效（本次改造的核心）：两个 run_fn = 两次独立脚本运行（GUI 每个操作
# 一次运行），stamp 在共享的 $TMP_DIR（lib.sh 把 APT_INDEX_STAMP 指到用例临时目录），
# 模拟同一台机器先后两个操作——第二次运行不再付全量刷新
@test "t_apt_index_stamp_skips_refresh_across_runs" {
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
case " $* " in
  *" update "*)  echo update >> "$TMP_DIR/apt.log"; exit 0 ;;
  *" install "*) echo install >> "$TMP_DIR/apt.log"; exit 0 ;;
esac
exit 0
STUBEOF
    run_fn apt_install ca-certificates
    assert_eq 0 "$RC" "first run rc"
    [ -s "$APT_INDEX_STAMP" ] || { echo "  FAIL [${BATS_TEST_DESCRIPTION:-}] apt_update must write the stamp" >&2; return 1; }
    run_fn apt_install gnupg
    assert_eq 0 "$RC" "second run rc"
    assert_eq "update install install " "$(tr '\n' ' ' < "$TMP_DIR/apt.log")" \
        "second run skips refresh: stamp survives across script runs"
}

# TTL 过期恢复刷新：把 stamp 回拨 1 小时（默认 TTL 600s），下一次运行重新 update
@test "t_apt_index_stamp_ttl_expiry_triggers_refresh" {
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
case " $* " in
  *" update "*)  echo update >> "$TMP_DIR/apt.log"; exit 0 ;;
  *" install "*) echo install >> "$TMP_DIR/apt.log"; exit 0 ;;
esac
exit 0
STUBEOF
    run_fn apt_install ca-certificates
    assert_eq "update install " "$(tr '\n' ' ' < "$TMP_DIR/apt.log")" "first run refreshes"
    echo $(( $(cat "$APT_INDEX_STAMP") - 3600 )) > "$APT_INDEX_STAMP"
    run_fn apt_install gnupg
    assert_eq 0 "$RC" "second run rc"
    assert_eq "update install update install " "$(tr '\n' ' ' < "$TMP_DIR/apt.log")" \
        "expired stamp triggers a fresh refresh"
}

# stamp_fresh/stamp_write 单元语义：无文件/空文件/损坏内容/未来时间戳（时钟回拨）/
# TTL=0/恰好到 TTL 都按不新鲜处理；只有 0 <= age < TTL 算新鲜；
# 写入失败被吞掉（fail-open：下个操作重新刷新，不影响正确性）
@test "t_stamp_fresh_semantics" {
    local f="$TMP_DIR/s.stamp" desc="${BATS_TEST_DESCRIPTION:-}"
    run_fn stamp_fresh "$f" 600
    if [ "$RC" -eq 0 ]; then echo "  FAIL [$desc] missing stamp must not be fresh" >&2; return 1; fi
    run_fn stamp_write "$f"
    assert_eq 0 "$RC" "stamp_write rc"
    grep -qE '^[0-9]+$' "$f" || { echo "  FAIL [$desc] stamp must contain an epoch" >&2; return 1; }
    run_fn stamp_fresh "$f" 600
    assert_eq 0 "$RC" "fresh stamp within TTL"
    printf '' > "$f"
    run_fn stamp_fresh "$f" 600
    if [ "$RC" -eq 0 ]; then echo "  FAIL [$desc] empty stamp must not be fresh" >&2; return 1; fi
    printf 'garbage' > "$f"
    run_fn stamp_fresh "$f" 600
    if [ "$RC" -eq 0 ]; then echo "  FAIL [$desc] corrupt stamp must not be fresh" >&2; return 1; fi
    echo $(( $(date +%s) + 3600 )) > "$f"
    run_fn stamp_fresh "$f" 600
    if [ "$RC" -eq 0 ]; then echo "  FAIL [$desc] future stamp (clock rollback) must not be fresh" >&2; return 1; fi
    echo $(( $(date +%s) - 600 )) > "$f"
    run_fn stamp_fresh "$f" 600
    if [ "$RC" -eq 0 ]; then echo "  FAIL [$desc] age == TTL must count as expired" >&2; return 1; fi
    run_fn stamp_fresh "$f" 0
    if [ "$RC" -eq 0 ]; then echo "  FAIL [$desc] TTL=0 must disable the cache" >&2; return 1; fi
    # 留 10s 余量：599 只给 1s，套件并行跑时调度一卡就跨过 TTL（2027-01-01 全量里偶发红）
    echo $(( $(date +%s) - 590 )) > "$f"
    run_fn stamp_fresh "$f" 600
    assert_eq 0 "$RC" "age < TTL is fresh"
    run_fn stamp_write "$TMP_DIR/no-such-dir/s.stamp"
    assert_eq 0 "$RC" "stamp_write failure is swallowed (fail-open)"
}

# 内核更新的固件策略：虚拟/云变体（virtual/kvm/aws/gcp/azure）不装 linux-firmware
# （virtio 驱动在内核里，强装会白拉几百 MB 全厂商 blob——实测 noble 664MB）；
# 物理变体（generic/hwe 等）照装。Debian 的 linux-image-* 无变体信号，按物理机处理。
_do_kernel_update_fixture() {
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get:$*" >> "$TMP_DIR/k.log"
exit 0
STUBEOF
    run_fn bash -c 'unset DEBUG; set -Eeuo pipefail; source "$1";
        need_root() { :; }
        detect_distro() { :; }
        use_apt_proxy() { :; }
        apt_update() { :; }
        dpkg() { cat "$TMP_DIR/dpkg-l"; }
        log_net() { local l="$1"; shift; echo "log_net:$l" >> "$TMP_DIR/k.log"; "$@"; }
        log_try() { local l="$1"; shift; echo "log_try:$l" >> "$TMP_DIR/k.log"; "$@"; }
        apt_install() { echo "apt_install:$*" >> "$TMP_DIR/k.log"; }
        do_kernel_update' _ "$SCRIPTS_DIR/setup-deb.sh"
}

@test "t_kernel_update_skips_firmware_for_virtual_variants" {
    printf 'ii  linux-virtual\t6.8.0-163.163\tamd64\n' > "$TMP_DIR/dpkg-l"
    _do_kernel_update_fixture
    assert_eq 0 "$RC" "rc"
    assert_contains "[skip] firmware not needed for virtual/cloud kernel variants" "$OUT" "虚拟变体跳过固件"
    assert_contains "apt_install:linux-virtual" "$(cat "$TMP_DIR/k.log")" "元包照常安装"
    assert_eq 0 "$(grep -c 'linux-firmware' "$TMP_DIR/k.log")" "全程不碰 linux-firmware"
}

@test "t_kernel_update_installs_firmware_for_generic_variants" {
    printf 'ii  linux-generic\t6.8.0-163.163\tamd64\n' > "$TMP_DIR/dpkg-l"
    _do_kernel_update_fixture
    assert_eq 0 "$RC" "rc"
    assert_not_contains "[skip] firmware" "$OUT" "物理变体不跳过"
    assert_contains "log_try:apt install linux-firmware" "$(cat "$TMP_DIR/k.log")" "物理机照装固件"
    assert_contains "apt_install:linux-firmware" "$(cat "$TMP_DIR/k.log")" "固件走 apt_install"
}

@test "t_kernel_update_installs_firmware_for_debian_image_meta" {
    printf 'ii  linux-image-amd64\t6.1.0-28\tamd64\n' > "$TMP_DIR/dpkg-l"
    _do_kernel_update_fixture
    assert_eq 0 "$RC" "rc"
    assert_contains "apt_install:linux-firmware" "$(cat "$TMP_DIR/k.log")" "Debian 元包无变体信号：照装固件"
}

@test "t_apt_proxy_url_prefers_http_and_avoids_sigpipe" {
    # 大量 apt-config 输出 + pipefail：awk 不能用 exit 提前关管道（会 141 SIGPIPE）
    stub apt-config <<'EOF'
#!/usr/bin/env bash
i=0
while [ $i -lt 3000 ]; do
    printf 'APT::SomeLongOption%d "value%d";\n' "$i" "$i"
    i=$((i + 1))
done
echo 'Acquire::https::Proxy "http://https-proxy:8888";'
echo 'Acquire::http::Proxy "http://http-proxy:8888";'
EOF
    run_fn apt_proxy_url
    assert_eq 0 "$RC" "large apt-config dump -> rc 0 (no SIGPIPE)"
    assert_eq "http://http-proxy:8888" "$OUT" "prefers http proxy"

    stub apt-config <<'EOF'
#!/usr/bin/env bash
echo 'Acquire::https::Proxy "http://https-proxy:8888";'
EOF
    run_fn apt_proxy_url
    assert_eq 0 "$RC" "https only -> rc 0"
    assert_eq "http://https-proxy:8888" "$OUT" "falls back to https proxy"

    stub apt-config <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    run_fn apt_proxy_url
    assert_eq 0 "$RC" "no proxy -> rc 0"
    assert_eq "" "$OUT" "no proxy -> empty"
}

# containerd 版本桩
stub_containerd_version() {
    local ver="$1"
    printf '#!/usr/bin/env bash\necho "containerd github.com/containerd/containerd/v2 v%s abc"\n' "$ver" > "$STUB_DIR/containerd"
    chmod +x "$STUB_DIR/containerd"
}

@test "t_containerd_version_ok_boundaries" {
    reset_containerd_env
    stub_containerd_version 1.5.11
    run_fn containerd_version_ok
    assert_eq 1 "$RC" "1.5 is too old for CRI v1"
    stub_containerd_version 1.6.33
    run_fn containerd_version_ok
    assert_eq 1 "$RC" "1.6 is rejected (need >= 1.7)"
    stub_containerd_version 1.7.29
    run_fn containerd_version_ok
    assert_eq 0 "$RC" "1.7.29 accepted"
    stub_containerd_version 2.1.4
    run_fn containerd_version_ok
    assert_eq 0 "$RC" "2.1.4 accepted"
    stub containerd <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    run_fn containerd_version_ok
    assert_eq 1 "$RC" "unparseable version rejected"
    rm -f "$STUB_DIR/containerd"
}


@test "t_containerd_version_ok_gated_by_kubeadm_series" {
    # 台账 §6 P1 分档：kubeadm minor >= 1.36 时 containerd 1.x 不放行（需 2.x）；
    # kubeadm <= 1.35 或无 kubeadm 时 1.7.x 放行但置 EOL [warn]
    reset_containerd_env
    stub_containerd_version 1.7.29
    stub kubeadm <<'STUBEOF'
#!/usr/bin/env bash
case "$*" in *"version -o short"*) printf 'v%s\n' "$FAKE_KUBEADM_VER";; esac
exit 0
STUBEOF
    # 直接调用（不走 run_fn 的子 shell）：CONTAINERD_REQ_DESC/EOL_WARN 由被测函数
    # 设置，必须留在当前 shell 才能断言
    local gate_rc=0
    FAKE_CMDS="kubeadm" FAKE_KUBEADM_VER=1.38.2 containerd_version_ok || gate_rc=$?
    assert_eq 1 "$gate_rc" "kubeadm 1.38 拒绝 containerd 1.7"
    case "${CONTAINERD_REQ_DESC:-}" in *"2.0"*) ;; *) echo "  FAIL [kubeadm series gate] 门槛描述应指向 2.x" >&2; return 1;; esac
    local ok_rc=0
    FAKE_CMDS="kubeadm" FAKE_KUBEADM_VER=1.35.0 containerd_version_ok || ok_rc=$?
    assert_eq 0 "$ok_rc" "kubeadm 1.35 放行 1.7.x（原 1.7 门槛）"
    case "${CONTAINERD_EOL_WARN:-}" in *EOL*) ;; *) echo "  FAIL [kubeadm series gate] 放行 1.x 应置 EOL 警告" >&2; return 1;; esac
    rm -f "$STUB_DIR/kubeadm"
    FAKE_CMDS=""
}

@test "t_ensure_containerd_upgrades_old_version" {
    reset_containerd_env
    stub_containerd_version 1.5.11
    stub_apt_get_installs containerd.io
    stub_curl_ok
    stub wget <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    DIST=ubuntu CODENAME=noble MIRROR=mirrors.aliyun.com run_fn ensure_containerd
    assert_eq 0 "$RC" "old containerd upgraded rc 0"
    assert_contains "too old (need" "$OUT" "explains upgrade reason"
    assert_contains "installed containerd.io from docker-ce repo" "$OUT" "reports containerd.io upgrade"
    assert_contains "remove -y containerd runc" "$(cat "$TMP_DIR/apt.log")" "removes conflicting old packages"
    assert_contains "install -y containerd.io" "$(cat "$TMP_DIR/apt.log")" "installs containerd.io"
}

@test "t_ensure_containerd_noop_when_present" {
    reset_containerd_env
    stub_containerd_version 2.1.4
    run_fn ensure_containerd
    assert_eq 0 "$RC" "already-present containerd -> rc 0"
    assert_eq "" "$OUT" "already-present containerd -> no output"
}

@test "t_verify_containerd_cri_uses_crictl" {
    reset_containerd_env
    stub_containerd_version 2.1.4
    stub crictl <<'EOF'
#!/usr/bin/env bash
echo "runtime.v1.RuntimeService ok"
EOF
    run_fn verify_containerd_cri
    assert_eq 0 "$RC" "crictl info success -> rc 0"
    assert_contains "containerd CRI plugin active (2.1.4)" "$OUT" "reports version"
    stub crictl <<'EOF'
#!/usr/bin/env bash
echo "rpc error: code = Unimplemented desc = unknown service runtime.v1.RuntimeService" >&2
exit 1
EOF
    stub sleep <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    run_fn verify_containerd_cri
    assert_eq 1 "$RC" "crictl info unimplemented -> rc 1"
    assert_contains "unknown service runtime.v1.RuntimeService" "$ERR" "surfaces rpc error"
    rm -f "$STUB_DIR/crictl" "$STUB_DIR/sleep"
}

@test "t_ensure_containerd_installs_from_distro" {
    reset_containerd_env
    stub_apt_get_installs containerd
    run_fn ensure_containerd
    assert_eq 0 "$RC" "distro install rc 0"
    assert_contains "installed containerd from distro repo" "$OUT" "reports distro install"
    assert_contains "install -y containerd" "$(cat "$TMP_DIR/apt.log" 2>/dev/null)" "uses distro package"
    assert_contains "DEBIAN_FRONTEND=noninteractive" "$(cat "$TMP_DIR/apt.log" 2>/dev/null)" "apt runs non-interactively"
    assert_contains "NEEDRESTART_MODE=a" "$(cat "$TMP_DIR/apt.log" 2>/dev/null)" "needrestart does not prompt"
}

@test "t_ensure_containerd_falls_back_to_docker_ce_repo" {
    reset_containerd_env
    stub_apt_get_installs containerd.io
    stub_curl_ok
    stub wget <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    DIST=ubuntu CODENAME=noble MIRROR=mirrors.aliyun.com run_fn ensure_containerd
    assert_eq 0 "$RC" "fallback rc 0"
    assert_contains "installed containerd.io from docker-ce repo" "$OUT" "reports containerd.io fallback"
    assert_contains "install -y containerd.io" "$(cat "$TMP_DIR/apt.log")" "installs containerd.io"
    local sources
    sources=$(cat "$TMP_DIR/docker.sources")
    assert_contains "URIs: https://mirrors.aliyun.com/docker-ce/linux/ubuntu" "$sources" "writes docker-ce source for ubuntu"
    assert_contains "Suites: noble" "$sources" "uses noble suite"
    assert_contains "Signed-By: $TMP_DIR/docker.asc" "$sources" "keyring path"
    assert_contains "fake-key" "$(cat "$TMP_DIR/docker.asc")" "downloads keyring"
}

@test "t_ensure_containerd_repo_suite_falls_back_to_noble" {
    reset_containerd_env
    stub_apt_get_installs containerd.io
    stub_curl_ok
    stub wget <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    DIST=ubuntu CODENAME=plucky MIRROR=mirrors.aliyun.com run_fn ensure_containerd
    assert_eq 0 "$RC" "fallback rc 0 with unknown suite"
    assert_contains "Suites: noble" "$(cat "$TMP_DIR/docker.sources")" "unknown codename falls back to noble"
}

@test "t_ensure_containerd_fails_when_both_paths_fail" {
    reset_containerd_env
    stub_apt_get_installs none
    stub_curl_ok
    stub wget <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    DIST=debian CODENAME=bookworm MIRROR=mirrors.aliyun.com run_fn ensure_containerd
    assert_eq 1 "$RC" "both paths failing -> non-zero"
    assert_contains "failed to install containerd.io" "$ERR" "explains final failure"
}

@test "t_enable_containerd_certs_d" {
    local cfg="$TMP_DIR/config.toml" certs="$TMP_DIR/certs.d"
    cat > "$cfg" <<'EOF'
version = 3
[plugins]
  [plugins.'io.containerd.cri.v1.images']
    [plugins.'io.containerd.cri.v1.images'.registry]
      config_path = ""
    [plugins.'io.containerd.cri.v1.images'.image_decryption]
      default = ''
  [plugins.'io.containerd.cri.v1.images'.registry.mirrors."docker.io"]
    endpoint = ["https://docker.1ms.run"]
EOF
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "enable certs.d rc 0"
    assert_contains "config_path = \"$certs\"" "$(cat "$cfg")" "config_path points to certs.d"
    case "$(cat "$cfg")" in
        *registry.mirrors*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] legacy registry.mirrors removed (互斥)" >&2
            return 1 ;;
    esac
    assert_contains "image_decryption" "$(cat "$cfg")" "other plugin sections preserved"
}

@test "t_enable_containerd_certs_d_adds_missing_config_path" {
    local cfg="$TMP_DIR/config-no-path.toml" certs="$TMP_DIR/certs2.d"
    cat > "$cfg" <<'EOF'
version = 3
[plugins."io.containerd.cri.v1.images".registry.mirrors."docker.io"]
  endpoint = ["https://docker.1ms.run"]
EOF
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "add missing config_path rc 0"
    assert_contains "[plugins.\"io.containerd.cri.v1.images\".registry]" "$(cat "$cfg")" "appends registry section"
    assert_contains "config_path = \"$certs\"" "$(cat "$cfg")" "config_path added"
}

@test "t_migrate_containerd_mirrors_to_certs_d" {
    local cfg="$TMP_DIR/config-v2.toml" certs="$TMP_DIR/migrate-certs.d"
    cat > "$cfg" <<'EOF'
version = 2
[plugins."io.containerd.grpc.v1.cri".registry.mirrors."registry.k8s.io"]
  endpoint = ["https://registry.aliyuncs.com/google_containers"]
[plugins."io.containerd.grpc.v1.cri".registry.mirrors."docker.io"]
  endpoint = ["https://docker.1ms.run", "https://docker.xuanyuan.me"]
EOF
    run_fn migrate_containerd_mirrors "$cfg" "$certs"
    assert_eq 0 "$RC" "migration rc 0"
    local f1="$certs/registry.k8s.io/hosts.toml" f2="$certs/docker.io/hosts.toml"
    assert_contains 'server = "https://registry.k8s.io"' "$(cat "$f1")" "registry.k8s.io server"
    assert_contains '[host."https://registry.aliyuncs.com/google_containers"]' "$(cat "$f1")" "registry.k8s.io endpoint"
    assert_contains 'server = "https://registry-1.docker.io"' "$(cat "$f2")" "docker.io server"
    assert_contains '[host."https://docker.1ms.run"]' "$(cat "$f2")" "docker.io endpoint 1"
    assert_contains '[host."https://docker.xuanyuan.me"]' "$(cat "$f2")" "docker.io endpoint 2"
    # 增量：已有 hosts.toml 不被覆盖
    printf 'server = "https://custom"\n' > "$f2"
    run_fn migrate_containerd_mirrors "$cfg" "$certs"
    assert_eq 'server = "https://custom"' "$(cat "$f2")" "existing hosts.toml preserved"
}

@test "t_migrate_containerd_mirrors_multiline_and_tls" {
    local cfg="$TMP_DIR/config-multiline.toml" certs="$TMP_DIR/multiline-certs.d"
    cat > "$cfg" <<'EOF'
version = 3
[plugins.'io.containerd.cri.v1.images'.registry.mirrors.'docker.io']
  endpoint = [
    "http://192.168.40.100:5000",
    "https://docker.1ms.run"
  ]
[plugins.'io.containerd.cri.v1.images'.registry.configs.'192.168.40.100:5000'.tls]
  insecure_skip_verify = true
EOF
    run_fn migrate_containerd_mirrors "$cfg" "$certs"
    assert_eq 0 "$RC" "multiline migration rc 0"
    local f="$certs/docker.io/hosts.toml"
    assert_contains '[host."http://192.168.40.100:5000"]' "$(cat "$f")" "multiline endpoint 1"
    assert_contains '[host."https://docker.1ms.run"]' "$(cat "$f")" "multiline endpoint 2"
    assert_eq 1 "$(grep -c 'skip_verify = true' "$f")" "only insecure legacy host gets skip_verify"
    assert_contains '# generated by setup-registry-client.sh' "$(cat "$f")" "统一生成标记"
}

@test "t_migrate_containerd_mirrors_does_not_silently_drop_unparseable" {
    local cfg="$TMP_DIR/config-bad-mirror.toml" certs="$TMP_DIR/bad-certs.d"
    cat > "$cfg" <<'EOF'
version = 3
[plugins."io.containerd.cri.v1.images".registry.mirrors."docker.io"]
  endpoint = ["https://unterminated
EOF
    run_fn migrate_containerd_mirrors "$cfg" "$certs"
    assert_eq 1 "$RC" "unparseable mirror config fails instead of silent drop"
    assert_contains "no endpoint could be parsed" "$ERR" "explains unparseable mirror config"
}

@test "t_enable_containerd_certs_d_keeps_existing_registry_section" {
    local cfg="$TMP_DIR/config-existing-registry.toml" certs="$TMP_DIR/certs3.d"
    cat > "$cfg" <<'EOF'
version = 3
[plugins.'io.containerd.cri.v1.images'.registry]
  drain = false
EOF
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "existing registry section rc 0"
    assert_eq 1 "$(grep -c "\.registry]" "$cfg")" "no duplicate registry table appended"
    assert_contains "config_path = \"$certs\"" "$(cat "$cfg")" "config_path inserted into existing section"
    assert_contains "drain = false" "$(cat "$cfg")" "existing registry keys preserved"
}

@test "t_write_certs_d_hosts_incremental" {
    local certs="$TMP_DIR/write-certs.d"
    run_fn write_certs_d_hosts "$certs" "docker.io" "https://registry-1.docker.io" \
        "https://docker.1ms.run" "https://docker.1ms.run"
    assert_eq 0 "$RC" "write hosts.toml rc 0"
    local f="$certs/docker.io/hosts.toml"
    assert_contains '# generated by setup-registry-client.sh' "$(cat "$f")" "统一生成标记"
    assert_eq 1 "$(grep -c '^\[host\.' "$f")" "duplicate endpoints deduped"
    assert_contains 'server = "https://registry-1.docker.io"' "$(cat "$f")" "server field"
    run_fn write_certs_d_hosts "$certs" "docker.io" "https://registry-1.docker.io" "https://other"
    assert_contains "already exists" "$OUT" "existing hosts.toml kept"
    case "$(cat "$f")" in
        *'https://other'*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] existing hosts.toml must not be overwritten" >&2
            return 1 ;;
    esac
}

# ---------- precheck: init 前的只读环境预检（桩在 bats-helper.sh：stub_precheck_tools / write_precheck_config） ----------

@test "t_precheck_passes_with_required_env" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"
    printf '200 OK\n' > "$TMP_DIR/curl-v2-status"
    printf '200' > "$TMP_DIR/curl-manifest-code"
    FAKE_ONLY=1
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 0 "$RC" "precheck happy path rc 0"
    assert_contains "containerd CRI runtime active" "$OUT" "checks CRI"
    assert_contains "pause image present locally: registry.k8s.io/pause:3.10.2" "$OUT" "checks local pause tag"
    assert_contains "all 2 kubeadm images reachable" "$OUT" "checks manifests"
    assert_contains "ENVIRONMENT CHECK PASSED" "$OUT" "reports pass"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_precheck_fails_on_missing_pause_and_registry" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub_precheck_tools
    write_precheck_config
    rm -f "$TMP_DIR/ctr-images"
    printf '502 Bad Gateway\n' > "$TMP_DIR/curl-v2-status"
    FAKE_ONLY=1
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 1 "$RC" "precheck failure rc 1"
    assert_contains "pause image not present locally" "$OUT" "reports missing pause tag"
    assert_contains "registry unreachable: https://registry.aliyuncs.com/v2/ (HTTP 502" "$OUT" "reports registry 5xx"
    assert_contains "ENVIRONMENT CHECK FAILED" "$OUT" "reports failed conclusion"
    assert_contains "not a script bug" "$OUT" "distinguishes env failure from script bug"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_precheck_fails_on_image_manifest_error" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"
    printf '200 OK\n' > "$TMP_DIR/curl-v2-status"
    printf '502' > "$TMP_DIR/curl-manifest-code"
    FAKE_ONLY=1
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 1 "$RC" "precheck manifest error rc 1"
    assert_contains "registry image unavailable: registry.aliyuncs.com/google_containers/coredns:v1.15.0 (manifest HTTP 502)" "$OUT" "reports failing image"
    assert_contains "2 of 2 kubeadm images unreachable" "$OUT" "reports image failure count"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_precheck_checks_containerd_proxy_dropin" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub apt-config <<'EOF'
#!/usr/bin/env bash
echo 'Acquire::http::Proxy "http://proxy.example:8080";'
EOF
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"
    printf '200 OK\n' > "$TMP_DIR/curl-v2-status"
    printf '200' > "$TMP_DIR/curl-manifest-code"
    FAKE_ONLY=1
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 0 "$RC" "missing proxy drop-in is a warning (private-registry-only nodes allowed)"
    assert_contains "download proxy from system config: http://proxy.example:8080" "$OUT" "uses system proxy"
    assert_contains "[warn] system proxy configured but containerd proxy drop-in missing" "$OUT" "reports missing drop-in as warn"
    printf '[Service]\nEnvironmentFile=-/etc/environment\n' > "$CONTAINERD_PROXY_DROPIN"
    run_fn do_precheck
    assert_eq 0 "$RC" "drop-in present -> rc 0"
    assert_contains "containerd proxy drop-in present" "$OUT" "reports drop-in ok"
    stub apt-config <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_precheck_checks_certs_d_and_config_path" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"
    printf '200 OK\n' > "$TMP_DIR/curl-v2-status"
    printf '200' > "$TMP_DIR/curl-manifest-code"
    FAKE_ONLY=1
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 0 "$RC" "precheck with certs.d mirror rc 0"
    assert_contains "docker.io mirror configured in $CONTAINERD_CERTS_DIR/docker.io/hosts.toml" "$OUT" "checks certs.d docker.io mirror"
    sed -i 's#^  config_path = .*#  config_path = ""#' "$CONTAINERD_CONFIG"
    run_fn do_precheck
    assert_eq 1 "$RC" "empty config_path -> rc 1"
    assert_contains "containerd config_path not enabled" "$OUT" "reports config_path disabled"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_precheck_fails_on_missing_dockerio_mirror" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"
    printf '200 OK\n' > "$TMP_DIR/curl-v2-status"
    printf '200' > "$TMP_DIR/curl-manifest-code"
    rm -f "$CONTAINERD_CERTS_DIR/docker.io/hosts.toml"
    FAKE_ONLY=1
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 1 "$RC" "missing docker.io mirror -> rc 1"
    assert_contains "[fail] no docker.io mirror" "$OUT" "missing docker.io mirror is a fail"
    assert_contains "k8s-registry-accelerator" "$OUT" "tells user which card to run"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_precheck_reports_active_cluster_without_fail" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"
    printf '200 OK\n' > "$TMP_DIR/curl-v2-status"
    printf '200' > "$TMP_DIR/curl-manifest-code"
    mkdir -p "$K8S_ETC_DIR"
    printf 'apiVersion: v1\n' > "$K8S_ETC_DIR/admin.conf"
    FAKE_ONLY=1
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 0 "$RC" "active existing cluster is not a fail"
    assert_contains "existing active cluster in" "$OUT" "recognizes reachable existing cluster"
    assert_contains "init already done" "$OUT" "explains init was already done"
    assert_contains "ENVIRONMENT CHECK PASSED" "$OUT" "passes precheck"
    rm -f "$K8S_ETC_DIR/admin.conf"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_precheck_fails_on_stale_cluster_state" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub_precheck_tools
    write_precheck_config
    printf 'registry.k8s.io/pause:3.10.2\n' > "$TMP_DIR/ctr-images"
    printf '200 OK\n' > "$TMP_DIR/curl-v2-status"
    printf '200' > "$TMP_DIR/curl-manifest-code"
    mkdir -p "$K8S_ETC_DIR/manifests"
    : > "$K8S_ETC_DIR/manifests/kube-apiserver.yaml"
    stub kubectl <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    FAKE_ONLY=1
    FAKE_CMDS="$PRECHECK_FAKE_CMDS"
    run_fn do_precheck
    assert_eq 1 "$RC" "stale cluster state -> rc 1"
    assert_contains "previous cluster state found" "$OUT" "reports stale state"
    assert_contains "control plane is unreachable" "$OUT" "says why it is stale"
    assert_contains "run reset -y" "$OUT" "tells user to reset"
    rm -rf "$K8S_ETC_DIR"
    stub_precheck_tools
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_init_refuses_existing_control_plane" {
    local saved_fake_only="$FAKE_ONLY" saved_fake_cmds="$FAKE_CMDS"
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    local etc="$TMP_DIR/init-existing-k8s"
    mkdir -p "$etc"
    : > "$etc/admin.conf"
    FAKE_ONLY=1
    FAKE_CMDS=""
    K8S_ETC_DIR="$etc" run_fn do_init
    assert_eq 1 "$RC" "existing control-plane state: init refused"
    assert_contains "existing control-plane state found" "$ERR" "explains refusal"
    assert_contains "refusing to init" "$ERR" "does not run kubeadm on existing state"
    assert_contains "reset -y" "$ERR" "points at reset only for intentional re-init"
    FAKE_ONLY="$saved_fake_only"
    FAKE_CMDS="$saved_fake_cmds"
}

@test "t_containerd_install_and_config_require_install" {
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    stub containerd <<'EOF'
#!/usr/bin/env bash
echo "containerd github.com/containerd/containerd/v2 v2.1.4 abc"
EOF
    run_fn do_containerd_install
    assert_eq 0 "$RC" "containerd-install rc 0 on >=1.7"
    assert_contains "ready (>= 1.7)" "$OUT" "reports version ok"
    rm -f "$STUB_DIR/containerd"
    run_fn do_containerd_config
    assert_eq 1 "$RC" "runtime fails when containerd absent"
    assert_contains "containerd not found" "$ERR" "tells user to run containerd-install"
    assert_contains "containerd-install" "$ERR" "names the install action"
}

@test "t_prepull_pause_reports_real_pull_error" {
    # 预拉失败的报错不能吞：[warn] 必须带出 ctr 真实报错与依赖链提示。
    # 另一条关键回归：ctr 是独立进程（拉取走客户端自己的环境，不吃 daemon drop-in），
    # 脚本必须从 /etc/environment 现读代理注入 ctr 命令——旧版 do_runtime 有这一步，
    # 0.1 重构一度丢失，GUI 旧会话（apply 前建立）里没有 http_proxy 导致预拉必失败
    printf 'http_proxy="http://puser:secret@192.168.40.198:8888"\nhttps_proxy="http://puser:secret@192.168.40.198:8888"\n' \
        > "$TMP_DIR/environment"
    stub ctr <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-n" ] && [ "$2" = "k8s.io" ]; then
    case "${4:-}" in
        inspect) exit 1 ;;
        pull)    echo "ctr env check: https_proxy=[${https_proxy:-none}]" >&2
                 echo "ctr: failed to resolve: dial tcp 1.2.3.4:443: connect: connection refused" >&2; exit 1 ;;
        tag)     exit 1 ;;
    esac
fi
exit 0
EOF
    ENV_PROXY_FILE="$TMP_DIR/environment" \
        PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10" \
        run_fn prepull_pause_image "registry.k8s.io/pause:3.10.2" \
        "registry.aliyuncs.com/google_containers/pause:3.10.2"
    assert_contains "pause pull via proxy from" "$OUT" "从 /etc/environment 现读代理注入 ctr（不依赖会话快照）"
    assert_contains "https_proxy=[http://puser:secret@192.168.40.198:8888]" "$ERR" "ctr 命令真的注入了代理（引号被剥掉）"
    assert_contains "[warn] pause pre-pull failed" "$ERR" "预拉失败出 warn"
    assert_contains "connection refused" "$ERR" "ctr 真实报错带出来（不再静默吞掉）"
    assert_contains "the pull runs in the ctr client" "$ERR" "提示出网通道是 ctr 客户端"
    assert_eq 1 "$RC" "预拉失败必须返回非零，批量步骤才能判失败"

    # 成功路径：pull 成功 → tag 成功 → [ok]，不出 warn
    stub ctr <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-n" ] && [ "$2" = "k8s.io" ]; then
    case "${4:-}" in
        inspect) exit 1 ;;
        pull)    exit 0 ;;
        tag)     exit 0 ;;
    esac
fi
exit 0
EOF
    ENV_PROXY_FILE="$TMP_DIR/environment" \
        PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10" \
        run_fn prepull_pause_image "registry.k8s.io/pause:3.10.2" \
        "registry.aliyuncs.com/google_containers/pause:3.10.2"
    assert_contains "[ok] pause pre-pulled and tagged: registry.k8s.io/pause:3.10.2" "$OUT" "成功时 [ok] 带 ref"
    assert_eq 0 "$RC" "预拉成功返回 0"
    case "$OUT" in
        *warn*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] 成功路径不应出 warn" >&2
            return 1 ;;
    esac
}

@test "t_prepull_pause_retries_transient_pull_failure" {
    rm -f "$TMP_DIR/ctr-pull-count"
    stub ctr <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-n" ] && [ "$2" = "k8s.io" ]; then
    case "${4:-}" in
        inspect) exit 1 ;;
        pull)
            n=$(cat "$TMP_DIR/ctr-pull-count" 2>/dev/null || echo 0)
            n=$((n + 1))
            echo "$n" > "$TMP_DIR/ctr-pull-count"
            if [ "$n" -lt 2 ]; then
                echo "502 Bad Gateway" >&2
                exit 1
            fi
            exit 0 ;;
        tag) exit 0 ;;
    esac
fi
exit 0
EOF
    ENV_PROXY_FILE="$TMP_DIR/no-environment" \
        PAUSE_IMAGE="registry.aliyuncs.com/google_containers/pause:3.10" \
        run_fn prepull_pause_image "registry.k8s.io/pause:3.10.2" \
        "registry.aliyuncs.com/google_containers/pause:3.10.2"
    assert_eq 0 "$RC" "第二次拉取成功时整体返回 0"
    assert_contains "retrying" "$ERR" "第一次失败后输出重试提示"
    assert_contains "[ok] pause pre-pulled and tagged: registry.k8s.io/pause:3.10.2" "$OUT" "重试成功后正常打标"
    assert_eq 2 "$(cat "$TMP_DIR/ctr-pull-count")" "只重试一次即停止"
}

@test "t_retry_module_modes_and_env" {
    stub flaky <<'EOF'
#!/usr/bin/env bash
n=$(cat "$TMP_DIR/flaky-count" 2>/dev/null || echo 0)
n=$((n + 1))
echo "$n" > "$TMP_DIR/flaky-count"
[ "$n" -ge 3 ]
EOF
    stub sleep <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/sleep.log"
EOF
    rm -f "$TMP_DIR/flaky-count" "$TMP_DIR/sleep.log"
    RETRY_MAX=3 RETRY_MODE=fixed RETRY_INTERVAL=4 run_fn retry_run "flaky" flaky
    assert_eq 0 "$RC" "fixed mode succeeds on 3rd attempt"
    assert_eq 3 "$(cat "$TMP_DIR/flaky-count")" "3 total attempts"
    assert_eq $'4\n4' "$(cat "$TMP_DIR/sleep.log")" "fixed delays are constant 4s"
    assert_contains "retrying in 4s" "$ERR" "logs retry delay"

    rm -f "$TMP_DIR/flaky-count" "$TMP_DIR/sleep.log"
    RETRY_MAX=3 RETRY_MODE=exp RETRY_INTERVAL=1 run_fn retry_run "flaky" flaky
    assert_eq 0 "$RC" "exp mode succeeds on 3rd attempt"
    assert_eq $'1\n2' "$(cat "$TMP_DIR/sleep.log")" "exp delays double"

    rm -f "$TMP_DIR/flaky-count" "$TMP_DIR/sleep.log"
    stub flaky <<'EOF'
#!/usr/bin/env bash
echo x >> "$TMP_DIR/flaky-count"
exit 7
EOF
    RETRY_MAX=2 RETRY_MODE=fixed RETRY_INTERVAL=0 run_fn retry_run "always-fail" flaky
    assert_eq 7 "$RC" "exhausted retries return last exit code"
    assert_eq 2 "$(wc -l < "$TMP_DIR/flaky-count" | tr -d ' ')" "stops after RETRY_MAX attempts"
}

@test "t_mirror_skips_when_sources_already_target" {
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt.log"
exit 0
EOF
    printf 'ID=ubuntu\nNAME="Ubuntu"\nVERSION_ID="24.04"\nVERSION_CODENAME=noble\n' > "$TMP_DIR/os-release"
    mkdir -p "$TMP_DIR/apt/sources.list.d"
    cat > "$TMP_DIR/apt/sources.list.d/ubuntu.sources" <<'EOF'
Types: deb
URIs: https://mirrors.aliyun.com/ubuntu/
Suites: noble noble-updates noble-backports
Components: main restricted universe multiverse

Types: deb
URIs: https://mirrors.aliyun.com/ubuntu/
Suites: noble-security
Components: main restricted universe multiverse
EOF
    OS_RELEASE_FILE="$TMP_DIR/os-release" APT_DIR="$TMP_DIR/apt" run_fn do_mirror 1
    assert_eq 0 "$RC" "already-target mirror exits 0"
    assert_contains "[STATUS] skipped" "$OUT" "emits skipped status marker"
    assert_contains "already use https://mirrors.aliyun.com/ubuntu/" "$OUT" "explains nothing to change"
    if [ -f "$TMP_DIR/apt.log" ]; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] apt-get should not run when already target" >&2
        return 1
    fi
    if compgen -G "$TMP_DIR/apt/sources-backup-*" >/dev/null; then
        echo "  FAIL [$BATS_TEST_DESCRIPTION] no extra backup on skipped run" >&2
        return 1
    fi
}

@test "t_mirror_switch_waits_for_apt_lock_and_rewrites" {
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt.log"
exit 0
EOF
    printf 'ID=ubuntu\nNAME="Ubuntu"\nVERSION_ID="24.04"\nVERSION_CODENAME=noble\n' > "$TMP_DIR/os-release"
    mkdir -p "$TMP_DIR/apt/sources.list.d"
    cat > "$TMP_DIR/apt/sources.list.d/ubuntu.sources" <<'EOF'
Types: deb
URIs: http://archive.ubuntu.com/ubuntu/
Suites: noble
Components: main
EOF
    OS_RELEASE_FILE="$TMP_DIR/os-release" APT_DIR="$TMP_DIR/apt" run_fn do_mirror 1
    assert_eq 0 "$RC" "switch to aliyun exits 0"
    assert_contains "New sources written -> $TMP_DIR/apt/sources.list.d/ubuntu.sources" "$OUT" "rewrites deb822"
    assert_contains "URIs: https://mirrors.aliyun.com/ubuntu/" "$(cat "$TMP_DIR/apt/sources.list.d/ubuntu.sources")" "aliyun URIs written"
    assert_contains "DPkg::Lock::Timeout=600" "$(cat "$TMP_DIR/apt.log")" "apt-get passes the lock timeout option"
    assert_contains "update" "$(cat "$TMP_DIR/apt.log")" "runs apt-get update"
    if compgen -G "$TMP_DIR/apt/sources-backup-*" >/dev/null; then
        :
    else
        echo "  FAIL [$BATS_TEST_DESCRIPTION] backup dir created before rewrite" >&2
        return 1
    fi
}

@test "t_mirror_does_not_skip_with_active_legacy_source" {
    stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF
    stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt.log"
exit 0
EOF
    printf 'ID=ubuntu\nNAME="Ubuntu"\nVERSION_ID="24.04"\nVERSION_CODENAME=noble\n' > "$TMP_DIR/os-release"
    mkdir -p "$TMP_DIR/apt/sources.list.d"
    cat > "$TMP_DIR/apt/sources.list.d/ubuntu.sources" <<'EOF'
Types: deb
URIs: https://mirrors.aliyun.com/ubuntu/
Suites: noble
Components: main
EOF
    printf 'deb http://archive.ubuntu.com/ubuntu noble main\n' > "$TMP_DIR/apt/sources.list"
    OS_RELEASE_FILE="$TMP_DIR/os-release" APT_DIR="$TMP_DIR/apt" run_fn do_mirror 1
    assert_eq 0 "$RC" "legacy active source still triggers rewrite"
    case "$OUT" in
        *"[STATUS] skipped"*)
            echo "  FAIL [$BATS_TEST_DESCRIPTION] must not skip while legacy deb lines are active" >&2
            return 1 ;;
    esac
    assert_contains "Renamed $TMP_DIR/apt/sources.list -> $TMP_DIR/apt/sources.list.disabled" "$OUT" "disables legacy source"
    assert_contains "update" "$(cat "$TMP_DIR/apt.log")" "refreshes apt index after switch"
}


# ---------- CNI bin_dir 镜像：CRI 读 config.toml 的 bin_dir，与 /opt/cni/bin 不是一回事 ----------

# kubernetes-cni 装到 /opt/cni/bin 后，若 config.toml 的 bin_dir 指向别处，要把插件镜像
# 过去（common.sh mirror_cni_to_bin_dir；f2/f3 实测 Fedora bin_dir=/usr/libexec/cni，
# CRI 找不到 flannel，所有非 hostNetwork Pod 卡 ContainerCreating）
@test "t_deb_cni_binaries_mirror_to_cri_bin_dir" {
    export CNI_BIN_DIR="$TMP_DIR/cni-bin"
    export CONTAINERD_CONFIG="$TMP_DIR/containerd-config.toml"
    local cri_bin="$TMP_DIR/cri-cni"
    printf 'bin_dir = "%s"\n' "$cri_bin" > "$CONTAINERD_CONFIG"
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt.log"
# apt_install 会在 install 前带 -o 加固参数：按整行子串匹配，不按位置
case " $* " in
  *" install "*kubernetes-cni*)
    mkdir -p "$CNI_BIN_DIR"
    for p in loopback bridge host-local portmap; do : > "$CNI_BIN_DIR/$p"; done ;;
esac
exit 0
STUBEOF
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
