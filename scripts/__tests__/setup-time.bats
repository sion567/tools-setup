#!/usr/bin/env bats
# setup-time.sh 的单元测试：家族判定、配置生成、时区设置、同步等待。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh setup-time（WSL 下需已装 bats）

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-time.sh

BACKUP_DIR="$TMP_DIR/backup"

# need_root 看 id -u
stub id <<'EOF'
#!/usr/bin/env bash
echo 0
EOF

# 按环境变量控制"机器上有什么"
setup_fake_env() {
    FAKE_ONLY=1
    FAKE_CMDS="${FAKE_CMDS:-apt-get systemctl timedatectl chronyc}"
    # timedatectl / chronyc / systemctl 的通用桩
    stub timedatectl <<'EOF'
#!/usr/bin/env bash
case "$1" in
  set-timezone) echo "$2" >> "$TMP_DIR/tz.log" ;;
  show)
    case "$3" in
      *Timezone*)        echo "${TD_TZ:-Asia/Shanghai}" ;;
      *NTPSynchronized*) echo "${TD_SYNCED:-yes}" ;;
      *NTP*)             echo "${TD_NTP:-active}" ;;
    esac ;;
esac
EOF
    stub chronyc <<'EOF'
#!/usr/bin/env bash
case "$*" in
  tracking)
    echo "Stratum         : ${CH_STRATUM:-3}"
    echo "System time     : 0.000000123 seconds fast of NTP time"
    echo "Last offset     : +0.000000123 seconds"
    echo "Leap status     : ${CH_LEAP:-Normal}" ;;
  sources) echo "MS Name/IP address  Stratum Poll Reach" ;;
esac
EOF
    stub systemctl <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/systemctl.log"
exit 0
EOF
}

# ---------- 家族判定 ----------

@test "t_detect_family_by_tools" {
    FAKE_ONLY=1
    for f in "apt-get deb" "dnf rhel" "yum rhel"; do
        FAKE_CMDS=${f%% *}
        run_fn detect_family
        assert_eq "${f##* }" "$OUT" "only ${f%% *} -> ${f##* }"
    done
    # openSUSE 明确拒绝并给指引
    FAKE_CMDS="zypper"
    run_fn detect_family
    assert_eq 1 "$RC" "zypper: refused"
    assert_contains "zypper install chrony" "$ERR" "zypper: tells how to install manually"
    # 什么都不认识
    FAKE_CMDS=""
    run_fn detect_family
    assert_eq 1 "$RC" "no package manager: rc 1"
}

# 配置文件与服务名按家族: deb = /etc/chrony/chrony.conf + chrony，rhel = /etc/chrony.conf + chronyd
@test "t_chrony_paths_per_family" {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn chrony_conf; assert_eq /etc/chrony/chrony.conf "$OUT" "deb conf path"
    run_fn chrony_svc;  assert_eq chrony "$OUT" "deb service name"
    FAKE_CMDS="dnf"
    run_fn chrony_conf; assert_eq /etc/chrony.conf "$OUT" "rhel conf path"
    run_fn chrony_svc;  assert_eq chronyd "$OUT" "rhel service name"
}

# 厂商路径之外的支持: 环境变量覆盖 + 解析 chronyd -f <path>（自编译/非常规布局）
@test "t_chrony_paths_runtime_override_and_daemon_flag" {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    CHRONY_CONF=/tmp/custom-chrony.conf run_fn chrony_conf
    assert_eq /tmp/custom-chrony.conf "$OUT" "CHRONY_CONF overrides family path"
    CHRONY_SVC=custom-chrony run_fn chrony_svc
    assert_eq custom-chrony "$OUT" "CHRONY_SVC overrides family service"

    printf '/usr/sbin/chronyd\0-F\0 1\0-f\0/tmp/chrony/custom.conf\0' > "$TMP_DIR/cmdline"
    run_fn parse_chrony_conf_arg "$TMP_DIR/cmdline"
    assert_eq /tmp/chrony/custom.conf "$OUT" "detect -f <path>"
    assert_eq 0 "$RC" "-f <path>: rc 0"

    printf '/usr/sbin/chronyd\0-f/tmp/chrony/attached.conf\0' > "$TMP_DIR/cmdline2"
    run_fn parse_chrony_conf_arg "$TMP_DIR/cmdline2"
    assert_eq /tmp/chrony/attached.conf "$OUT" "detect -f<path>"

    printf '/usr/sbin/chronyd\0-F\0 1\0' > "$TMP_DIR/cmdline3"
    run_fn parse_chrony_conf_arg "$TMP_DIR/cmdline3"
    assert_eq "" "$OUT" "no -f: empty output"
    assert_eq 1 "$RC" "no -f: nonzero rc"
}

