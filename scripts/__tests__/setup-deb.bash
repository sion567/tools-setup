#!/usr/bin/env bash
# setup-deb.sh 的单元测试：containerd 缺失时自动补齐（K8s 不再要求先装 Docker）。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh setup-deb
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_script setup-deb.sh

# 测试里轮询间隔缩短到 50ms，避免每装一次都等心跳周期
HEARTBEAT_INTERVAL=0.05

# 默认让 command -v 走真实 PATH 查找（桩文件放进 $STUB_DIR 即视为已安装）
FAKE_ONLY=""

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

t_apt_proxy_url_prefers_http_and_avoids_sigpipe() {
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

t_containerd_version_ok_boundaries() {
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

t_ensure_containerd_upgrades_old_version() {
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
    assert_contains "too old for CRI v1" "$OUT" "explains upgrade reason"
    assert_contains "installed containerd.io from docker-ce repo" "$OUT" "reports containerd.io upgrade"
    assert_contains "remove -y containerd runc" "$(cat "$TMP_DIR/apt.log")" "removes conflicting old packages"
    assert_contains "install -y containerd.io" "$(cat "$TMP_DIR/apt.log")" "installs containerd.io"
}

t_ensure_containerd_noop_when_present() {
    reset_containerd_env
    stub_containerd_version 2.1.4
    run_fn ensure_containerd
    assert_eq 0 "$RC" "already-present containerd -> rc 0"
    assert_eq "" "$OUT" "already-present containerd -> no output"
}

t_verify_containerd_cri_uses_crictl() {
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

t_ensure_containerd_installs_from_distro() {
    reset_containerd_env
    stub_apt_get_installs containerd
    run_fn ensure_containerd
    assert_eq 0 "$RC" "distro install rc 0"
    assert_contains "installed containerd from distro repo" "$OUT" "reports distro install"
    assert_contains "install -y containerd" "$(cat "$TMP_DIR/apt.log" 2>/dev/null)" "uses distro package"
    assert_contains "DEBIAN_FRONTEND=noninteractive" "$(cat "$TMP_DIR/apt.log" 2>/dev/null)" "apt runs non-interactively"
    assert_contains "NEEDRESTART_MODE=a" "$(cat "$TMP_DIR/apt.log" 2>/dev/null)" "needrestart does not prompt"
}

t_ensure_containerd_falls_back_to_docker_ce_repo() {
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

t_ensure_containerd_repo_suite_falls_back_to_noble() {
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

t_ensure_containerd_fails_when_both_paths_fail() {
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

t_fix_containerd_v3_mirror_conflict() {
    local cfg="$TMP_DIR/config.toml"
    cat > "$cfg" <<'EOF'
version = 3
[plugins]
  [plugins.'io.containerd.cri.v1.images']
    [plugins.'io.containerd.cri.v1.images'.registry]
      config_path = '/etc/containerd/certs.d:/etc/docker/certs.d'
    [plugins.'io.containerd.cri.v1.images'.image_decryption]
      default = ''
  [plugins.'io.containerd.grpc.v1.cri']
    [plugins.'io.containerd.grpc.v1.cri'.registry]
      config_path = '/etc/containerd/certs.d'
EOF
    run_fn fix_containerd_v3_mirror_conflict "$cfg"
    assert_eq 0 "$RC" "v3 conflict fix rc 0"
    assert_contains 'config_path = ""' "$(cat "$cfg")" "clears images registry config_path"
    assert_contains "config_path = '/etc/containerd/certs.d'" "$(cat "$cfg")" "leaves other registry config_path untouched"
}

t_fix_containerd_v3_mirror_conflict_legacy_noop() {
    local cfg="$TMP_DIR/config-v2.toml"
    cat > "$cfg" <<'EOF'
version = 2
[plugins."io.containerd.grpc.v1.cri".registry.mirrors."registry.k8s.io"]
  endpoint = ["https://registry.aliyuncs.com/google_containers"]
EOF
    local before
    before=$(cat "$cfg")
    run_fn fix_containerd_v3_mirror_conflict "$cfg"
    assert_eq 0 "$RC" "legacy config noop rc 0"
    assert_eq "$before" "$(cat "$cfg")" "legacy config unchanged"
}

t_configure_docker_hub_mirror_picks_reachable() {
    local cfg="$TMP_DIR/docker-mirror.toml"
    : > "$cfg"
    stub curl <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *xuanyuan.me*) printf 000 ;;
    *1ms.run*) printf 401 ;;
    *daocloud.io*) printf 200 ;;
    *) printf 000 ;;
esac
EOF
    DOCKER_HUB_MIRRORS="https://docker.xuanyuan.me https://docker.1ms.run https://docker.m.daocloud.io" \
        run_fn configure_docker_hub_mirror "$cfg" 'io.containerd.cri.v1.images'
    assert_eq 0 "$RC" "docker hub mirror rc 0"
    local body
    body=$(cat "$cfg")
    assert_contains '[plugins."io.containerd.cri.v1.images".registry.mirrors."docker.io"]' "$body" "writes docker.io mirror section"
    assert_contains '"https://docker.1ms.run"' "$body" "includes reachable 401 mirror"
    assert_contains '"https://docker.m.daocloud.io"' "$body" "includes reachable 200 mirror"
    assert_eq 0 "$(grep -c 'xuanyuan.me' "$cfg" || true)" "skips unreachable mirror"
}

t_configure_docker_hub_mirror_none_reachable() {
    local cfg="$TMP_DIR/docker-mirror-none.toml"
    : > "$cfg"
    stub curl <<'EOF'
#!/usr/bin/env bash
printf 000
EOF
    DOCKER_HUB_MIRRORS="https://docker.xuanyuan.me https://docker.1ms.run" \
        run_fn configure_docker_hub_mirror "$cfg" 'io.containerd.grpc.v1.cri'
    assert_eq 0 "$RC" "no reachable mirror -> rc 0"
    assert_contains "no docker.io mirror reachable" "$ERR" "warns about unavailable mirrors"
    assert_eq "" "$(cat "$cfg")" "no mirror section written"
}

finish
