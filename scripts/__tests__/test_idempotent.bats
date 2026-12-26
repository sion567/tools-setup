#!/usr/bin/env bats
# 幂等性用例（docs/脚本改进计划-POSIX日志与测试.md §4.5）：同一个动作连跑两次，第二次不许报错、
# 不许再改东西。全部走桩 + 临时路径，不碰系统、不联网。
# 运行: bash scripts/__tests__/run.sh test_idempotent
#
# 判定四条：① 第二次 rc=0；② 结果文件不重复、不膨胀（逐字节一致，或除时间戳注释行外一致）；
# ③ 第二次不再打印「已变更」类提示；④ 备份/轮转类动作按保留数收敛。
# 带 skip 的是规格（见文档 §4.5 的表）：对应脚本补上路径覆盖变量、或口径定了之后把断言写全、去掉 skip。

source "$BATS_TEST_DIRNAME/bats-helper.sh"
bats_load_script k8s-ops.sh
# command -v 只看桩目录，不受开发机装了什么影响
# shellcheck disable=SC2034
FAKE_STUBS_ONLY=1

# ---------------------------------------------------------------- containerd certs.d（两家族共用 common 片段）
# 两种起点：① 模板里有旧式 registry.mirrors 段（原地改写）；② 模板里压根没有 registry 段（追加一段）。
# ② 走的是 `cat >> "$cfg"`，是最容易在第二次运行时追加出重复段的路径。
_chk_certs_d() { # $1=脚本名
    local cfg="$TMP_DIR/config-$1.toml" certs="$TMP_DIR/certs-$1.d" first
    cat > "$cfg" <<'EOF'
version = 3
[plugins."io.containerd.cri.v1.images".registry.mirrors."docker.io"]
  endpoint = ["https://docker.1ms.run"]
EOF
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "$1: first run rc"
    first="$(cat "$cfg")"
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "$1: second run rc"
    assert_eq "$first" "$(cat "$cfg")" "$1: second run leaves the file byte-identical"
    assert_grep_count '^[[:space:]]*config_path = ' "$cfg" 1 "$1: config_path written exactly once"

    cat > "$cfg" <<'EOF'
version = 3
[plugins."io.containerd.cri.v1.images"]
  sandbox_image = "registry.aliyuncs.com/google_containers/pause:3.10"
EOF
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "$1: registry section absent, first run rc"
    first="$(cat "$cfg")"
    assert_grep_count '^[[:space:]]*config_path = ' "$cfg" 1 "$1: registry section appended once"
    run_fn enable_containerd_certs_d "$cfg" "$certs"
    assert_eq 0 "$RC" "$1: registry section absent, second run rc"
    assert_eq "$first" "$(cat "$cfg")" "$1: second run does not append a second registry section"
    assert_grep_count '^[[:space:]]*config_path = ' "$cfg" 1 "$1: still exactly one config_path"
}

@test "t_idem_enable_containerd_certs_d" {
    foreach_family _chk_certs_d
}

# ---------------------------------------------------------------- /etc/hosts 自解析（common 片段）
_chk_hosts() { # $1=脚本名
    local hosts="$TMP_DIR/hosts-$1" orig
    export HOSTS_FILE="$hosts"
    printf '127.0.0.1 localhost\n::1 localhost\n' > "$hosts"
    orig="$(cat "$hosts")"
    run_fn ensure_self_hosts_entry node1
    assert_eq 0 "$RC" "$1: first run rc"
    assert_contains "[ok] /etc/hosts self-resolution added: 192.168.1.10 node1" "$OUT" "$1: tells what it added"
    run_fn ensure_self_hosts_entry node1
    assert_eq 0 "$RC" "$1: second run rc"
    assert_eq "" "$OUT" "$1: second run has nothing to do"
    assert_grep_count 'node1$' "$hosts" 1 "$1: exactly one node1 line"
    assert_eq "$orig" "$(grep -v ' node1$' "$hosts")" "$1: existing lines untouched"

    # 用户手工写过指向别的 IP 的映射：尊重，不再追加
    printf '127.0.0.1 localhost\n10.0.0.5 node1\n' > "$hosts"
    run_fn ensure_self_hosts_entry node1
    assert_eq 0 "$RC" "$1: user mapping present, rc"
    assert_eq "" "$OUT" "$1: user mapping is left alone"
    assert_eq 2 "$(wc -l < "$hosts")" "$1: nothing appended next to the user mapping"
}

@test "t_idem_ensure_self_hosts_entry" {
    stub ip <<'EOF'
#!/usr/bin/env bash
echo "1.1.1.1 via 192.168.1.1 dev eth0 src 192.168.1.10 uid 0"
EOF
    foreach_family _chk_hosts
}

# ---------------------------------------------------------------- etcd 备份：按 -k 收敛
@test "t_idem_etcd_backup_rotation" {
    local dir="$TMP_DIR/backups" i
    need_root() { :; }
    need_control_plane() { :; }
    export ETCD_DATA_DIR="$TMP_DIR/etcd"
    mkdir -p "$ETCD_DATA_DIR" "$dir"
    stub kubectl <<'EOF'
#!/usr/bin/env bash
case "$*" in
    *"get pods"*) echo "etcd-master $(uname -n)" ;;
    *"snapshot save"*) : > "${!#}" ;;   # Pod 里写快照：最后一个参数是落点（hostPath）
    *"snapshot status"*) echo "hash: 1234, revision: 7, total keys: 100" ;;