# ---------- 配置生成 ----------

# 服务器列表拆行、iburst 追时、核心指令齐备、原文件头带备份目录
@test "t_write_chrony_conf" {
    local conf="$TMP_DIR/chrony/chrony.conf"
    run_fn write_chrony_conf "$conf" "ntp1.lan,10.0.0.1,ntp2.lan"
    assert_eq 0 "$RC" "exit code"
    local body
    body=$(cat "$conf")
    assert_contains "server ntp1.lan iburst" "$body" "first server"
    assert_contains "server 10.0.0.1 iburst" "$body" "server by IP works too"
    assert_contains "server ntp2.lan iburst" "$body" "last server"
    assert_contains "makestep 1.0 3" "$body" "bounded step: big offsets are not jumped blindly"
    assert_contains "rtcsync" "$body" "keep the RTC in sync"
    assert_contains "driftfile /var/lib/chrony/drift" "$body" "drift file"
    assert_contains "$BACKUP_DIR" "$body" "a comment points at the backup"
    # 权限 644（chrony 以非 root 用户读配置）
    local mode
    mode=$(stat -c %a "$conf" 2>/dev/null)
    assert_eq 644 "$mode" "config is world-readable"

    # 单台内网 NTP: 没有尾逗号之类的垃圾
    run_fn write_chrony_conf "$conf" "ntp1.lan"
    assert_eq "server ntp1.lan iburst" "$(grep '^server' "$conf")" "a single server line"
}

# ---------- 时区 ----------

@test "t_set_timezone" {
    setup_fake_env
    # 时区库不在开发机上: 指到临时目录（只造一个真实存在的时区，Mars/Base 留作不存在的反例）
    mkdir -p "$TMP_DIR/zoneinfo/Asia"
    touch "$TMP_DIR/zoneinfo/Asia/Shanghai"
    ZONEINFO_DIR="$TMP_DIR/zoneinfo" run_fn set_timezone Asia/Shanghai
    assert_eq 0 "$RC" "valid tz"
    assert_contains "Asia/Shanghai" "$(cat "$TMP_DIR/tz.log")" "goes through timedatectl"

    ZONEINFO_DIR="$TMP_DIR/zoneinfo" run_fn set_timezone Mars/Base
    assert_eq 1 "$RC" "unknown tz: rejected"
    assert_contains "unknown timezone" "$ERR" "says why"
}

# ---------- 同步等待 ----------

@test "t_wait_sync" {
    setup_fake_env
    # 已同步（Leap Normal + stratum）: 立即返回
    run_fn wait_sync 5
    assert_eq 0 "$RC" "synchronized: exit code"
    assert_contains "[ok] synchronized (stratum 3)" "$OUT" "says so"

    # 没同步上（Leap Initialise）：等到点也不算失败，但要说清楚还在追
    export CH_LEAP=Initialise
    run_fn wait_sync 1 </dev/null
    assert_eq 0 "$RC" "not yet synced is not a failure"
    assert_contains "[warn] not synchronized yet" "$OUT" "warns"
    assert_contains "setup-time.sh status" "$OUT" "points at how to check"
    unset CH_LEAP
}

# ---------- 装包 ----------

@test "t_install_chrony_picks_the_package_manager" {
    setup_fake_env
    stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/apt.log"
exit 0
EOF
# 限制 command -v 只看 FAKE_CMDS，供被测脚本读取
# shellcheck disable=SC2034
    FAKE_ONLY=1
    FAKE_CMDS="apt-get systemctl timedatectl chronyc"
    run_fn install_chrony
    assert_eq 0 "$RC" "exit code"
    assert_contains "install -y chrony" "$(cat "$TMP_DIR/apt.log")" "apt-get install chrony"

    stub dnf <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/dnf.log"
exit 0
EOF
    FAKE_CMDS="dnf systemctl timedatectl chronyc"
    run_fn install_chrony
    assert_contains "install -y chrony" "$(cat "$TMP_DIR/dnf.log")" "dnf install chrony"
}

