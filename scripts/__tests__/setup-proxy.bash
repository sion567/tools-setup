#!/usr/bin/env bash
# setup-proxy.sh 的单元测试：apply 的家族自适应（deb 写 apt / rhel 写 dnf.conf）、
# 全局环境变量、幂等与既有配置保留。
# 全部走桩 + 临时路径覆盖，不碰系统、不联网。运行: bash scripts/__tests__/run.sh setup-proxy
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_script setup-proxy.sh

need_root() { [ "$(id -u)" -eq 0 ] || die "Must run as root: sudo bash $0 $*"; }

# 路径全部指到临时目录：do_apply 真实写文件，但只写这里
APT_CONF="$TMP_DIR/apt/95proxy"
DNF_CONF="$TMP_DIR/dnf/dnf.conf"
ENV_FILE="$TMP_DIR/environment"
DOCKER_CONF="$TMP_DIR/docker/proxy.conf"
CONTAINERD_CONF="$TMP_DIR/containerd/proxy.conf"
BACKUP_DIR="$TMP_DIR/proxy-backup"

stub_root() {
    stub id <<'EOF'
#!/usr/bin/env bash
echo "0"
EOF
}

t_apply_deb_system_writes_apt_skips_dnf() {
    stub_root
    rm -f "$APT_CONF" "$DNF_CONF" "$ENV_FILE"
    FAKE_CMDS="apt-get" FAKE_ONLY=1 run_fn do_apply
    assert_eq 0 "$RC" "deb 系 apply 成功"
    assert_contains "Acquire::https::Proxy" "$(cat "$APT_CONF")" "写入 apt 代理"
    assert_contains "https_proxy=" "$(cat "$ENV_FILE")" "写入全局环境变量"
    assert_contains 'all_proxy="socks5h://puser:Password123%21@192.168.40.198:1080"' "$(cat "$ENV_FILE")" "写入 all_proxy 指向 SOCKS5"
    assert_contains 'ALL_PROXY="socks5h://' "$(cat "$ENV_FILE")" "写入 ALL_PROXY"
    assert_contains "10.0.0.0/8" "$(cat "$ENV_FILE")" "NO_PROXY 含内网段（防集群流量被代理劫持）"
    assert_contains "not a dnf system" "$OUT" "非 dnf 系跳过 dnf 配置"
    assert_eq "不存在" "$([ -f "$CONTAINERD_CONF" ] && echo 存在 || echo 不存在)" "apply 不预埋 containerd 代理 drop-in"
    assert_eq "不存在" "$([ -f "$DOCKER_CONF" ] && echo 存在 || echo 不存在)" "apply 不预埋 docker 代理 drop-in"
    [ -f "$DNF_CONF" ] && { FAIL=$((FAIL + 1)); echo "  FAIL [$CURRENT] deb 系不应创建 dnf.conf"; } || PASS=$((PASS + 1))
}

t_apply_dnf_system_writes_dnf_skips_apt() {
    stub_root
    rm -f "$APT_CONF" "$DNF_CONF" "$ENV_FILE"
    FAKE_CMDS="dnf" FAKE_ONLY=1 run_fn do_apply
    assert_eq 0 "$RC" "rhel 系 apply 成功"
    assert_contains "proxy=" "$(cat "$DNF_CONF")" "写入 dnf 代理"
    assert_contains "not a deb system" "$OUT" "非 deb 系跳过 apt 配置"
    assert_contains "https_proxy=" "$(cat "$ENV_FILE")" "写入全局环境变量"
    [ -f "$APT_CONF" ] && { FAIL=$((FAIL + 1)); echo "  FAIL [$CURRENT] rhel 系不应创建 apt 配置"; } || PASS=$((PASS + 1))
}

t_apply_dnf_idempotent_and_preserves_main_settings() {
    stub_root
    rm -f "$APT_CONF" "$DNF_CONF" "$ENV_FILE"
    FAKE_CMDS="dnf" FAKE_ONLY=1 run_fn do_apply
    # 既有 [main] 里的非代理配置要保留，旧 proxy= 被替换且只出现一次
    printf '[main]\nkeep=1\nproxy=http://old:1\nbestarch=true\n' > "$DNF_CONF"
    FAKE_CMDS="dnf" FAKE_ONLY=1 run_fn do_apply
    assert_eq 0 "$RC" "重复 apply 成功"
    assert_contains "keep=1" "$(cat "$DNF_CONF")" "保留 dnf.conf 原有配置"
    assert_contains "bestarch=true" "$(cat "$DNF_CONF")" "保留 dnf.conf 原有配置(2)"
    local n
    n=$(grep -c '^[ \t]*proxy[ \t]*=' "$DNF_CONF")
    assert_eq 1 "$n" "proxy= 只有一行（幂等去旧）"
    assert_contains "http://" "$(grep '^[ \t]*proxy[ \t]*=' "$DNF_CONF")" "proxy 指向本脚本代理"
}