esac
exit 0
EOF
    # 三份旧快照，越往后越新；-k 2 跑完后应只剩「新快照 + 最新的那份旧快照」
    for i in 1 2 3; do
        : > "$dir/etcd-snapshot-2026010${i}-000000.db"
        touch -d "2026-01-0${i} 00:00:00" "$dir/etcd-snapshot-2026010${i}-000000.db"
    done
    run_fn do_etcd_backup "$dir" -k 2
    assert_eq 0 "$RC" "backup rc"
    assert_contains "[STATUS] changed" "$OUT" "reports changed"
    assert_eq 2 "$(ls "$dir"/etcd-snapshot-*.db | wc -l)" "-k 2 keeps exactly two snapshots"
    assert_eq 1 "$(ls "$dir"/etcd-snapshot-2026010[23]-*.db | wc -l)" "newest old snapshot survives, older two rotated out"
    assert_contains "Removing old snapshots (keeping 2)" "$OUT" "tells what was rotated"
}

@test "t_idem_etcd_backup_rejects_bad_keep" {
    local dir="$TMP_DIR/backups"
    need_root() { :; }
    need_control_plane() { :; }
    mkdir -p "$dir"
    run_fn do_etcd_backup "$dir" -k abc
    assert_fails "-k abc is rejected" test "$RC" -eq 0
    assert_contains "-k expects a number" "$ERR" "says why"
    assert_eq "" "$(ls "$dir")" "nothing written"
}

# ---------------------------------------------------------------- setup-proxy：环境文件重跑不膨胀
@test "t_idem_proxy_env_file_rerun" {
    local first v
    bats_load_script setup-proxy.sh
    need_root() { :; }
    # shellcheck disable=SC2034
    APT_CONF="$TMP_DIR/apt/95proxy"
    # shellcheck disable=SC2034
    DNF_CONF="$TMP_DIR/dnf/dnf.conf"
    ENV_FILE="$TMP_DIR/environment"
    BACKUP_DIR="$TMP_DIR/proxy-backup"
    # 环境文件里有脚本不认识的行（运维手写的），重跑后必须还在
    printf 'LANG="en_US.UTF-8"\nhttp_proxy="http://stale:1"\n' > "$ENV_FILE"
    # shellcheck disable=SC2034
    FAKE_ONLY=1
    # shellcheck disable=SC2034
    FAKE_CMDS="apt-get dnf"
    run_fn do_apply
    assert_eq 0 "$RC" "first apply rc"
    first="$(cat "$ENV_FILE")"
    assert_contains 'LANG="en_US.UTF-8"' "$first" "unrelated line kept"
    assert_grep_count '^http_proxy=' "$ENV_FILE" 1 "stale proxy line replaced, not duplicated"
    run_fn do_apply
    assert_eq 0 "$RC" "second apply rc"
    assert_eq "$first" "$(cat "$ENV_FILE")" "second apply leaves the env file byte-identical"
    # http/https/all/ALL/no 五个变量各一行
    local v
    for v in http_proxy https_proxy all_proxy ALL_PROXY no_proxy; do
        assert_grep_count "^$v=" "$ENV_FILE" 1 "exactly one $v line"
    done
}

# ---------------------------------------------------------------- setup-time：chrony 配置重跑只差时间戳注释
@test "t_idem_chrony_conf_rerun" {
    local conf="$TMP_DIR/chrony/chrony.conf" first
    bats_load_script setup-time.sh
    # shellcheck disable=SC2034
    BACKUP_DIR="$TMP_DIR/time-backup"
    run_fn write_chrony_conf "$conf" "ntp1.lan,10.0.0.1"
    assert_eq 0 "$RC" "first write rc"
    first="$(grep -v '^# written by' "$conf")"
    run_fn write_chrony_conf "$conf" "ntp1.lan,10.0.0.1"
    assert_eq 0 "$RC" "second write rc"
    assert_eq "$first" "$(grep -v '^# written by' "$conf")" "second write differs only in the timestamp comment"
    assert_grep_count '^server ' "$conf" 2 "no duplicate server lines"
}

# ---------------------------------------------------------------- 规格（待对应脚本补齐后再打开）
@test "t_idem_smoke_test_rerunnable" {
    skip "待 k8s-ops.sh 的 smoke 链路桩补齐：连跑两次 rc=0，default 命名空间不残留 deployment/svc/pod"
}

@test "t_idem_drain_second_run_reports_skipped" {
    skip "§6-4 口径待定：节点已 Drained 时第二次 drain 应只打一行 [STATUS] skipped（现在打两行）"
}

@test "t_idem_kvm_osdb_update_rerun" {
    skip "待 kvm-setup.sh 的 osdb/img-url 落点支持路径覆盖：连跑两次 rc=0，清单不出现重复条目"
}

@test "t_idem_gen_images_main_rerun" {
    skip "待 gen-images.sh 的声明清单落点支持路径覆盖：同一份 images.txt 两次输出逐字节一致"
}
