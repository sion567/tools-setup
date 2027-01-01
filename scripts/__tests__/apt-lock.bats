#!/usr/bin/env bats
# apt 锁等待与加固入口的守卫/行为测试（docs/2027-0101-todo.md §1–§4）。
# 静态守卫：scripts/*.sh 里处于命令位置的 apt-get 必须带 DPkg::Lock::Timeout——包括藏在
# NAME=$(…) 命令替换和 log_cmd "标签" … 包装里的；
# 行为：包管理器忙时先打等待行（stderr）、等完才调 apt；stdout 只留给真正的结果；
#       超过 APT_IDLE_WAIT 打 [warn] 后继续；六份助手拷贝逐字一致。
# 全部走桩，不碰系统、不联网。运行: bash scripts/__tests__/run.sh apt-lock

source "$BATS_TEST_DIRNAME/bats-helper.sh"
ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"

# 扫描一个或多个脚本，输出「命令位置的裸 apt-get」：file:line: 片段
_apt_guard_scan() {
    awk '
        function split_segs(line, arr,    n, i, c, cur, q) {
            n = 0; cur = ""; q = ""
            for (i = 1; i <= length(line); i++) {
                c = substr(line, i, 1)
                if (q != "") { cur = cur c; if (c == q) q = ""; continue }
                if (c == "\"" || c == "\047") { q = c; cur = cur c; continue }
                if ((c == "&" && substr(line, i + 1, 1) == "&") ||
                    (c == "|" && substr(line, i + 1, 1) == "|")) {
                    n++; arr[n] = cur; cur = ""; i++; continue
                }
                if (c == ";") { n++; arr[n] = cur; cur = ""; continue }
                cur = cur c
            }
            n++; arr[n] = cur
            return n
        }
        function check_seg(seg, file, start,    s, changed) {
            s = seg
            sub(/^[[:space:]]+/, "", s)
            if (s ~ /^#/) return
            changed = 1
            while (changed) {
                changed = 0
                # 命令替换 NAME=$(… 里的命令同样在命令位置。必须排在「NAME=value」规则前面：
                # 那条规则会把 x=$(apt-get 整个当成赋值的值吞掉，只剩 -q update)
                if (s ~ /^[A-Za-z_][A-Za-z0-9_]*=\$\(/) {
                    sub(/^[A-Za-z_][A-Za-z0-9_]*=\$\(/, "", s); changed = 1; continue
                }
                if (s ~ /^(if|then|else|elif|do|!|time)[[:space:]]+/) {
                    sub(/^(if|then|else|elif|do|!|time)[[:space:]]+/, "", s); changed = 1
                }
                if (s ~ /^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+/) {
                    sub(/^[A-Za-z_][A-Za-z0-9_]*=[^[:space:]]*[[:space:]]+/, "", s); changed = 1
                }
                if (s ~ /^(sudo|env)[[:space:]]+/) {
                    sub(/^(sudo|env)[[:space:]]+/, "", s); changed = 1
                }
                # log_cmd/log_net/log_try "标签" <命令…>：标签后面才是被包装的命令
                if (s ~ /^log_(cmd|net|try)[[:space:]]+("[^"]*"|\047[^\047]*\047|[^[:space:]]+)[[:space:]]+/) {
                    sub(/^log_(cmd|net|try)[[:space:]]+("[^"]*"|\047[^\047]*\047|[^[:space:]]+)[[:space:]]+/, "", s); changed = 1
                }
            }
            if (s ~ /^apt-get([[:space:]]|$)/ && s !~ /DPkg::Lock::Timeout/) {
                printf "%s:%d: %s\n", file, start, s
            }
        }
        {
            line = $0
            sub(/\r$/, "", line)
            if (buf == "") start = FNR
            buf = (buf == "") ? line : buf " " line
            if (buf ~ /\\[[:space:]]*$/) {
                sub(/\\[[:space:]]*$/, "", buf)
                next
            }
            s = buf; buf = ""
            n = split_segs(s, parts)
            for (i = 1; i <= n; i++) {
                if (parts[i] != "") check_seg(parts[i], FILENAME, start)
            }
        }
    ' "$@"
}

@test "t_apt_guard_every_command_position_apt_get_has_lock_timeout" {
    local bad
    bad=$(_apt_guard_scan "$ROOT"/scripts/*.sh)
    if [ -n "$bad" ]; then
        echo "  FAIL [apt guard] apt-get without DPkg::Lock::Timeout (use the hardened helper):" >&2
        printf '%s\n' "$bad" >&2
        return 1
    fi
}

@test "t_apt_guard_sees_apt_get_inside_command_substitution_and_log_cmd" {
    # 守卫自己的回归（2027-01-01 复查）：此前 NAME=$(apt-get …) 和 log_cmd "x" apt-get … 里的
    # 裸 apt-get 都在守卫的盲区里——规则只认「段首就是 apt-get」，而 x=$(apt-get -q update)
    # 更会被「NAME=value」规则把 x=$(apt-get 整个吞掉
    local fx="$TMP_DIR/guard-fixture.sh" out
    cat > "$fx" <<'EOF'
#!/usr/bin/env bash
x=$(apt-get -q update)
y=$(LC_ALL=C apt-get -s -o DPkg::Lock::Timeout=600 upgrade 2>&1)
w=$(apt-get -o DPkg::Lock::Timeout=600 update)
log_cmd "apt update" apt-get update
z=$(log_cmd "q" env LC_ALL=C apt-get -s -o Debug::NoLocking=1 -o DPkg::Lock::Timeout=600 upgrade 2>&1)
apt-get -o DPkg::Lock::Timeout=600 update
# 注释里的 apt-get update 不算
echo "apt-get update" >/dev/null
EOF
    out=$(_apt_guard_scan "$fx")
    assert_eq 2 "$(printf '%s\n' "$out" | grep -c .)" "exactly the two bare calls are flagged"
    assert_contains "guard-fixture.sh:2: apt-get -q update)" "$out" "command substitution without options"
    assert_contains "guard-fixture.sh:5: apt-get update" "$out" "apt-get behind a log_cmd label"
    assert_not_contains "guard-fixture.sh:3:" "$out" "env-prefixed call inside \$() carrying the timeout passes"
    assert_not_contains "guard-fixture.sh:4:" "$out" "bare apt-get inside \$() carrying the timeout passes"
    assert_not_contains "guard-fixture.sh:6:" "$out" "log_cmd-wrapped call carrying the timeout passes"
    assert_not_contains "guard-fixture.sh:7:" "$out" "plain hardened call passes"
    assert_not_contains "guard-fixture.sh:8:" "$out" "comment is not a command"
    assert_not_contains "guard-fixture.sh:9:" "$out" "apt-get inside a quoted string is not a command"
}

@test "t_apt_lock_timeout_is_600_everywhere" {
    local bad
    bad=$(grep -n 'DPkg::Lock::Timeout=120' "$ROOT"/scripts/*.sh || true)
    if [ -n "$bad" ]; then
        echo "  FAIL [apt guard] old 120s lock timeout still present:" >&2
        printf '%s\n' "$bad" >&2
        return 1
    fi
    local f
    for f in setup-deb.sh setup-time.sh setup-security.sh k8s-ops.sh kvm-setup.sh sync-images.sh; do
        if ! grep -q 'DPkg::Lock::Timeout=600' "$ROOT/scripts/$f"; then
            echo "  FAIL [apt guard] $f has no 600s lock timeout" >&2
            return 1
        fi
    done
}

@test "t_apt_helpers_parity" {
    # 单文件分发：六个脚本各带一份 apt 助手，逐字一致（2027-01-01 复查时六份已经漂成四种写法：
    # _apt_get/apt_get 混用、超时参数各带各的）。改一份就六份一起改
    local ref f fn
    for fn in apt_busy_procs apt_wait_idle apt_get; do
        ref=$(awk "/^${fn}\\(\\)/,/^}/" "$ROOT/scripts/setup-deb.sh")
        [ -n "$ref" ] || { echo "  FAIL [${BATS_TEST_DESCRIPTION}] $fn missing in setup-deb.sh" >&2; return 1; }
        for f in setup-time.sh setup-security.sh k8s-ops.sh kvm-setup.sh sync-images.sh; do
            assert_eq "$ref" "$(awk "/^${fn}\\(\\)/,/^}/" "$ROOT/scripts/$f")" "$fn identical in setup-deb.sh and $f"
        done
    done
    for f in setup-deb.sh setup-time.sh setup-security.sh k8s-ops.sh kvm-setup.sh sync-images.sh; do
        assert_eq "" "$(grep -n '^_apt_get()' "$ROOT/scripts/$f" || true)" "$f has no legacy _apt_get helper"
    done
}

@test "t_apt_wait_idle_waits_for_busy_manager_then_runs_apt" {
    bats_load_script setup-deb.sh
    date +%s > "$APT_INDEX_STAMP"
    : > "$TMP_DIR/order.log"
    mkdir -p "$TMP_DIR/proc/1234"
    printf 'unattended-upgr\n' > "$TMP_DIR/proc/1234/comm"
    export APT_PROC_DIR="$TMP_DIR/proc"
    stub sleep <<'STUBEOF'
#!/usr/bin/env bash
echo "sleep $*" >> "$TMP_DIR/order.log"
printf 'sleep\n' > "$TMP_DIR/proc/1234/comm"
exit 0
STUBEOF
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/order.log"
exit 0
STUBEOF
    APT_IDLE_WAIT=10 APT_IDLE_POLL=1 run_fn apt_install foo
    assert_eq 0 "$RC" "apt_install rc"
    # 进度行走 stderr：apt_get 会在 $(…) 里被间接调用（k8s-ops resolve_series_version），stdout 得留给结果
    assert_eq "" "$OUT" "nothing leaks to stdout while waiting"
    assert_contains "waiting for package manager to become idle" "$ERR" "prints a waiting line before touching apt"
    assert_contains "unattended-upgr" "$ERR" "names the busy process (comm is truncated to 15 chars)"
    assert_contains "package manager idle after 1s" "$ERR" "reports idle once the manager exits"
    local sleep_line apt_line
    sleep_line=$(grep -n '^sleep ' "$TMP_DIR/order.log" | head -n1 | cut -d: -f1)
    apt_line=$(grep -n '^apt-get ' "$TMP_DIR/order.log" | head -n1 | cut -d: -f1)
    [ -n "$sleep_line" ] && [ -n "$apt_line" ] || {
        echo "  FAIL [${BATS_TEST_DESCRIPTION}] expected both a wait and an apt-get call" >&2
        cat "$TMP_DIR/order.log" >&2
        return 1
    }
    [ "$sleep_line" -lt "$apt_line" ] || {
        echo "  FAIL [${BATS_TEST_DESCRIPTION}] apt-get must run only after the manager is idle" >&2
        return 1
    }
    assert_contains "install -y foo" "$(cat "$TMP_DIR/order.log")" "hardened install still passes the package"
    assert_contains "DPkg::Lock::Timeout=600" "$(cat "$TMP_DIR/order.log")" "lock timeout handed to apt itself"
}

@test "t_apt_wait_idle_warns_and_continues_after_limit" {
    bats_load_script setup-time.sh
    mkdir -p "$TMP_DIR/proc/4321"
    printf 'apt-get\n' > "$TMP_DIR/proc/4321/comm"
    export APT_PROC_DIR="$TMP_DIR/proc"
    stub apt-get <<'STUBEOF'
#!/usr/bin/env bash
echo "apt-get $*" >> "$TMP_DIR/apt.log"
exit 0
STUBEOF
    APT_IDLE_WAIT=3 APT_IDLE_POLL=1 run_fn apt_update
    assert_eq 0 "$RC" "continues after the wait limit"
    assert_eq "" "$OUT" "progress never lands on stdout"
    assert_contains "waiting for package manager to become idle" "$ERR" "progress line printed"
    assert_contains "[warn] package manager still busy after" "$ERR" "warns on timeout"
    assert_contains "update" "$(cat "$TMP_DIR/apt.log")" "apt-get still runs after timeout"
}

@test "t_apt_busy_procs_ignores_resident_packagekitd" {
    bats_load_script k8s-ops.sh
    # packagekitd 是常驻守护进程，不是「正在装包」：列进忙名单会让装了 PackageKit 的机器每次白等满上限
    local p="$TMP_DIR/proc"
    mkdir -p "$p/10" "$p/11" "$p/12"
    printf 'packagekitd\n' > "$p/10/comm"
    printf 'apt.system-daily\n' > "$p/11/comm"
    printf 'PackageKit\n' > "$p/12/comm"
    export APT_PROC_DIR="$p"
    run_fn apt_busy_procs
    assert_eq 0 "$RC" "scan rc"
    assert_eq "" "$OUT" "resident daemons are not busy"
    mkdir -p "$p/13"
    printf 'dpkg\n' > "$p/13/comm"
    run_fn apt_busy_procs
    assert_eq "dpkg" "$OUT" "a real dpkg run is busy"
    mkdir -p "$p/14" "$p/15"
    printf 'dpkg\n' > "$p/14/comm"
    printf 'apt\n' > "$p/15/comm"
    run_fn apt_busy_procs
    assert_eq "dpkg apt" "$OUT" "names are de-duplicated in first-seen order"
    APT_IDLE_WAIT=5 run_fn apt_wait_idle
    assert_eq 0 "$RC" "wait rc"
    assert_contains "[warn] package manager still busy after" "$ERR" "real busy processes still trigger the wait"
}
