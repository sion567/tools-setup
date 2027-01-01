#!/usr/bin/env bats
# setup-security.sh 的单元测试：口令基线 / SSH 防锁死 / 公钥增删 / break-glass / 防火墙 / auditd / logship / 只读体检。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh security（WSL 下需已装 bats）
# 防锁死红线是本套件的重点：sshd -t 失败必须回滚全部改动（还原备份 + 删新建文件）。

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script setup-security.sh

# ---- 路径全部指到 $TMP_DIR（run_fn 是当前 shell 的子 shell，非导出变量直接可见；桩是独立进程，靠导出的 TMP_DIR）----
SSHD_MAIN="$TMP_DIR/ssh/sshd_config"
SSHD_CONF_DIR="$TMP_DIR/ssh/sshd_config.d"
# 以下变量只被被测函数（run_fn 子 shell）读取，shellcheck 静态不可见
# shellcheck disable=SC2034
SSHD_BIN="$STUB_DIR/sshd"
PWQUALITY_CONF="$TMP_DIR/security/pwquality.conf"
# shellcheck disable=SC2034
LOGIN_DEFS="$TMP_DIR/login.defs"
# shellcheck disable=SC2034
FAILLOCK_CONF="$TMP_DIR/security/faillock.conf"
# shellcheck disable=SC2034
OPASSWD_FILE="$TMP_DIR/security/opasswd"
PAM_DIR="$TMP_DIR/pam.d"
# shellcheck disable=SC2034
PAM_CONFIGS_DIR="$TMP_DIR/pam-configs"
# shellcheck disable=SC2034
AUDIT_RULES="$TMP_DIR/audit/rules"
# shellcheck disable=SC2034
RSYSLOG_CONF="$TMP_DIR/rsyslog.d/50-setup-security.conf"
PASSWD_FILE="$TMP_DIR/passwd"
# shellcheck disable=SC2034
SUDOERS_FILE="$TMP_DIR/sudoers"
SUDOERS_D="$TMP_DIR/sudoers.d"
SWEEP_ROOT="$TMP_DIR/sweep"
# shellcheck disable=SC2034
SEC_AUTH_LOGS="$TMP_DIR/fake-secure"
# shellcheck disable=SC2034
SEC_HOME_ALLOW="^$TMP_DIR/home/"
# 覆盖脚本顶层的 BACKUP_DIR（/var/backups 不可写）
BACKUP_DIR="$TMP_DIR/backups/run"
# pam-auth-update / authselect 桩是独立进程，要往 $PAM_DIR 里写——必须导出
export PAM_DIR

# need_root 看 id -u；chown 测试里是非 root（真 chown 改 uid 会 EPERM），一律桩掉只留日志。
# id 桩对 `id breakglass` 返回失败，让 useradd 分支可达
stub id <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "breakglass" ]; then exit 1; fi
echo 0
EOF
stub chown <<'EOF'
#!/usr/bin/env bash
echo "chown $*" >> "$TMP_DIR/chown.log"
exit 0
EOF
stub systemctl <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/systemctl.log"
exit 0
EOF
stub groupadd <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/groupadd.log"
exit 0
EOF
stub useradd <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/useradd.log"
exit 0
EOF
stub chage <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$TMP_DIR/chage.log"
exit 0
EOF
stub chpasswd <<'EOF'
#!/usr/bin/env bash
echo "chpasswd" >> "$TMP_DIR/chpasswd.log"
exit 0
EOF
stub ssh-keygen <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-lf" ]; then
    printf '256 SHA256:deadbeef alice-laptop (ED25519)\n'
    exit 0
fi
exit 0
EOF
# getent 桩：家目录指向 $TMP_DIR（运行时展开；lib.sh 已导出）
stub getent <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "passwd alice") echo "alice:x:1001:1001::$TMP_DIR/home/alice:/bin/bash" ;;
    "passwd bob")   echo "bob:x:1002:1002::$TMP_DIR/home/bob:/bin/bash" ;;
esac
exit 2
EOF

# 基础夹具：sshd 主配置（带 Include）+ passwd（alice 家目录真实存在、svc 是服务账号）
mk_base_fixture() {
    mkdir -p "$SSHD_CONF_DIR" "$PAM_DIR" "$PAM_CONFIGS_DIR" "$SUDOERS_D" "$SWEEP_ROOT" \
             "$TMP_DIR/security" "$TMP_DIR/audit" "$TMP_DIR/home/alice/.ssh" "$TMP_DIR/home/bob"
    {
        echo "Include $SSHD_CONF_DIR/*.conf"
        echo "Port 22"
    } > "$SSHD_MAIN"
    {
        echo "alice:x:1001:1001::$TMP_DIR/home/alice:/bin/bash"
        echo "svc:x:1003:1003::/var/empty:/sbin/nologin"
    } > "$PASSWD_FILE"
}

# ---------- 家族判定 / 基础件 ----------

@test "t_detect_family_by_tools" {
    FAKE_ONLY=1
    for f in "apt-get deb" "dnf rhel" "yum rhel"; do
        FAKE_CMDS=${f%% *}
        run_fn detect_family
        assert_eq "${f##* }" "$OUT" "only ${f%% *} -> ${f##* }"
    done
    FAKE_CMDS="zypper"
    run_fn detect_family
    assert_eq 1 "$RC" "zypper: refused"
    FAKE_CMDS=""
    run_fn detect_family
    assert_eq 1 "$RC" "no package manager: rc 1"
}

@test "t_ssh_service_name_per_family_and_override" {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn ssh_service
    assert_eq ssh "$OUT" "deb: service ssh"
    FAKE_CMDS="dnf"
    run_fn ssh_service
    assert_eq sshd "$OUT" "rhel: service sshd"
    SSHD_SERVICE=sshd-socket run_fn ssh_service
    assert_eq sshd-socket "$OUT" "env override wins"
}

@test "t_home_of_and_local_home_entries" {
    mk_base_fixture
    run_fn home_of alice
    assert_eq "$TMP_DIR/home/alice" "$OUT" "home via getent"
    run_fn home_of nobody
    assert_eq 1 "$RC" "unknown user: rc 1"
    run_fn local_home_entries
    assert_eq "alice $TMP_DIR/home/alice" "$OUT" "svc account with /var/empty home is filtered out"
}

@test "t_apply_managed_block_replaces_appends_creates" {
    local f="$TMP_DIR/conf"
    printf 'minlen = 12\n' | run_fn apply_managed_block "$f"
    assert_eq 0 "$RC" "create fresh"
    assert_contains "$BLOCK_BEGIN" "$(cat "$f")" "begin marker"
    assert_contains "minlen = 12" "$(cat "$f")" "content"
    printf 'keep-me\n' > "$f"
    printf 'minlen = 12\n' | run_fn apply_managed_block "$f"
    printf 'minlen = 16\n' | run_fn apply_managed_block "$f"
    local body
    body=$(cat "$f")
    assert_contains "keep-me" "$body" "non-managed content survives"
    assert_contains "minlen = 16" "$body" "block replaced"
    assert_grep_count "^minlen" "$f" 1 "old block is gone (no stacking)"
}

