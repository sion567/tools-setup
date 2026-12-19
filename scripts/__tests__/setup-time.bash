#!/usr/bin/env bash
# setup-time.sh 的单元测试：家族判定、配置生成、时区设置、同步等待。全部走桩，
# 不碰系统、不联网。运行: bash scripts/__tests__/run.sh setup-time
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
load_script setup-time.sh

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

t_detect_family_by_tools() {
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
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# 配置文件与服务名按家族: deb = /etc/chrony/chrony.conf + chrony，rhel = /etc/chrony.conf + chronyd
t_chrony_paths_per_family() {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn chrony_conf; assert_eq /etc/chrony/chrony.conf "$OUT" "deb conf path"
    run_fn chrony_svc;  assert_eq chrony "$OUT" "deb service name"
    FAKE_CMDS="dnf"
    run_fn chrony_conf; assert_eq /etc/chrony.conf "$OUT" "rhel conf path"
    run_fn chrony_svc;  assert_eq chronyd "$OUT" "rhel service name"
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# ---------- 配置生成 ----------

# 服务器列表拆行、iburst 追时、核心指令齐备、原文件头带备份目录
t_write_chrony_conf() {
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

t_set_timezone() {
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
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# ---------- 同步等待 ----------

t_wait_sync() {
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
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# ---------- 装包 ----------

t_install_chrony_picks_the_package_manager() {
    setup_fake_env
    stub apt-get <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/apt.log"
exit 0
EOF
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
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# ---------- status（只读） ----------

t_status_is_readable_and_quiet() {
    setup_fake_env
    run_fn do_status
    assert_eq 0 "$RC" "exit code"
    assert_contains "timezone : Asia/Shanghai" "$OUT" "timezone line"
    assert_contains "synced   : yes" "$OUT" "synced line"
    assert_contains "Stratum" "$OUT" "chronyc tracking details"
    FAKE_ONLY=""
    FAKE_CMDS=""
}

# ---------- 主流程 ----------

# apply 的参数解析: -z/-S/-y；未知参数拒绝
t_apply_parses_flags() {
    local body
    body=$(declare -f do_apply)
    assert_contains 'getopts ":z:S:yh"' "$body" "getopts covers z/S/y/h"
    assert_contains 'DEFAULT_TZ' "$(declare -f do_apply) $(grep -n 'DEFAULT_TZ=' "$SCRIPTS_DIR/setup-time.sh" | head -1 | cut -d: -f2-)" \
        "a default timezone exists"
    # 缺 -y 的非交互调用必须拒绝，不能默默改时间
    assert_contains 'pass -y' "$body" "non-interactive without -y is refused"
}

# 只读动作不需要 root（巡检/排查用）
t_status_needs_no_root() {
    local body
    body=$(declare -f do_status)
    assert_eq 0 "$(printf '%s\n' "$body" | grep -c need_root)" "status: no root required"
    assert_contains "chronyc" "$(declare -f do_status)" "status: reports chronyc tracking"
}

finish