# deb 索引为空/过期（新装机常态）: install 先失败（no installation candidate, exit 100），
# 必须 apt-get update 后重试一次，而不是把 100 直接抛给用户
@test "t_install_chrony_deb_updates_index_and_retries" {
    setup_fake_env
    stub apt-get <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" update "*)  echo update >> "$TMP_DIR/apt.log"; touch "$TMP_DIR/updated"; exit 0 ;;
  *" install "*) echo install >> "$TMP_DIR/apt.log"
                 [ -f "$TMP_DIR/updated" ] || { echo "E: Package 'chrony' has no installation candidate" >&2; exit 100; } ;;
  *) echo "unexpected: $*" >&2; exit 99 ;;
esac
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get systemctl timedatectl chronyc"
    run_fn install_chrony
    assert_eq 0 "$RC" "exit code after refresh+retry"
    assert_eq "install update install " "$(tr '\n' ' ' < "$TMP_DIR/apt.log")" "install, then apt-get update, then retry"
}

# update 之后仍装不上（源里确实没有 chrony）: 报错并给手工指引，不能静默
@test "t_install_chrony_deb_reports_when_even_update_does_not_help" {
    setup_fake_env
    stub apt-get <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" update "*)  exit 0 ;;
  *" install "*) echo "E: Package 'chrony' has no installation candidate" >&2; exit 100 ;;
esac
exit 99
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get systemctl timedatectl chronyc"
    run_fn install_chrony
    assert_eq 1 "$RC" "dies when install fails even after update"
    assert_contains "install chrony manually" "$ERR" "tells the operator how to get unstuck"
    assert_contains "apt-get update" "$ERR" "mentions the refresh attempt"
}

# apt-get update 本身失败（锁被占/网络不通）: 带上原因报错，不去重试注定失败的 install
@test "t_install_chrony_deb_dies_when_update_fails" {
    setup_fake_env
    stub apt-get <<'EOF'
#!/usr/bin/env bash
case " $* " in
  *" install "*) echo "E: Package 'chrony' has no installation candidate" >&2; exit 100 ;;
  *" update "*)  echo "E: Could not get lock /var/lib/dpkg/lock-frontend" >&2; exit 100 ;;
esac
exit 99
EOF
# 限制 command -v 只看 FAKE_CMDS，供被测脚本读取
# shellcheck disable=SC2034
    FAKE_ONLY=1
    FAKE_CMDS="apt-get systemctl timedatectl chronyc"
    run_fn install_chrony
    assert_eq 1 "$RC" "dies when apt-get update fails"
    assert_contains "apt-get update failed" "$ERR" "says the refresh itself failed"
    assert_contains "lock" "$ERR" "hints at the usual cause"
}

# ---------- status（只读） ----------

@test "t_status_is_readable_and_quiet" {
    setup_fake_env
    run_fn do_status
    assert_eq 0 "$RC" "exit code"
    assert_contains "timezone : Asia/Shanghai" "$OUT" "timezone line"
    assert_contains "synced   : yes" "$OUT" "synced line"
    assert_contains "Stratum" "$OUT" "chronyc tracking details"
}

# ---------- 主流程 ----------

# apply 的参数解析: -z/-S/-y；未知参数拒绝
@test "t_apply_parses_flags" {
    local body
    body=$(declare -f do_apply)
    assert_contains 'getopts ":z:S:yh"' "$body" "getopts covers z/S/y/h"
    assert_contains 'DEFAULT_TZ' "$(declare -f do_apply) $(grep -n 'DEFAULT_TZ=' "$SCRIPTS_DIR/setup-time.sh" | head -1 | cut -d: -f2-)" \
        "a default timezone exists"
    # 缺 -y 的非交互调用必须拒绝，不能默默改时间
    assert_contains 'pass -y' "$body" "non-interactive without -y is refused"
}

# 重跑本步骤时必须 restart（enable --now 对已 active 的服务不加载新配置）
@test "t_apply_restarts_service_to_load_config" {
    local body
    body=$(declare -f do_apply)
    assert_contains 'systemctl restart "$svc"' "$body" "restarts service so new chrony.conf is loaded"
    assert_contains 'systemctl enable "$svc"' "$body" "still enables the service"
}

# 只读动作不需要 root（巡检/排查用）
@test "t_status_needs_no_root" {
    local body
    body=$(declare -f do_status)
    assert_eq 0 "$(printf '%s\n' "$body" | grep -c need_root)" "status: no root required"
    assert_contains "chronyc" "$(declare -f do_status)" "status: reports chronyc tracking"
}