@test "t_backup_then_restore_roundtrip" {
    # 注意：run_fn 是子 shell，backup_file 记的 BACKUP_MANIFEST 不会带出来——
    # 备份/修改/还原必须在同一次调用里走完（与脚本里 do_ssh 的真实用法一致）
    roundtrip_restore() {
        backup_file "$1"
        printf 'changed\n' > "$1"
        restore_backups
    }
    local f="$TMP_DIR/data.conf"
    printf 'original\n' > "$f"
    run_fn roundtrip_restore "$f"
    assert_eq 0 "$RC" "exit code"
    assert_contains "data.conf" "$(ls "$BACKUP_DIR")" "backup copy exists"
    assert_eq "original" "$(cat "$f")" "restored from backup"
    # 新建文件没有备份可还原：回滚 = 删除
    track_and_restore() {
        track_created "$1"
        printf 'x\n' > "$1"
        restore_backups
    }
    local fresh="$TMP_DIR/fresh.conf"
    run_fn track_and_restore "$fresh"
    assert_fails "created file removed by rollback" test -e "$fresh"
}

# ---------- password ----------

# deb 正门：pam-auth-update 桩按脚本投递的 profile 装配 common-*；验证失败必须 die 而不是硬闯
@test "t_write_pam_profiles_deb_verifies_after_update" {
    mkdir -p "$PAM_DIR" "$PAM_CONFIGS_DIR"
    printf 'auth required pam_unix.so\n' > "$PAM_DIR/common-auth"
    printf 'password required pam_unix.so\n' > "$PAM_DIR/common-password"
    stub pam-auth-update <<'EOF'
#!/usr/bin/env bash
echo "auth ... pam_faillock.so preauth" >> "$PAM_DIR/common-auth"
echo "password ... pam_pwhistory.so" >> "$PAM_DIR/common-password"
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get pam-auth-update"
    run_fn write_pam_profiles_deb
    assert_eq 0 "$RC" "exit code"
    assert_contains "Priority: 512" "$(cat "$PAM_CONFIGS_DIR/setup-security-pwhistory")" \
        "pwhistory profile sits between pwquality(1024) and unix(256)"
    assert_contains "Priority: 0" "$(cat "$PAM_CONFIGS_DIR/setup-security-faillock")" "faillock profile priority"
    assert_contains "pam_faillock.so preauth" "$(cat "$PAM_DIR/common-auth")" "faillock wired"

    # 装配后栈里没有 faillock：报错并给指引，不静默
    printf 'auth required pam_unix.so\n' > "$PAM_DIR/common-auth"
    printf 'password required pam_unix.so\n' > "$PAM_DIR/common-password"
    stub pam-auth-update <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    run_fn write_pam_profiles_deb
    assert_eq 1 "$RC" "verify failure: dies"
    assert_contains "pam-auth-update" "$ERR" "points at the interactive fix"
}

@test "t_password_writes_full_baseline_idempotently" {
    mk_base_fixture
    printf 'auth required pam_unix.so\n' > "$PAM_DIR/common-auth"
    printf 'password required pam_unix.so\n' > "$PAM_DIR/common-password"
    stub pam-auth-update <<'EOF'
#!/usr/bin/env bash
echo "pam_faillock.so preauth" >> "$PAM_DIR/common-auth"
echo "pam_pwhistory.so use_authtok" >> "$PAM_DIR/common-password"
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get pam-auth-update"
    run_fn do_password -y
    assert_eq 0 "$RC" "exit code"
    local body
    body=$(cat "$PWQUALITY_CONF")
    assert_contains "minlen = 12" "$body" "pwquality minlen"
    assert_contains "dictcheck = 1" "$body" "dict check"
    assert_contains "PASS_MAX_DAYS 90" "$(cat "$LOGIN_DEFS")" "aging"
    assert_contains "PASS_MIN_DAYS 7" "$(cat "$LOGIN_DEFS")" "min days"
    assert_contains "deny = 5" "$(cat "$FAILLOCK_CONF")" "faillock deny"
    assert_eq "600" "$(stat -c %a "$OPASSWD_FILE")" "opasswd is 600 root"
    assert_contains "pam_pwhistory.so" "$(cat "$PAM_DIR/common-password")" "history wired"
    # 幂等：重跑不叠加（受管块整段替换 + login.defs 就地替换）
    run_fn do_password -y
    assert_eq 0 "$RC" "second run exit code"
    assert_grep_count "^minlen = 12" "$PWQUALITY_CONF" 1 "no stacking on re-run"
    assert_grep_count "^PASS_MAX_DAYS" "$LOGIN_DEFS" 1 "login.defs key not duplicated"
    # 覆盖参数：-l 14
    run_fn do_password -l 14 -y
    assert_contains "minlen = 14" "$(cat "$PWQUALITY_CONF")" "custom minlen"
}

@test "t_password_rejects_bad_minlen_and_rhel_without_authselect" {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_password -l abc -y
    assert_eq 1 "$RC" "-l expects a number"
    assert_contains "expects a number" "$ERR" "says why"
    # rhel 但没有 authselect：明确拒绝，不手改栈文件
    mk_base_fixture
    FAKE_CMDS="dnf"
    run_fn do_password -y
    assert_eq 1 "$RC" "rhel without authselect: refused"
    assert_contains "authselect" "$ERR" "tells what to do"
}

@test "t_password_rhel_path_uses_authselect_and_inserts_pwhistory_before_unix" {
    mk_base_fixture
    printf 'auth required pam_unix.so\npassword sufficient pam_unix.so\n' > "$PAM_DIR/system-auth"
    stub authselect <<'EOF'
#!/usr/bin/env bash
case "$1" in
    current) exit 0 ;;
    enable-feature) echo "pam_faillock.so" >> "$PAM_DIR/system-auth"; exit 0 ;;
    apply-changes) exit 0 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="dnf authselect"
    run_fn do_password -y
    assert_eq 0 "$RC" "exit code"
    local body ph pwu
    body=$(cat "$PAM_DIR/system-auth")
    assert_contains "pam_faillock.so" "$body" "faillock feature applied"
    assert_contains "pam_pwhistory.so" "$body" "pwhistory inserted"
    # pwhistory 必须插在 pam_unix 落库之前（sufficient 成功即短路，追加到末尾会被跳过）
    ph=$(awk '/pam_pwhistory/{print NR; exit}' "$PAM_DIR/system-auth")
    pwu=$(awk '!/pam_pwhistory/ && /^password/ && /pam_unix/{print NR; exit}' "$PAM_DIR/system-auth")
    if [ "${ph:-0}" -lt "${pwu:-99999}" ]; then
        :
    else
        echo "  FAIL [t_password_rhel] pwhistory must precede pam_unix (ph=$ph pwu=$pwu)" >&2
        return 1
    fi
}

# ---------- ssh（防锁死红线） ----------

# sshd 桩：-t 看控制文件 / 计数器；-T 出有效值
stub_sshd_t() { # $1=ok|fail|failonce（failonce=第一次失败、第二次成功，测换旧参数名重试）
    case $1 in
        ok)      stub sshd <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-t" ]; then [ -f "$TMP_DIR/sshd-ok" ] && exit 0 || { echo "/etc/ssh/sshd_config: syntax error" >&2; exit 1; }; fi
exit 0
EOF
;;
        fail)    stub sshd <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-t" ]; then echo "/etc/ssh/sshd_config: syntax error" >&2; exit 1; fi
exit 0
EOF
;;
        failonce) stub sshd <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-t" ]; then
    n=$(cat "$TMP_DIR/sshd-calls" 2>/dev/null || echo 0)
    n=$((n + 1)); echo "$n" > "$TMP_DIR/sshd-calls"
    if [ "$n" -ge 2 ]; then exit 0; fi
    echo "Bad configuration: KbdInteractiveAuthentication" >&2; exit 1