t_apply_dnf_conf_absent_creates_main() {
    stub_root
    rm -f "$APT_CONF" "$DNF_CONF" "$ENV_FILE"
    FAKE_CMDS="dnf" FAKE_ONLY=1 run_fn do_apply
    assert_eq 0 "$RC" "dnf.conf 缺失时 apply 成功"
    assert_contains "[main]" "$(cat "$DNF_CONF")" "自动补 [main] 段头"
    assert_contains "proxy=" "$(cat "$DNF_CONF")" "段头后写入 proxy"
}

t_containerd_action_writes_dropin_only_when_installed() {
    stub_root
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub sleep <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    rm -f "$CONTAINERD_CONF"
    FAKE_ONLY=1 run_fn do_containerd
    assert_eq 0 "$RC" "containerd 未装时提示后 rc 0"
    assert_contains "containerd is not installed yet" "$OUT" "提示先装 containerd"
    assert_eq "不存在" "$([ -f "$CONTAINERD_CONF" ] && echo 存在 || echo 不存在)" "未装时不写 drop-in"
    FAKE_CMDS="containerd" FAKE_ONLY=1 run_fn do_containerd
    assert_eq 0 "$RC" "containerd 显式动作 rc 0"
    assert_contains "EnvironmentFile=-/etc/environment" "$(cat "$CONTAINERD_CONF")" "写入 containerd drop-in"
}

t_containerd_action_warns_without_apply() {
    stub_root
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub sleep <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    rm -f "$CONTAINERD_CONF" "$ENV_FILE"
    FAKE_CMDS="containerd" FAKE_ONLY=1 run_fn do_containerd
    assert_eq 0 "$RC" "containerd 动作 rc 0"
    assert_contains "has no proxy config yet" "$OUT" "未跑 apply 时 containerd 也告警（与 docker 动作对称）"
    printf 'http_proxy="http://puser:Password123%%21@proxy:8888"\nhttps_proxy="http://puser:Password123%%21@proxy:8888"\n' > "$ENV_FILE"
    FAKE_CMDS="containerd" FAKE_ONLY=1 run_fn do_containerd
    assert_eq 0 "$RC" "apply 已配时 containerd 动作 rc 0"
    if echo "$OUT" | grep -q 'has no proxy config yet'; then
        assert_eq "无告警" "仍有告警" "apply 已配时 containerd 不告警"
    else
        assert_eq "无告警" "无告警" "apply 已配时 containerd 不告警"
    fi
}

t_main_dispatches_containerd_action() {
    stub_root
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub sleep <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    FAKE_CMDS="containerd" FAKE_ONLY=1 run_fn main containerd
    assert_eq 0 "$RC" "main containerd 动作 rc 0"
    assert_contains "containerd daemon proxy" "$OUT" "main 分派到 do_containerd"
}

t_docker_action_uses_environment_file() {
    stub_root
    stub systemctl <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub sleep <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    stub docker <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    rm -f "$DOCKER_CONF" "$ENV_FILE"
    FAKE_CMDS="docker" FAKE_ONLY=1 run_fn do_docker
    assert_eq 0 "$RC" "docker 动作 rc 0"
    assert_contains "EnvironmentFile=-/etc/environment" "$(cat "$DOCKER_CONF")" "docker drop-in 用 EnvironmentFile 避开 % 展开"
    assert_contains "has no proxy config yet" "$OUT" "未跑 apply 时提示先配 /etc/environment"
    printf 'http_proxy="http://puser:Password123%%21@proxy:8888"\nhttps_proxy="http://puser:Password123%%21@proxy:8888"\n' > "$ENV_FILE"
    FAKE_CMDS="docker" FAKE_ONLY=1 run_fn do_docker
    assert_eq 0 "$RC" "apply 已配时 docker 动作 rc 0"
    if echo "$OUT" | grep -q 'has no proxy config yet'; then
        assert_eq "无告警" "仍有告警" "apply 已配时不告警"
    else
        assert_eq "无告警" "无告警" "apply 已配时不告警"
    fi
}

t_show_masks_docker_proxy_password() {
    mkdir -p "$(dirname "$DOCKER_CONF")"
    cat > "$DOCKER_CONF" <<'EOF'
[Service]
Environment="HTTP_PROXY=http://puser:Password123%21@192.168.40.198:8888"
EOF
    run_fn do_show
    assert_eq 0 "$RC" "show rc 0"
    if echo "$OUT" | grep -q 'Password123'; then
        assert_eq "已脱敏" "明文泄露" "show 应脱敏 Docker drop-in 里的密码"
    else
        assert_eq "已脱敏" "已脱敏" "show 应脱敏 Docker drop-in 里的密码"
    fi
    assert_contains 'puser:***@' "$OUT" "保留用户名并替换密码"
    rm -f "$DOCKER_CONF"
}

finish