fi
exit 0
EOF
;;
    esac
}

@test "t_build_ssh_hardening_conf_content" {
    run_fn build_ssh_hardening_conf "" 0
    local body="$OUT"
    assert_contains "PermitRootLogin no" "$body" "root login off"
    assert_contains "KbdInteractiveAuthentication no" "$body" "kbd interactive off"
    assert_contains "LogLevel VERBOSE" "$body" "verbose for key fingerprints"
    assert_contains "UsePAM yes" "$body" "pam policies apply"
    assert_not_contains "PasswordAuthentication" "$body" "password line only with --disable-password"
    assert_not_contains "AllowGroups" "$body" "allowgroups only with -g"
    run_fn build_ssh_hardening_conf sshusers 1
    assert_contains "PasswordAuthentication no" "$OUT" "close password when asked"
    assert_contains "AllowGroups sshusers" "$OUT" "group whitelist"
}

@test "t_ssh_flow_writes_dropin_creates_group_and_reloads" {
    mk_base_fixture
    touch "$TMP_DIR/sshd-ok"
    stub_sshd_t ok
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_ssh -g sshusers -y
    assert_eq 0 "$RC" "exit code"
    local dropin="$SSHD_CONF_DIR/40-setup-security.conf"
    assert_contains "PermitRootLogin no" "$(cat "$dropin")" "drop-in written"
    assert_contains "AllowGroups sshusers" "$(cat "$dropin")" "group whitelist"
    # groupadd 桩只记参数：先建组是硬前置（组不存在 sshd -t 不报错但运行期全拒）
    assert_contains "-f sshusers" "$(cat "$TMP_DIR/groupadd.log")" "group created BEFORE sshd sees the config"
    assert_contains "reload ssh" "$(cat "$TMP_DIR/systemctl.log")" "reload (not restart)"
    assert_not_contains "restart" "$(cat "$TMP_DIR/systemctl.log")" "never restarts sshd"

    # 已存在的 drop-in 不覆盖（--force 才覆盖）
    printf '# manual\n' > "$dropin"
    run_fn do_ssh -g sshusers -y
    assert_eq 0 "$RC" "rerun exit code"
    assert_contains "# manual" "$(cat "$dropin")" "existing drop-in kept without --force"
    run_fn do_ssh -g sshusers -y --force
    assert_not_contains "# manual" "$(cat "$dropin")" "--force overwrites"
}

# 防锁死核心：sshd -t 失败 -> 换旧参数名重试 -> 成功后配置里是新名字
@test "t_ssh_validate_failure_swaps_legacy_name_then_succeeds" {
    mk_base_fixture
    stub_sshd_t failonce
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_ssh -y
    assert_eq 0 "$RC" "second validation attempt passes"
    local dropin="$SSHD_CONF_DIR/40-setup-security.conf"
    assert_contains "ChallengeResponseAuthentication no" "$(cat "$dropin")" "rewritten with the legacy name"
    assert_not_contains "KbdInteractiveAuthentication" "$(cat "$dropin")" "new name removed"
    assert_contains "reload ssh" "$(cat "$TMP_DIR/systemctl.log")" "reloaded after swap"
}

@test "t_ssh_validate_total_failure_rolls_everything_back" {
    mk_base_fixture
    stub_sshd_t fail
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_ssh -y
    assert_eq 1 "$RC" "dies when sshd -t never passes"
    assert_fails "drop-in removed by rollback" test -e "$SSHD_CONF_DIR/40-setup-security.conf"
    assert_contains "restored" "$ERR" "says the rollback happened"
    assert_grep_count "reload" "$TMP_DIR/systemctl.log" 0 "never reloads a config that failed validation"
}

@test "t_ssh_rejects_missing_config_and_bad_option" {
    run_fn do_ssh -y
    assert_eq 1 "$RC" "missing sshd_config: refused"
    assert_contains "missing" "$ERR" "says what is missing"
    mk_base_fixture
    run_fn do_ssh --bogus
    assert_eq 1 "$RC" "unknown option: refused"
}

@test "t_ensure_sshd_include_appends_only_once" {
    mkdir -p "$SSHD_CONF_DIR"
    printf 'Port 22\n' > "$SSHD_MAIN"      # 没有 Include 行
    run_fn ensure_sshd_include
    assert_eq 0 "$RC" "exit code"
    assert_contains "Include $SSHD_CONF_DIR/*.conf" "$(cat "$SSHD_MAIN")" "include added"
    assert_eq 1 "$(grep -c '^Include' "$SSHD_MAIN")" "added at top, once"
    run_fn ensure_sshd_include
    assert_eq 1 "$(grep -c '^Include' "$SSHD_MAIN")" "idempotent"
}

# ---------- keys ----------

@test "t_keys_add_appends_annotated_line_idempotently" {
    mk_base_fixture
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_keys_add -u alice -c ops-alice-laptop -y <<'SECRET'
__SECRET__pubkey=ssh-ed25519 AAAA111 alice-laptop
SECRET
    assert_eq 0 "$RC" "exit code"
    local ak="$TMP_DIR/home/alice/.ssh/authorized_keys"
    local body
    body=$(cat "$ak")
    assert_contains "# owner: ops-alice-laptop" "$body" "owner comment line"
    assert_contains "ssh-ed25519 AAAA111 alice-laptop" "$body" "key line"
    assert_eq "700" "$(stat -c %a "$TMP_DIR/home/alice/.ssh")" "dir 700"
    assert_eq "600" "$(stat -c %a "$ak")" "file 600"
    assert_contains "SHA256:deadbeef alice-laptop" "$OUT" "fingerprint echoed for the ledger"
    # 幂等：同一把钥匙再投一次 = skipped，不重复
    run_fn do_keys_add -u alice -c ops-alice-laptop -y <<'SECRET'
__SECRET__pubkey=ssh-ed25519 AAAA111 alice-laptop
SECRET
    assert_eq 0 "$RC" "second run exit code"
    assert_grep_count "AAAA111" "$ak" 1 "no duplicate key line"
}

@test "t_keys_add_rejects_garbage_and_missing_stdin_secret" {
    mk_base_fixture
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    # 值不是公钥：明确 die，不静默 ok
    run_fn do_keys_add -u alice -y <<'SECRET'
__SECRET__pubkey=not-a-key-line
SECRET
    assert_eq 1 "$RC" "garbage key value: dies"
    assert_contains "no usable public key" "$ERR" "says what arrived was rejected"
    assert_fails "nothing written" test -e "$TMP_DIR/home/alice/.ssh/authorized_keys"
    # stdin 上没有 __SECRET__pubkey= 行（sudo 密码等噪声不算）
    run_fn do_keys_add -u alice -y </dev/null
    assert_eq 1 "$RC" "empty stdin: dies"
    assert_contains "pubkey" "$ERR" "points at the stdin protocol"
    run_fn do_keys_add -y </dev/null
    assert_eq 1 "$RC" "-u is required"
}

@test "t_keys_revoke_removes_only_matching_lines_and_keeps_backup" {
    mk_base_fixture
    local ak="$TMP_DIR/home/alice/.ssh/authorized_keys"
    {
        echo "# owner: ops-zhangsan-laptop added: 2026-01-01"
        echo "ssh-ed25519 AAAA1 zhangsan-laptop"
        echo "# owner: ops-lisi added: 2026-02-01"
        echo "ssh-ed25519 AAAA2 lisi-workstation"
    } > "$ak"
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_keys_revoke zhangsan-laptop -y
    assert_eq 0 "$RC" "exit code"
    local body
    body=$(cat "$ak")
    assert_not_contains "zhangsan" "$body" "zhangsan comment+key both gone"
    assert_contains "lisi-workstation" "$body" "other keys untouched"
    assert_contains "removed 2 line" "$OUT" "reports the count"
    # 备份留档可核对（revoke 前的原文：注释行 + 密钥行都在）
    local bak="" f2
    for f2 in "$BACKUP_DIR"/*authorized_keys*; do
        [ -e "$f2" ] || continue
        bak="$f2"
        break
    done
    assert_grep_count "zhangsan" "$bak" 2 "backup kept for diff review"
    # 注入面：标识过字符白名单
    run_fn do_keys_revoke 'x/d;s/evil/' -y
    assert_eq 1 "$RC" "invalid identifier refused"
    assert_contains "invalid identifier" "$ERR" "whitelist message"
    # 无匹配：明确提示（log_warn 走 stderr），不新建备份
    run_fn do_keys_revoke nosuchkey -y
    assert_eq 0 "$RC" "no match is not a failure"
    assert_contains "check the identifier" "$ERR" "hints at the ledger"
}

# ---------- breakglass ----------

@test "t_breakglass_full_flow_writes_match_block_and_captures_password" {
    mk_base_fixture
    touch "$TMP_DIR/sshd-ok"
    stub_sshd_t ok
    # gen_random_password 走 openssl rand -hex 128：桩给确定性 hex 字节流
    stub openssl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "rand" ]; then
    h=""; for i in $(seq 20); do h="${h}0123456789abcdef"; done
    printf '%s\n' "$h"; exit 0
fi
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get openssl"
    run_fn do_breakglass -a 10.0.9.0/24,192.168.122.1 -y
    assert_eq 0 "$RC" "exit code"
    local dropin="$SSHD_CONF_DIR/50-breakglass.conf"
    local body
    body=$(cat "$dropin")
    assert_contains "Match Address 10.0.9.0/24,192.168.122.1" "$body" "OOB networks in Match"
    assert_contains "PasswordAuthentication yes" "$body" "password only inside the Match"
    assert_contains "Match all" "$body" "global block closes password"
    assert_contains "-m -s /bin/bash breakglass" "$(cat "$TMP_DIR/useradd.log")" "account created"
    assert_contains "-M 90" "$(cat "$TMP_DIR/chage.log")" "90-day rotation wired"
    assert_contains "chpasswd" "$(cat "$TMP_DIR/chpasswd.log")" "password set"
    # GUI 按 capture_vm_pass 通道捕获 `login pass :` 行（kvm-install 同格式）
    local pwline pw
    pwline=$(printf '%s\n' "$OUT" | grep -m1 'login pass :')
    assert_contains "login pass :" "$pwline" "password on the capture line"
    pw="${pwline##*login pass : }"      # 行首有缩进：从最右的标记处截取
    assert_eq 20 "${#pw}" "generated password is 20 chars"
    if printf '%s' "$pw" | grep -qE '^[A-Za-z0-9!@%^*_+=.-]{20}$' \
        && printf '%s' "$pw" | grep -qE '[a-z]' && printf '%s' "$pw" | grep -qE '[A-Z]' \
        && printf '%s' "$pw" | grep -qE '[0-9]' && printf '%s' "$pw" | grep -qE '[!@%^*_+=.-]'; then
        :
    else
        echo "  FAIL [$BATS_TEST_DESCRIPTION] pw=[$pw] violates charset/four-class rules" >&2
        return 1
    fi
    assert_contains "reload ssh" "$(cat "$TMP_DIR/systemctl.log")" "reloaded, not restarted"
}

@test "t_gen_random_password_four_classes" {
    # openssl 路径：桩给确定性 hex 流、每次调用追加递增计数让字节流不同，
    # 5 次生成全部合法且互不相同
    stub openssl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "rand" ]; then
    n=$(cat "$TMP_DIR/openssl-calls" 2>/dev/null || echo 0)
    n=$((n + 1)); echo "$n" > "$TMP_DIR/openssl-calls"
    h=""; for i in $(seq 20); do h="${h}0123456789abcdef"; done
    # 计数放在最前面：生成器只消费开头 ~40 字节，追加到尾部不会影响结果
    printf '%02x%s\n' "$n" "$h"; exit 0
fi
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="openssl"
    local seen="" n pw
    for n in 1 2 3 4 5; do
        run_fn gen_random_password
        assert_eq 0 "$RC" "run $n exit code"
        pw="$OUT"
        if printf '%s' "$pw" | grep -qE '^[A-Za-z0-9!@%^*_+=.-]{20}$' \
            && printf '%s' "$pw" | grep -qE '[a-z]' && printf '%s' "$pw" | grep -qE '[A-Z]' \
            && printf '%s' "$pw" | grep -qE '[0-9]' && printf '%s' "$pw" | grep -qE '[!@%^*_+=.-]'; then
            :
        else
            echo "  FAIL [$BATS_TEST_DESCRIPTION] run $n: pw=[$pw] violates charset/four-class rules" >&2
            return 1
        fi
        case " $seen " in
            *" $pw "*)
                echo "  FAIL [$BATS_TEST_DESCRIPTION] run $n: duplicate password [$pw]" >&2
                return 1 ;;
        esac
        seen="$seen $pw"
    done

    # urandom 回退路径（openssl 不在场；测试机真 /dev/urandom），形状同样必须合法
    FAKE_CMDS=""
    for n in 1 2 3; do
        run_fn gen_random_password
        pw="$OUT"
        if printf '%s' "$pw" | grep -qE '^[A-Za-z0-9!@%^*_+=.-]{20}$'; then
            :
        else
            echo "  FAIL [$BATS_TEST_DESCRIPTION] urandom run $n: pw=[$pw] violates charset" >&2
            return 1
        fi
    done
}

@test "t_breakglass_pass_stdin_uses_provided_password" {
    mk_base_fixture
    touch "$TMP_DIR/sshd-ok"
    stub_sshd_t ok
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_breakglass -a 10.0.9.0/24 -y --pass-stdin <<'SECRET'
__SECRET__bgpass=Str0ngPassw0rd!
SECRET
    assert_eq 0 "$RC" "exit code"
    assert_contains "chpasswd" "$(cat "$TMP_DIR/chpasswd.log")" "provided password applied"
    assert_contains "password taken from stdin" "$OUT" "provided mode does not echo the secret"
    assert_not_contains "login pass :" "$OUT" "password never echoed when provided"

    # 短口令拒绝
    run_fn do_breakglass -a 10.0.9.0/24 -y --pass-stdin <<'SECRET'
__SECRET__bgpass=short
SECRET
    assert_eq 1 "$RC" "short password: dies"
    assert_contains "shorter than 12" "$ERR" "says why"

    # 标了 --pass-stdin 却没有行：明确报错不硬闯
    run_fn do_breakglass -a 10.0.9.0/24 -y --pass-stdin </dev/null
    assert_eq 1 "$RC" "missing stdin secret: dies"
    assert_contains "__SECRET__bgpass=" "$ERR" "points at the protocol"
}

@test "t_breakglass_requires_cidr_and_validates_it" {
    mk_base_fixture
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_breakglass -y
    assert_eq 1 "$RC" "-a is required"
    assert_contains "-a <cidr" "$ERR" "usage message"
    run_fn do_breakglass -a 10.0.9.0 -y
    assert_eq 1 "$RC" "prefix length required"
    run_fn do_breakglass -a '10.0.9.0/24; rm -rf /' -y
    assert_eq 1 "$RC" "injection refused"
}

@test "t_validate_cidr_list" {
    run_fn validate_cidr_list "10.0.0.0/24,192.168.1.0/24"
    assert_eq "10.0.0.0/24 192.168.1.0/24" "$OUT" "comma list normalized"
    run_fn validate_cidr_list "fe80::/64"
    assert_eq "fe80::/64" "$OUT" "ipv6 accepted"
    # 手册示例里的带外地址是裸 IP（Match Address 接受单主机），必须放行
    run_fn validate_cidr_list "192.168.122.1"
    assert_eq "192.168.122.1" "$OUT" "bare ipv4 accepted (manual's OOB host)"
    run_fn validate_cidr_list "garbage"
    assert_eq 1 "$RC" "no separator: refused"
    run_fn validate_cidr_list '10.0.0.0/24; rm -rf /'
    assert_eq 1 "$RC" "injection refused"
}

# ---------- firewall ----------

@test "t_firewall_firewalld_path_adds_rich_rules_then_removes_ssh_service" {
    mk_base_fixture
    stub firewall-cmd <<'EOF'
#!/usr/bin/env bash
case "$1" in
    --state) exit 0 ;;
    --permanent)
        case "$2" in
            --query-rich-rule*) exit 1 ;;
            *) echo "$*" >> "$TMP_DIR/firewalld.log" ;;
        esac
        exit 0 ;;
    --reload) echo "reload" >> "$TMP_DIR/firewalld.log"; exit 0 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get firewall-cmd"
    run_fn do_firewall 192.168.122.0/24,fd00::/64 -y
    assert_eq 0 "$RC" "exit code"
    local log
    log=$(cat "$TMP_DIR/firewalld.log")
    assert_contains 'family="ipv4" source address="192.168.122.0/24"' "$log" "ipv4 rich rule"
    assert_contains 'family="ipv6" source address="fd00::/64"' "$log" "ipv6 rich rule"
    assert_contains "remove-service=ssh" "$log" "generic ssh service removed"
    assert_contains "reload" "$log" "changes applied"
}

@test "t_firewall_ufw_path_orders_allow_before_deny" {
    mk_base_fixture
    stub ufw <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "status "*) [ -f "$TMP_DIR/ufw-active" ] && echo "Status: active" || echo "Status: inactive"; exit 0 ;;
esac
case "$1" in
    insert) echo "$*" >> "$TMP_DIR/ufw.log" ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get ufw"
    touch "$TMP_DIR/ufw-active"
    run_fn do_firewall 10.0.9.0/24 -y
    assert_eq 0 "$RC" "exit code"
    # 首条命中即生效：deny 先插 1，allow 再插 1 -> 最终序 allow 在 deny 前
    local log
    log=$(cat "$TMP_DIR/ufw.log")
    assert_contains "insert 1 deny 22/tcp" "$log" "generic deny added"
    assert_contains "insert 1 allow from 10.0.9.0/24" "$log" "ops cidr allowed"
    # inactive 的 ufw 不擅自 enable
    rm -f "$TMP_DIR/ufw-active"
    run_fn do_firewall 10.0.9.0/24 -y
    assert_eq 1 "$RC" "ufw inactive: refused"
    assert_contains "inactive" "$ERR" "says why"
    # 两样都没有：给出手工指引
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get"
    run_fn do_firewall 10.0.9.0/24 -y
    assert_eq 1 "$RC" "no firewall tool: refused"
    assert_contains "security group" "$ERR" "points at the manual path"
}

# ---------- port / ports ----------

@test "t_port_firewalld_add_adds_rich_rules_and_reports_changed" {
    mk_base_fixture
    stub firewall-cmd <<'EOF'
#!/usr/bin/env bash
case "$1" in
    --state) exit 0 ;;
    --permanent)
        case "$2" in
            --query-rich-rule*) exit 1 ;;
            *) echo "$*" >> "$TMP_DIR/firewalld.log" ;;
        esac
        exit 0 ;;
    --reload) echo "reload" >> "$TMP_DIR/firewalld.log"; exit 0 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get firewall-cmd"
    run_fn do_port add 8080/tcp 192.168.122.0/24,fd00::/64 -y
    assert_eq 0 "$RC" "exit code"
    local log
    log=$(cat "$TMP_DIR/firewalld.log")
    assert_contains 'rule family="ipv4" source address="192.168.122.0/24" port port="8080" protocol="tcp" accept' "$log" "ipv4 rich rule"
    assert_contains 'rule family="ipv6" source address="fd00::/64" port port="8080" protocol="tcp" accept' "$log" "ipv6 rich rule"
    assert_contains "reload" "$log" "changes applied"
    assert_contains "[STATUS] changed" "$OUT" "changed marker"
    # udp 端口
    run_fn do_port add 53/udp 10.0.9.0/24 -y
    assert_eq 0 "$RC" "udp exit code"
    log=$(cat "$TMP_DIR/firewalld.log")
    assert_contains 'port port="53" protocol="udp"' "$log" "udp rule"
    # 无 proto 缺省 tcp
    run_fn do_port add 9090 10.0.9.0/24 -y
    assert_eq 0 "$RC" "default proto exit code"
    log=$(cat "$TMP_DIR/firewalld.log")
    assert_contains 'port port="9090" protocol="tcp"' "$log" "default tcp rule"
}

@test "t_port_firewalld_skip_existing_reports_skipped" {
    mk_base_fixture
    stub firewall-cmd <<'EOF'
#!/usr/bin/env bash
case "$1" in
    --state) exit 0 ;;
    --permanent)
        case "$2" in
            --query-rich-rule*) echo yes; exit 0 ;;
            *) echo "$*" >> "$TMP_DIR/firewalld.log" ;;
        esac
        exit 0 ;;
    --reload) echo "reload" >> "$TMP_DIR/firewalld.log"; exit 0 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get firewall-cmd"
    run_fn do_port add 8080/tcp 192.168.122.0/24 -y
    assert_eq 0 "$RC" "exit code"
    assert_contains "[STATUS] skipped" "$OUT" "skipped marker"
    assert_contains "already present" "$OUT" "skip note"
    assert_fails "no add/reload happened" test -e "$TMP_DIR/firewalld.log"
}

@test "t_port_firewalld_any_and_22_guard" {
    mk_base_fixture
    stub firewall-cmd <<'EOF'
#!/usr/bin/env bash
case "$1" in
    --state) exit 0 ;;
    --permanent)
        case "$2" in
            --query-rich-rule*) exit 1 ;;
            *) echo "$*" >> "$TMP_DIR/firewalld.log" ;;
        esac
        exit 0 ;;
    --reload) echo "reload" >> "$TMP_DIR/firewalld.log"; exit 0 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get firewall-cmd"
    run_fn do_port add 8080 --any -y
    assert_eq 0 "$RC" "exit code"
    local log
    log=$(cat "$TMP_DIR/firewalld.log")
    assert_contains 'rule port port="8080" protocol="tcp" accept' "$log" "source-less rule"
    assert_not_contains "source address" "$log" "no source segment"
    # 22 + --any 是基线红线：拒绝并指向 firewall 子命令
    run_fn do_port add 22 --any -y
    assert_eq 1 "$RC" "22 + --any refused"
    assert_contains "firewall <cidr" "$ERR" "points at the firewall action"
    # CIDR 与 --any 二选一
    run_fn do_port add 8080/tcp 10.0.9.0/24 --any -y
    assert_eq 1 "$RC" "cidr + --any refused"
    # 缺来源
    run_fn do_port add 8080/tcp -y
    assert_eq 1 "$RC" "add needs a source"
    # 坏端口 / 坏协议 / 坏动作
    run_fn do_port add 70000 10.0.9.0/24 -y
    assert_eq 1 "$RC" "port out of range"
    run_fn do_port add 8080/sctp 10.0.9.0/24 -y
    assert_eq 1 "$RC" "bad proto"
    run_fn do_port restart 8080/tcp -y
    assert_eq 1 "$RC" "unknown action"
}

@test "t_port_ufw_add_and_skip_existing" {
    mk_base_fixture
    stub ufw <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "status "*) [ -f "$TMP_DIR/ufw-active" ] && echo "Status: active" || echo "Status: inactive"; exit 0 ;;
esac
case "$1" in
    show) grep -v '^#' "$TMP_DIR/ufw-added" 2>/dev/null; exit 0 ;;
    allow) echo "ufw $*" >> "$TMP_DIR/ufw.log"; exit 0 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get ufw"
    touch "$TMP_DIR/ufw-active"
    run_fn do_port add 8080/tcp 10.0.9.0/24 -y
    assert_eq 0 "$RC" "exit code"
    local log
    log=$(cat "$TMP_DIR/ufw.log")
    assert_contains "ufw allow from 10.0.9.0/24 to any port 8080 proto tcp" "$log" "allow-from rule"
    assert_contains "[STATUS] changed" "$OUT" "changed marker"
    # 幂等：show added 已含同一规则 -> skip，不再追加（do_firewall 的 ufw 分支没有的检查）
    printf 'ufw allow from 10.0.9.0/24 to any port 8080 proto tcp\n' > "$TMP_DIR/ufw-added"
    rm -f "$TMP_DIR/ufw.log"
    run_fn do_port add 8080/tcp 10.0.9.0/24 -y
    assert_eq 0 "$RC" "idempotent exit code"
    assert_contains "[STATUS] skipped" "$OUT" "skipped marker"
    assert_fails "no new rule added" test -e "$TMP_DIR/ufw.log"
    # --any：不带来源
    run_fn do_port add 53/udp --any -y
    assert_eq 0 "$RC" "--any exit code"
    log=$(cat "$TMP_DIR/ufw.log")
    assert_contains "ufw allow 53/udp" "$log" "any rule"
    # inactive 拒绝
    rm -f "$TMP_DIR/ufw-active"
    run_fn do_port add 8080/tcp 10.0.9.0/24 -y
    assert_eq 1 "$RC" "ufw inactive refused"
    assert_contains "inactive" "$ERR" "says why"
}

@test "t_port_remove_removes_matching_rules_only" {
    mk_base_fixture
    # firewalld：只删端口+协议匹配的 rich rule，其他端口不动
    printf 'rule family="ipv4" source address="192.168.122.0/24" port port="8080" protocol="tcp" accept\nrule family="ipv4" port port="9090" protocol="tcp" accept\n' \
        > "$TMP_DIR/rich-rules"
    stub firewall-cmd <<'EOF'
#!/usr/bin/env bash
case "$1" in
    --state) exit 0 ;;
    --permanent)
        case "$2" in
            --list-rich-rules) cat "$TMP_DIR/rich-rules" ;;
            *) echo "$*" >> "$TMP_DIR/firewalld.log" ;;
        esac
        exit 0 ;;
    --reload) echo "reload" >> "$TMP_DIR/firewalld.log"; exit 0 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get firewall-cmd"
    run_fn do_port remove 8080/tcp -y
    assert_eq 0 "$RC" "exit code"
    local log
    log=$(cat "$TMP_DIR/firewalld.log")
    assert_contains '--remove-rich-rule=rule family="ipv4" source address="192.168.122.0/24" port port="8080"' "$log" "matched rule removed"
    assert_not_contains "9090" "$log" "unrelated rule untouched"
    assert_contains "reload" "$log" "changes applied"
    assert_contains "[STATUS] changed" "$OUT" "changed marker"
    # 无匹配 -> skipped，不 reload
    printf 'rule family="ipv4" port port="9090" protocol="tcp" accept\n' > "$TMP_DIR/rich-rules"
    rm -f "$TMP_DIR/firewalld.log"
    run_fn do_port remove 8080/tcp -y
    assert_eq 0 "$RC" "no-match exit code"
    assert_contains "[STATUS] skipped" "$OUT" "skipped marker"
    assert_fails "no reload on no-op" test -e "$TMP_DIR/firewalld.log"

    # ufw：删该端口全部来源规则；行尾锚定防 80/8080 子串误匹配
    stub ufw <<'EOF'
#!/usr/bin/env bash
case "$1 $2" in
    "status "*) [ -f "$TMP_DIR/ufw-active" ] && echo "Status: active" || echo "Status: inactive"; exit 0 ;;
    "--force delete") echo "ufw $*" >> "$TMP_DIR/ufw.log"; exit 0 ;;
esac
case "$1" in
    show) grep -v '^#' "$TMP_DIR/ufw-added" 2>/dev/null; exit 0 ;;
esac
exit 0
EOF
    touch "$TMP_DIR/ufw-active"
    printf 'ufw allow 80/tcp\nufw allow 8080/tcp\nufw allow from 10.0.0.0/8 to any port 8080 proto tcp\nufw allow 9090/tcp\n' \
        > "$TMP_DIR/ufw-added"
    FAKE_CMDS="apt-get ufw"
    run_fn do_port remove 8080/tcp -y
    assert_eq 0 "$RC" "ufw remove exit code"
    log=$(cat "$TMP_DIR/ufw.log")
    assert_contains "ufw --force delete allow 8080/tcp" "$log" "exact rule deleted"
    assert_contains "ufw --force delete allow from 10.0.0.0/8 to any port 8080 proto tcp" "$log" "source rule deleted"
    assert_not_contains "9090" "$log" "unrelated rule untouched"
    assert_not_contains "delete allow 80/tcp" "$log" "80/tcp not dragged in by 8080"
    assert_contains "[STATUS] changed" "$OUT" "ufw changed marker"
    # 80/tcp 精确删一条（锚定生效）
    rm -f "$TMP_DIR/ufw.log"
    run_fn do_port remove 80/tcp -y
    assert_eq 0 "$RC" "80 remove exit code"
    log=$(cat "$TMP_DIR/ufw.log")
    assert_contains "ufw --force delete allow 80/tcp" "$log" "80/tcp deleted"
    assert_grep_count "delete" "$TMP_DIR/ufw.log" 1 "only one rule matched"
}

@test "t_ports_lists_all_sections_with_stubs" {
    mk_base_fixture
    stub ss <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *-lntp*)
        printf 'LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=800,fd=3))\n'
        printf 'LISTEN 0 4096 127.0.0.53%%53:53 0.0.0.0:* users:(("systemd-resolve",pid=1000,fd=17))\n'
        printf 'LISTEN 0 4096 0.0.0.0:6443 0.0.0.0:* users:(("kube-apiserver",pid=1100,fd=5))\n'
        printf 'LISTEN 0 4096 127.0.0.1:2379 127.0.0.1:* users:(("etcd",pid=1200,fd=6))\n'
        printf 'LISTEN 0 4096 192.168.1.10:2379 0.0.0.0:* users:(("etcd",pid=1200,fd=7))\n'
        printf 'LISTEN 0 4096 0.0.0.0:10250 0.0.0.0:* users:(("kubelet",pid=1300,fd=8))\n'
        printf 'LISTEN 0 4096 0.0.0.0:10255 0.0.0.0:* users:(("kubelet",pid=1300,fd=9))\n'
        printf 'LISTEN 0 4096 0.0.0.0:2379 0.0.0.0:* users:(("etcd",pid=1400,fd=6))\n'
        ;;
    *-lnup*)
        printf 'UNCONN 0 0 0.0.0.0:5353 0.0.0.0:* users:(("avahi-daemon",pid=900,fd=14))\n'
        ;;
esac
exit 0
EOF
    stub iptables <<'EOF'
#!/usr/bin/env bash
cat <<'IPT'
-A PREROUTING -d 203.0.113.5/32 -p tcp -m tcp --dport 8080 -j DNAT --to-destination 192.168.122.50:8080
-A OUTPUT -j DOCKER
-A POSTROUTING -s 192.168.122.0/24 ! -d 192.168.122.0/24 -j MASQUERADE
IPT
exit 0
EOF
    stub kubectl <<'EOF'
#!/usr/bin/env bash
echo "$no_proxy|$NO_PROXY" >> "$TMP_DIR/kubectl.env"
cat <<'K'
default            kubernetes            ClusterIP   443             TCP
default            nginx                 NodePort    80              31234            TCP
kube-system        coredns               NodePort    53,9153         31777,32567      UDP,TCP
K
exit 0
EOF
    stub virsh <<'EOF'
#!/usr/bin/env bash
case "$1" in
    list) printf 'web1\ndb1\n'; exit 0 ;;
    domstate) echo running; exit 0 ;;
    domifaddr)
        printf ' Name       MAC address        Protocol     Address\n'
        printf '-------------------------------------------------------\n'
        printf ' vnet0      52:54:00:aa:01     ipv4         192.168.122.50/24\n'
        exit 0 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get ss iptables kubectl virsh"
    # NodePort 段的前置是「有凭据」：不设 KUBECONFIG 时脚本会去看 /etc/kubernetes/admin.conf，
    # 用例不能依赖跑测试的机器上碰巧有真实集群（Alma 上实测整段被跳过）
    export KUBECONFIG="$TMP_DIR/fake-kubeconfig"
    run_fn do_ports
    assert_eq 0 "$RC" "exit code"
    assert_contains "---PORTS---" "$OUT" "block begin"
    assert_contains "---END---" "$OUT" "truncation guard"
    assert_contains "[STATUS] ok" "$OUT" "status marker"
    assert_contains "listen|tcp|0.0.0.0:22|sshd" "$OUT" "tcp listener"
    assert_contains "listen|tcp|127.0.0.53%53:53|systemd-resolve" "$OUT" "second listener"
    assert_contains "listen|udp|0.0.0.0:5353|avahi-daemon" "$OUT" "udp listener"
    # 标记分两级（2027-01-01 复查 P3）：6443/10250 每台节点都监听 0.0.0.0，标 [RISK] 只会让人麻木；
    # [RISK] 留给本来就不该对外监听的口（etcd 2379/2375、kubelet 只读口 10255）
    assert_contains "listen|tcp|0.0.0.0:6443|kube-apiserver [LIMIT]" "$OUT" \
        "apiserver on wildcard gets a [LIMIT] marker (restrict by firewall, not an incident)"
    assert_contains "listen|tcp|0.0.0.0:10250|kubelet [LIMIT]" "$OUT" "kubelet API on wildcard gets [LIMIT]"
    assert_contains "listen|tcp|0.0.0.0:2379|etcd [RISK]" "$OUT" "etcd on wildcard gets a [RISK] marker"
    assert_contains "listen|tcp|0.0.0.0:10255|kubelet [RISK]" "$OUT" "anonymous kubelet read-only port on wildcard gets [RISK]"
    assert_not_contains "0.0.0.0:6443|kube-apiserver [RISK]" "$OUT" "apiserver is not flagged as RISK"
    assert_contains "listen|tcp|127.0.0.1:2379|etcd" "$OUT" "loopback-only etcd listener kept as-is"
    assert_contains "listen|tcp|192.168.1.10:2379|etcd" "$OUT" "etcd on the advertise address (kubeadm peer traffic) listed"
    assert_not_contains "127.0.0.1:2379|etcd [RISK]" "$OUT" "loopback management port is not flagged"
    assert_not_contains "192.168.1.10:2379|etcd [RISK]" "$OUT" "etcd bound to a node address is kubeadm's normal layout"
    assert_not_contains "0.0.0.0:22|sshd [RISK]" "$OUT" "non-management port is not flagged"
    assert_contains "dnat|-A PREROUTING -d 203.0.113.5/32" "$OUT" "dnat rule listed"
    assert_not_contains "MASQUERADE" "$OUT" "outbound SNAT not listed"
    assert_contains "nodeport|default/nginx|31234:80/TCP" "$OUT" "nodeport row"
    assert_contains "nodeport|kube-system/coredns|31777,32567:53,9153/UDP,TCP" "$OUT" "multi-port nodeport"
    assert_not_contains "default/kubernetes" "$OUT" "ClusterIP filtered"
    assert_contains "vm|web1|running|192.168.122.50/24|52:54:00:aa:01" "$OUT" "vm row with ip"
    assert_contains "vm|db1|running|192.168.122.50/24|52:54:00:aa:01" "$OUT" "second vm row"
    # kubectl 是 Go 工具：NO_PROXY 必须覆盖集群网段
    local kenv
    kenv=$(cat "$TMP_DIR/kubectl.env")
    assert_contains "10.0.0.0/8" "$kenv" "cluster cidr in no_proxy"
    assert_contains "cluster.local" "$kenv" "svc suffix in no_proxy"
    assert_not_contains "[warn]" "$ERR" "all sections present, no warns"
}

@test "t_ports_degrades_when_tools_missing" {
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_ports
    assert_eq 0 "$RC" "degraded run still succeeds"
    assert_contains "---PORTS---" "$OUT" "block begin"
    assert_contains "---END---" "$OUT" "truncation guard"
    assert_contains "[STATUS] ok" "$OUT" "status marker"
    assert_contains "ss not found" "$ERR" "warns about missing ss"
    assert_contains "neither iptables nor nft" "$ERR" "warns about missing nat tool"
    assert_contains "kubectl not found" "$ERR" "warns about missing kubectl"
    assert_contains "virsh not found" "$ERR" "warns about missing virsh"
}

# ---------- auditd / logship ----------

@test "t_auditd_writes_per_home_rules_and_loads" {
    mk_base_fixture
    printf 'ssh-ed25519 AAAA1 alice\n' > "$TMP_DIR/home/alice/.ssh/authorized_keys"
    stub augenrules <<'EOF'
#!/usr/bin/env bash
echo "augenrules" >> "$TMP_DIR/audit.log"; exit 0
EOF
    stub auditctl <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-l" ]; then echo "-w /x/authorized_keys -p wa -k sshauth"; exit 0; fi
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get augenrules auditctl"
    run_fn do_auditd -y
    assert_eq 0 "$RC" "exit code"
    local body
    body=$(cat "$AUDIT_RULES")
    assert_contains "-w $SSHD_MAIN -p wa -k sshcfg" "$body" "sshd_config watched"
    assert_contains "-w /etc/passwd -p wa -k acct" "$body" "passwd watched"
    assert_contains "-w $TMP_DIR/home/alice/.ssh/authorized_keys -p wa -k sshauth" "$body" \
        "alice authorized_keys watched (-w is not recursive: per-home rules)"
    assert_grep_count "svc" "$body" 0 "service account without real home is skipped"
    assert_contains "augenrules" "$(cat "$TMP_DIR/audit.log")" "rules loaded"
    assert_contains "enable --now auditd" "$(cat "$TMP_DIR/systemctl.log")" "service enabled"
}

@test "t_auditd_installs_auditd_when_missing" {
    mk_base_fixture
    stub apt-get <<'EOF'
#!/usr/bin/env bash
case " $* " in
    *" install "*) echo install >> "$TMP_DIR/apt.log"; [ -f "$TMP_DIR/updated" ] || exit 100 ;;
    *" update "*)  echo update >> "$TMP_DIR/apt.log"; touch "$TMP_DIR/updated"; exit 0 ;;
    *) exit 99 ;;
esac
exit 0
EOF
    FAKE_ONLY=1
    FAKE_CMDS="apt-get"
    run_fn do_auditd -y
    assert_eq 0 "$RC" "exit code after refresh+retry"
    assert_eq "install update install " "$(tr '\n' ' ' < "$TMP_DIR/apt.log")" "install, update, retry"

    # 连重试都装不上：报错带手工指引
    rm -f "$TMP_DIR/updated"
    stub apt-get <<'EOF'
#!/usr/bin/env bash
case " $* " in
    *" install "*) exit 100 ;;
    *" update "*)  exit 100 ;;
    *) exit 99 ;;
esac
EOF
    run_fn do_auditd -y
    assert_eq 1 "$RC" "install failure dies"
    assert_contains "apt-get update failed" "$ERR" "says the refresh itself failed"
}

@test "t_logship_writes_forward_line_and_restarts" {
    mk_base_fixture
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get rsyslogd"
    run_fn do_logship -y 10.0.9.60 514
    assert_eq 0 "$RC" "exit code"
    local body
    body=$(cat "$RSYSLOG_CONF")
    assert_contains "auth,authpriv" "$body" "auth facility forwarded"
    assert_contains "@10.0.9.60:514" "$body" "udp target"
    assert_contains "restart rsyslog" "$(cat "$TMP_DIR/systemctl.log")" "service restarted"
    run_fn do_logship -y 10.0.9.60 6514 --tcp
    assert_contains "@@10.0.9.60:6514" "$(cat "$RSYSLOG_CONF")" "tcp forward uses @@"
    run_fn do_logship -y 10.0.9.60 abc
    assert_eq 1 "$RC" "port must be a number"
    run_fn do_logship -y
    assert_eq 1 "$RC" "server required"
}

# ---------- 只读：audit / sweep / status ----------

@test "t_audit_reports_baseline_and_inventories_fingerprints" {
    mk_base_fixture
    printf 'ssh-ed25519 AAAA1 alice-laptop\n' > "$TMP_DIR/home/alice/.ssh/authorized_keys"
    printf 'PASS_MAX_DAYS 90\n' > "$LOGIN_DEFS"
    printf 'minlen = 12\n' > "$PWQUALITY_CONF"
    printf 'auth ... pam_faillock.so\n' > "$PAM_DIR/common-auth"
    printf 'password ... pam_pwhistory.so\n' > "$PAM_DIR/common-password"
    printf '# managed\n' > "$SSHD_CONF_DIR/40-setup-security.conf"
    printf '# managed\n' > "$AUDIT_RULES"
    stub sshd <<'EOF'
#!/usr/bin/env bash
if [ "$1" = "-T" ]; then
    echo "permitrootlogin no"
    echo "passwordauthentication yes"
    echo "maxauthtries 3"
    echo "loglevel VERBOSE"
    echo "allowgroups sshusers"
fi
exit 0
EOF
    run_fn do_audit
    assert_eq 0 "$RC" "exit code"
    assert_contains "sec: sshd.permitrootlogin = no" "$OUT" "machine-readable kv line"
    assert_contains "sec: sshd.maxauthtries = 3" "$OUT" "kv line for tries"
    assert_not_contains "[FAIL]" "$OUT" "fixture is a compliant baseline: no FAIL rows"
    assert_contains "faillock wired into PAM" "$OUT" "pam wiring reported"
    assert_contains "SHA256:deadbeef alice-laptop" "$OUT" "fingerprint inventory (table B material)"
}

@test "t_sweep_lists_findings_readonly" {
    mk_base_fixture
    {
        echo "root:x:0:0:root:$TMP_DIR/home/root:/bin/bash"
        echo "hacker:x:0:0::$TMP_DIR/home/hacker:/bin/bash"
    } > "$PASSWD_FILE"
    mkdir -p "$SWEEP_ROOT/sneaky"
    printf 'ssh-ed25519 AAAAX backdoor\n' > "$SWEEP_ROOT/sneaky/authorized_keys"
    mkdir -p "$SUDOERS_D"
    printf 'alice ALL=(ALL) NOPASSWD: ALL\n' > "$SUDOERS_D/alice"
    {
        echo "Dec 29 10:00:00 h sshd[1]: Accepted publickey for alice from 10.0.0.1"
        echo "Dec 29 10:01:00 h sshd[1]: Accepted password for bob from 10.0.0.2"
    } > "$SEC_AUTH_LOGS"
    run_fn do_sweep
    assert_eq 0 "$RC" "read-only sweep: exit code"
    assert_contains "root hacker" "$OUT" "extra UID-0 accounts flagged"
    assert_contains "[warn] extra UID-0" "$OUT" "warning raised"
    assert_contains "$SWEEP_ROOT/sneaky/authorized_keys" "$OUT" "all authorized_keys listed"
    assert_contains "NOPASSWD: ALL" "$OUT" "sudo grants listed"
    assert_contains "Accepted publickey for alice" "$OUT" "recent logins shown"
}

@test "t_status_reports_components" {
    mk_base_fixture
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="id"
    run_fn do_status
    assert_eq 0 "$RC" "exit code"
    assert_contains "missing" "$OUT" "unset components reported"
    assert_contains "security updates : unknown" "$OUT" "no package manager -> unknown count"
    printf 'PASS_MAX_DAYS 90\n' > "$LOGIN_DEFS"
    run_fn do_status
    assert_contains "PASS_MAX_DAYS    : 90" "$OUT" "aging value read back"
}

# ---------- stdin 密钥协议 ----------

@test "t_secret_from_stdin_only_reads_prefixed_lines" {
    run_fn secret_from_stdin pubkey <<'SECRET'
sudo-password-noise
__SECRET__pubkey=ssh-ed25519 AAAAtest key-comment
__SECRET__other=ignored
SECRET
    assert_eq 0 "$RC" "exit code"
    assert_eq "ssh-ed25519 AAAAtest key-comment" "$OUT" "value extracted, prefix stripped"
    run_fn secret_from_stdin nosuch </dev/null
    assert_eq 1 "$RC" "missing key: rc 1"
}
